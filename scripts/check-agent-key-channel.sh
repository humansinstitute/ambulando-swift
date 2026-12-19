#!/bin/zsh
# Exercise the shipping socket and peer checks with temporary nested bundles
# and synthetic bytes. No Keychain access or installed host state.
set -euo pipefail
cd "${0:A:h:h}"
python3 scripts/check-mac-keychain.py
root=$(mktemp -d "$HOME/.amb-key.XXXXXX")
trap 'rm -rf "$root"' EXIT
app="$root/Client.app"
helper="$app/Contents/Helpers/Host.app"
mkdir -p "$helper/Contents/MacOS" "$app/Contents/MacOS"
for bundle in "$app" "$helper"; do
    name=${bundle:t:r}
    cat > "$bundle/Contents/Info.plist" <<PLIST
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>studio.otherstuff.agenttest.${name:l}.${root:t:e}</string>
<key>CFBundleExecutable</key><string>$name</string>
<key>CFBundlePackageType</key><string>APPL</string>
</dict></plist>
PLIST
done
sed -e '/    public static func prepare/,$d' -e 's/private static func socketAt/static func socketAt/' \
    AmbulandoLocalAgent/Sources/AmbulandoLocalAgent/AgentKeyChannel.swift > "$root/main.swift"
cat >> "$root/main.swift" <<'SWIFT'
}
let root = URL(fileURLWithPath: CommandLine.arguments[1])
let app = root.appendingPathComponent("Client.app")
let helper = app.appendingPathComponent("Contents/Helpers/Host.app")
do {
#if HOST
let routine = try AgentKeyChannel.socketAt(root, server: true, name: "routine.sock")
if CommandLine.arguments.contains("--stale") {
    let peer = accept(routine, nil, nil)
    guard peer >= 0 else { exit(11) }
    var byte: UInt8 = 0
    guard recv(peer, &byte, 1, 0) == 0 else { exit(12) }
    exit(0)
}
let listener = try AgentKeyChannel.socketAt(root, server: true)
let desktop = accept(routine, nil, nil)
try AgentKeyChannel.authenticate(desktop, expected: app)
var ack: UInt8 = 1
guard send(desktop, &ack, 1, 0) == 1 else { exit(13) }
close(desktop)
let original = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
var retries = 0
for step in 0..<3 {
    let fd = accept(listener, nil, nil)
    defer { close(fd) }
    try AgentKeyChannel.authenticate(fd, expected: app)
    guard (try? AgentKeyChannel.authenticate(fd, expected: helper)) == nil else { exit(2) }
    do {
        let received = try AgentKeyChannel.exchange(fd, existing: true,
            silent: { throw AgentKeyChannel.Failure.needsImport },
            retrySilent: { retries += 1; return original },
            verify: { guard $0 == original else { exit(3) } })
        guard step > 0, received == original, retries == 1 else { exit(4) }
        var ok: UInt8 = 7
        guard send(fd, &ok, 1, 0) == 1 else { exit(5) }
    } catch AgentKeyChannel.Failure.needsImport {
        guard step == 0, retries == 0 else { exit(6) }
    }
}
#else
let routine = try AgentKeyChannel.socketAt(root, server: false, name: "routine.sock")
if CommandLine.arguments.contains("--stale") {
    guard (try? AgentKeyChannel.authenticate(routine, expected: helper)) == nil else { exit(14) }
    exit(0)
}
try AgentKeyChannel.authenticate(routine, expected: helper)
var ack: UInt8 = 0
guard recv(routine, &ack, 1, 0) == 1, ack == 1 else { exit(15) }
close(routine)
guard FileManager.default.fileExists(atPath: root.appendingPathComponent("key.sock").path) else { exit(10) }
var saved: Data?
for step in 0..<3 {
    do {
        try AgentKeyChannel.unlock(root: root, helper: helper, userImport: step == 1,
            read: { saved }, save: { guard step == 1, saved == nil else { exit(7) }; saved = $0 })
        guard step > 0 else { exit(8) }
    } catch AgentKeyChannel.Failure.needsImport {
        guard step == 0 else { exit(9) }
    }
}
#endif
} catch { print("Channel check failed", error, errno); exit(1) }
SWIFT
swiftc -D HOST "$root/main.swift" -o "$helper/Contents/MacOS/Host"
swiftc "$root/main.swift" -o "$app/Contents/MacOS/Client"
ditto "$helper" "$root/Previous.app"
plutil -insert CFBundleVersion -string 1 "$root/Previous.app/Contents/Info.plist"
codesign -f -s - --options runtime "$root/Previous.app"
codesign -f -s - --options runtime "$helper"
sed "s|/Library/Application Support/AmbulandoLocalAgent/|/${root:t}/|" Config/AmbulandoMac.entitlements > "$root/ent.plist"
codesign -f -s - --options runtime --entitlements "$root/ent.plist" "$app"
"$root/Previous.app/Contents/MacOS/Host" "$root" --stale &
pid=$!
trap 'kill "$pid" 2>/dev/null || true; rm -rf "$root"' EXIT
for _ in {1..100}; do [[ -S "$root/routine.sock" ]] && break; sleep .05; done
"$app/Contents/MacOS/Client" "$root" --stale
wait "$pid"
"$helper/Contents/MacOS/Host" "$root" &
pid=$!
trap 'kill "$pid" 2>/dev/null || true; rm -rf "$root"' EXIT
for _ in {1..100}; do [[ -S "$root/key.sock" ]] && break; sleep .05; done
"$app/Contents/MacOS/Client" "$root"
wait "$pid"
trap 'rm -rf "$root"' EXIT
echo "PASS stale host rejected, Routine socket authenticated, sandboxed client, signed host, peer mismatch, silent denial, silent retry and subsequent unlock"
