#!/bin/zsh
# Exercise the real Xcode stamp path with fake products and no signing credentials.
set -euo pipefail
repo=${0:A:h:h:h}
root=$(mktemp -d)
trap 'rm -rf "$root"' EXIT
cd "$root"
mkdir -p scripts Config LocalAgentRuntime AmbulandoLocalAgent/Sources \
         AmbulandoCore/Sources/AmbulandoSyncCrypto AmbulandoCore/Sources/AmbulandoCore home/.local/bin
cp "$repo/scripts/local-agent-xcode.sh" scripts/
cp "$repo/scripts/build-diagnostics.sh" scripts/
touch scripts/mac-dp-keychain-sign.sh AmbulandoLocalAgent/{Package.swift,Package.resolved} \
      AmbulandoCore/{Package.swift,Package.resolved} \
      AmbulandoCore/Sources/AmbulandoSyncCrypto/SyncCipher.swift \
      AmbulandoCore/Sources/AmbulandoCore/Unrelated.swift \
      LocalAgentRuntime/{package.json,package-lock.json,worker.mjs,managed.mjs,inactivity.mjs} \
      Config/{AmbulandoAgentHost-Info.plist,AmbulandoFxHelper-Info.plist,RoutineService-Info.plist} \
      Config/{RoutineService,FxHelper,LocalAgentHost,LocalAgentNode}.entitlements
cat > scripts/build-local-agent-runtime.sh <<'STUB'
set -eu
print staged >> "$1/stages"
helper=Helpers/AmbulandoAgentHost.app/Contents
runtime=Resources/LocalAgentRuntime
for f in XPCServices/studio.otherstuff.ambulando.mac.routines.xpc/Contents/MacOS/AmbulandoRoutineService \
    $helper/MacOS/AmbulandoAgentHost $helper/Info.plist \
    $helper/Helpers/AmbulandoFxHelper.app/Contents/MacOS/AmbulandoFxHelper \
    $runtime/node/bin/node $runtime/{worker,managed,inactivity}.mjs \
    $runtime/node_modules/{tinfoil,@earendil-works/pi-durable}/package.json; do
    mkdir -p "$1/Contents/${f:h}"
    touch "$1/Contents/$f"
    chmod +x "$1/Contents/$f"
done
STUB
cat > home/.local/bin/codesign <<'STUB'
#!/bin/zsh
[[ $* != *routines.xpc* || ! -f "$HOME/broken" ]]
STUB
chmod +x home/.local/bin/codesign
mkdir app
stage() {
    env -i HOME="$root/home" PATH=/usr/bin:/bin CODESIGNING_FOLDER_PATH="$root/app" \
        CURRENT_PROJECT_VERSION=310 CODE_SIGN_IDENTITY=- "$@" zsh scripts/local-agent-xcode.sh
}
stage
stage
[[ $(wc -l < app/stages) -eq 1 ]]
# Unrelated AmbulandoCore edits must NOT invalidate the companion staging stamp.
print "// unrelated core edit" >> AmbulandoCore/Sources/AmbulandoCore/Unrelated.swift
stage
[[ $(wc -l < app/stages) -eq 1 ]]
# Shared AmbulandoSyncCrypto edits MUST invalidate the companion staging stamp.
print "// shared crypto edit" >> AmbulandoCore/Sources/AmbulandoSyncCrypto/SyncCipher.swift
stage
[[ $(wc -l < app/stages) -eq 2 ]]
touch home/broken
stage
[[ $(wc -l < app/stages) -eq 3 ]]
rm home/broken
stage AMBULANDO_REQUIRE_DP_KEYCHAIN=1
[[ $(wc -l < app/stages) -eq 4 ]]
stage EXPANDED_CODE_SIGN_IDENTITY=apple
stage EXPANDED_CODE_SIGN_IDENTITY=apple
[[ $(wc -l < app/stages) -eq 6 ]]
print "Routine XPC staging cache checks passed"

# Stop at lipo, before staging or signing. Each SwiftPM invocation must
# own a separate database, and lipo must receive those exact products.
cp "$repo/scripts/build-local-agent-runtime.sh" scripts/
mkdir -p LocalAgentRuntime/node_modules/@earendil-works/pi-durable
touch LocalAgentRuntime/node_modules/@earendil-works/pi-durable/package.json
cat > home/.local/bin/node <<'STUB'
#!/bin/zsh
if [[ $2 == process.execPath ]]; then print /bin/zsh; else print 22.19.0; fi
STUB
cat > home/.local/bin/swift <<'STUB'
#!/bin/zsh
set -eu
[[ $1 == build && $2 == -c && $3 == release && $4 == --arch && $8 == --scratch-path ]]
bin="$9/$5-apple-macosx/release/AmbulandoAgentHost"
mkdir -p "${bin:h}"
touch "$bin"
chmod +x "$bin"
STUB
cat > home/.local/bin/lipo <<'STUB'
#!/bin/zsh
print -rl -- "$@" > "$PWD/lipo.args"
exit 77
STUB
chmod +x home/.local/bin/{node,swift,lipo}
cat > home/.local/bin/npm <<'STUB'
#!/bin/zsh
exit 0
STUB
chmod +x home/.local/bin/npm
rc=0
env -i HOME="$root/home" PATH="$root/home/.local/bin:/usr/bin:/bin" \
    AMBULANDO_AGENT_BUILD_SCRATCH="$root/cache" zsh scripts/build-local-agent-runtime.sh \
    "$root/app" - "arm64 x86_64" || rc=$?
[[ $rc == 77 ]]
for arch in arm64 x86_64; do
    grep -Fxq "$root/cache/$arch/$arch-apple-macosx/release/AmbulandoAgentHost" lipo.args
done
print "Universal companion cache checks passed"
