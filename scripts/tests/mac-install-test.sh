#!/bin/zsh
# Regression tests for scripts/mac-install.sh, scripts/mac-dp-keychain-sign.sh, and scripts/build-board-editor.sh,
# run against stub tools.
#
#   zsh scripts/tests/mac-install-test.sh
#
# Each case copies the scripts into a temporary repository and puts stubs for xcodebuild, xcode-select, sw_vers,
# security, codesign, lipo, ps, osascript, open, mdfind, sleep, ditto and mv first on PATH, so nothing is built,
# signed, quit, opened or installed on this Mac: installs go to a temporary AMBULANDO_INSTALL_DIR and HOME.
set -uo pipefail

REPO=${0:A:h:h:h}
# Without the install-folder override the installer would write to the real /Applications.
grep -q AMBULANDO_INSTALL_DIR "$REPO/scripts/mac-install.sh" || {
    print -u2 "scripts/mac-install.sh does not honour AMBULANDO_INSTALL_DIR; refusing to run it against this Mac."
    exit 1
}
WORK=$(mktemp -d "${TMPDIR:-/tmp}/mac-install-test.XXXXXXXXXX")
trap 'rm -rf "$WORK"' EXIT
passed=0 failed=0 shown=""

# Generate ephemeral self-signed public X.509 certificates (private keys discarded to /dev/null) so
# security find-certificate + openssl x509 Subject OU / SHA-1 matching is exercised end-to-end.
CERT_DIR="$WORK/certs"
mkdir -p "$CERT_DIR"
make_stub_cert() {
    local pem_out=$1 subj=$2
    /usr/bin/openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 \
        -keyout /dev/null -nodes -days 1 -subj "$subj" -out "$pem_out" 2>/dev/null || {
        print -u2 "failed to generate stub X.509 certificate for $subj"
        exit 1
    }
}
cert_b64() { /usr/bin/openssl x509 -in "$1" -outform DER 2>/dev/null | base64 | tr -d '\n' }
cert_sha1() { /usr/bin/openssl x509 -in "$1" -outform DER 2>/dev/null | shasum -a 1 | awk '{print toupper($1)}' }

CERT_PEM_DEVID="$CERT_DIR/devid.pem"
CERT_PEM_APPLEDEV="$CERT_DIR/appledev.pem"
CERT_PEM_APPLEDEV_OTHER_TEAM="$CERT_DIR/appledev-other-team.pem"
CERT_PEM_OTHER="$CERT_DIR/other.pem"
CERT_PEM_NO_OU="$CERT_DIR/no-ou.pem"

make_stub_cert "$CERT_PEM_DEVID" "/CN=Developer ID Application: Tester (TEAM123456)/OU=TEAM123456/O=Tester/C=AU"
make_stub_cert "$CERT_PEM_APPLEDEV" "/CN=Apple Development: Tester (USER999999)/OU=TEAM123456/O=Tester/C=AU"
make_stub_cert "$CERT_PEM_APPLEDEV_OTHER_TEAM" "/CN=Apple Development: Tester (USER999999)/OU=OTHER88888/O=Other/C=AU"
make_stub_cert "$CERT_PEM_OTHER" "/CN=Developer ID Application: Tester (TEAM123456)/OU=TEAM123456/O=Tester/C=AU"
make_stub_cert "$CERT_PEM_NO_OU" "/CN=Apple Development: Tester (USER999999)/O=Tester/C=AU"

CERT_B64_DEVID=$(cert_b64 "$CERT_PEM_DEVID")
CERT_SHA1_DEVID=$(cert_sha1 "$CERT_PEM_DEVID")
CERT_B64_APPLEDEV=$(cert_b64 "$CERT_PEM_APPLEDEV")
CERT_SHA1_APPLEDEV=$(cert_sha1 "$CERT_PEM_APPLEDEV")
CERT_B64_APPLEDEV_OTHER_TEAM=$(cert_b64 "$CERT_PEM_APPLEDEV_OTHER_TEAM")
CERT_SHA1_APPLEDEV_OTHER_TEAM=$(cert_sha1 "$CERT_PEM_APPLEDEV_OTHER_TEAM")
CERT_B64_OTHER=$(cert_b64 "$CERT_PEM_OTHER")
CERT_SHA1_OTHER=$(cert_sha1 "$CERT_PEM_OTHER")
CERT_B64_NO_OU=$(cert_b64 "$CERT_PEM_NO_OU")
CERT_SHA1_NO_OU=$(cert_sha1 "$CERT_PEM_NO_OU")

# Writes a minimal Ambulando.app: write_app <path> <version> <build> [bundle id]
write_app() {
    mkdir -p "$1/Contents/MacOS"
    print '#!/bin/sh' > "$1/Contents/MacOS/Ambulando"
    chmod +x "$1/Contents/MacOS/Ambulando"
    cat > "$1/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>${4:-studio.otherstuff.ambulando.mac}</string>
<key>CFBundleShortVersionString</key><string>$2</string>
<key>CFBundleVersion</key><string>$3</string>
<key>LSMinimumSystemVersion</key><string>15.0</string>
</dict></plist>
PLIST
}

# Writes a stub decoded provisioning profile plist:
#   write_profile <dest> <team> <bundle_id> [expiry_iso] [cert_b64] [groups_xml] [platform_xml]
# Pass expiry_iso="NONE" to omit ExpirationDate; cert_b64="NONE" to omit DeveloperCertificates;
# groups_xml="NONE" to omit keychain-access-groups.
write_profile() {
    local dest=$1 team=$2 bundle_id=$3
    local expiry=${4:-2099-01-01T00:00:00Z}
    local cert_b64=${5:-$CERT_B64_DEVID}
    local groups_xml=${6:-"<array><string>${team}.${bundle_id}</string></array>"}
    local platform_xml=${7:-"<array><string>OSX</string></array>"}
    mkdir -p "${dest:h}"
    {
        print '<?xml version="1.0" encoding="UTF-8"?>'
        print '<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">'
        print '<plist version="1.0"><dict>'
        print "<key>TeamIdentifier</key><array><string>$team</string></array>"
        if [[ $platform_xml != NONE ]]; then
            print "<key>Platform</key>$platform_xml"
        fi
        if [[ $expiry != NONE ]]; then
            print "<key>ExpirationDate</key><date>$expiry</date>"
        fi
        if [[ $cert_b64 != NONE ]]; then
            print "<key>DeveloperCertificates</key><array><data>$cert_b64</data></array>"
        fi
        print '<key>Entitlements</key><dict>'
        print "  <key>com.apple.application-identifier</key><string>${team}.${bundle_id}</string>"
        print "  <key>com.apple.developer.team-identifier</key><string>${team}</string>"
        if [[ $groups_xml != NONE ]]; then
            print "  <key>keychain-access-groups</key>$groups_xml"
        fi
        print '</dict>'
        print '</dict></plist>'
    } > "$dest"
}

stub() { print -r -- "#!/bin/zsh"$'\n'"$2" > "$BIN/$1"; chmod +x "$BIN/$1" }

# Fresh temporary repository, stubs and install folder for one case. Stub behaviour is chosen with STUB_* variables.
setup() {
    T=$WORK/$1
    ROOT=$T/repo BIN=$T/bin
    mkdir -p "$ROOT/scripts" "$ROOT/Config" "$ROOT/Ambulando.xcodeproj" "$BIN" "$T/home" "$T/Applications" "$T/cs-meta"
    stub git '
case $1 in
    rev-parse) if [[ $2 == --show-toplevel ]]; then pwd; else print fixture; fi ;;
    symbolic-ref) print refs/heads/main ;;
    status|fetch) ;;
    *) exit 1 ;;
esac'
    cp "$REPO/scripts/mac-install.sh" "$ROOT/scripts/"
    cp "$REPO/scripts/build-diagnostics.sh" "$ROOT/scripts/"
    # No test fixture may invoke the native login-keychain prompt.
    sed 's|/usr/bin/security|/usr/bin/false|g' "$REPO/scripts/mac-dp-keychain-sign.sh" > "$ROOT/scripts/mac-dp-keychain-sign.sh"
    print '<plist version="1.0"><dict/></plist>' > "$ROOT/Config/AmbulandoMac.entitlements"
    print '<plist version="1.0"><dict/></plist>' > "$ROOT/Config/LocalAgentHost.entitlements"
    : > "$T/calls"; : > "$T/procs"; : > "$T/mdfind"
    cat > "$ROOT/scripts/build-local-agent-runtime.sh" <<'EOF'
#!/bin/zsh
set -euo pipefail
APP=$1
print -r -- "${AMBULANDO_AGENT_BUILD_SCRATCH:-default}" > "${0:A:h:h}/scratch"
print -r -- "$3" > "${0:A:h:h}/agent-archs"
IDENTITY=${2:--}
mkdir -p "$APP/Contents/Helpers/AmbulandoAgentHost.app/Contents/MacOS" \
         "$APP/Contents/Resources/LocalAgentRuntime/node/bin" \
         "$APP/Contents/Resources/LocalAgentRuntime/node_modules/@earendil-works/pi-durable"
print '#!/bin/sh' > "$APP/Contents/Helpers/AmbulandoAgentHost.app/Contents/MacOS/AmbulandoAgentHost"
chmod +x "$APP/Contents/Helpers/AmbulandoAgentHost.app/Contents/MacOS/AmbulandoAgentHost"
print '<plist version="1.0"><dict><key>CFBundleIdentifier</key><string>studio.otherstuff.ambulando.mac.agent-host</string></dict></plist>' > "$APP/Contents/Helpers/AmbulandoAgentHost.app/Contents/Info.plist"
print '#!/bin/sh' > "$APP/Contents/Resources/LocalAgentRuntime/node/bin/node"
chmod +x "$APP/Contents/Resources/LocalAgentRuntime/node/bin/node"
print 'export {};' > "$APP/Contents/Resources/LocalAgentRuntime/worker.mjs"
print '{}' > "$APP/Contents/Resources/LocalAgentRuntime/node_modules/@earendil-works/pi-durable/package.json"
source "${0:A:h}/mac-dp-keychain-sign.sh"
rid=studio.otherstuff.ambulando.mac.routines
xpc="$APP/Contents/XPCServices/$rid.xpc"
mkdir -p "$xpc/Contents/MacOS"
cp "$APP/Contents/Helpers/AmbulandoAgentHost.app/Contents/MacOS/AmbulandoAgentHost" "$xpc/Contents/MacOS/AmbulandoRoutineService"
sed 's/mac.agent-host/mac.routines/' "$APP/Contents/Helpers/AmbulandoAgentHost.app/Contents/Info.plist" > "$xpc/Contents/Info.plist"
print '<plist version="1.0"><dict><key>com.apple.security.app-sandbox</key><true/></dict></plist>' > "$xpc/base.plist"
dpk_prepare_bundle "$xpc" "$rid" "$xpc/base.plist" "$IDENTITY" "${AMBULANDO_SIGN_IDENTITY_NAME:-$IDENTITY}" "${AMBULANDO_ROUTINE_PROVISIONING_PROFILE:-}" "${AMBULANDO_REQUIRE_DP_KEYCHAIN:-0}"
codesign --force --entitlements "$DPK_ENTITLEMENTS_FILE" --sign "$IDENTITY" "$xpc"
if [[ -n $DPK_TEMP_ENTITLEMENTS ]]; then rm -f "$DPK_TEMP_ENTITLEMENTS"; fi
if [[ ${STUB_XPC_STRIP:-0} == 1 ]]; then rm -f "$xpc/Contents/embedded.provisionprofile"; fi
dpk_prepare_bundle \
    "$APP/Contents/Helpers/AmbulandoAgentHost.app" \
    "studio.otherstuff.ambulando.mac.agent-host" \
    "${0:A:h:h}/Config/LocalAgentHost.entitlements" \
    "$IDENTITY" \
    "${AMBULANDO_SIGN_IDENTITY_NAME:-$IDENTITY}" \
    "${AMBULANDO_AGENT_HOST_PROVISIONING_PROFILE:-}" \
    "${AMBULANDO_REQUIRE_AGENT_HOST_DP_KEYCHAIN:-0}"
if [[ $DPK_MODE == enabled ]]; then
    print "    Data Protection Keychain enabled for helper (isolated access group: $DPK_ACCESS_GROUP)"
else
    print "    warning: Data Protection Keychain unavailable for helper: $DPK_REASON"
fi
helper_sign_id=$IDENTITY
if [[ ${STUB_HELPER_ADHOC:-0} == 1 ]]; then
    helper_sign_id=-
fi
if [[ ${STUB_HELPER_STRIP_PROFILE:-0} == 1 ]]; then
    rm -f "$APP/Contents/Helpers/AmbulandoAgentHost.app/Contents/embedded.provisionprofile"
fi
if [[ ${STUB_HELPER_BAD_ENTITLEMENTS:-0} == 1 && -n $DPK_TEMP_ENTITLEMENTS ]]; then
    /usr/libexec/PlistBuddy -c "Add :keychain-access-groups:1 string TEAM123456.studio.otherstuff.ambulando.mac" "$DPK_TEMP_ENTITLEMENTS" >/dev/null
fi
codesign --force --options runtime --timestamp=none --identifier "studio.otherstuff.ambulando.mac.agent-host" --entitlements "$DPK_ENTITLEMENTS_FILE" --sign "$helper_sign_id" "$APP/Contents/Helpers/AmbulandoAgentHost.app"
mac_sign --force --options runtime --timestamp=none --sign "$IDENTITY" "$APP/Contents/Resources/LocalAgentRuntime/node/bin/node"
if [[ -n $DPK_TEMP_ENTITLEMENTS ]]; then rm -f "$DPK_TEMP_ENTITLEMENTS"; fi
EOF
    chmod +x "$ROOT/scripts/build-local-agent-runtime.sh"
    cat > "$ROOT/scripts/build-board-editor.sh" <<'EOF'
#!/bin/zsh
case ${STUB_EDITOR:-ok} in
    ok) print "Using bun 1.4.4 (/stub/bun)"; print "Board editor up to date" ;;
    nobun) print -u2 "error: bun is required to build the board editor. Install it from https://bun.sh"; exit 1 ;;
    vite) print "vite v6.4.1 building for production..."; print -u2 "error during build:"; exit 1 ;;
    oldbun) print "Using bun 1.2.22 (/stub/bun)"; print -u2 "error: bun 1.2.22 cannot read BoardEditor/bun.lock (lockfile version 2)."; exit 1 ;;
esac
EOF
    chmod +x "$ROOT/scripts/build-board-editor.sh"
    stub sysctl 'print 1'
    stub xcodebuild '
print -r -- "xcodebuild $*" >> '"$T"'/calls
if [[ $1 == -version ]]; then
    case ${STUB_XCODE:-ok} in
        ok) print "Xcode ${STUB_XCODE_VERSION:-26.3}"; print "Build version 17C529" ;;
        license) print "You have not agreed to the Xcode license agreements. Please run '\''sudo xcodebuild -license'\''."; exit 69 ;;
    esac
    exit 0
fi
derived=${@[${@[(i)-derivedDataPath]}+1]}
if [[ -n ${STUB_PCM_ERROR:-} ]]; then
    db=$derived/Build/Intermediates.noindex/XCBuildData/build.db
    if [[ -f $db || $STUB_BUILD == repeat ]]; then
        print -r -- "$STUB_PCM_ERROR"
        print "** BUILD FAILED **"
        exit 65
    fi
fi
case ${STUB_BUILD:-ok} in
    ok) source '"$WORK"'/write_app.zsh; write_app "$derived/Build/Products/Release/Ambulando.app" 0.1.0 ${STUB_BUILD_NUMBER:-5}
        print "** BUILD SUCCEEDED **" ;;
    noerror) print "PhaseScriptExecution Board\\ editor /tmp/Script-1.sh (in target '\''AmbulandoMac'\'')"
        print "error during build:"; print "[vite]: Rollup failed to resolve import"
        print "Command PhaseScriptExecution failed with a nonzero exit code"
        print "** BUILD FAILED **"; print ""; print "The following build commands failed:"
        print "\tPhaseScriptExecution Board\\ editor /tmp/Script-1.sh"; print "(1 failure)"; exit 65 ;;
    swifterror) print "/src/AppModel.swift:10:5: error: cannot find '\''missing'\'' in scope"; print "** BUILD FAILED **"; exit 65 ;;
esac'
    stub xcode-select 'print /Applications/Xcode.app/Contents/Developer'
    stub sw_vers 'print ${STUB_OS:-15.5}'
    stub security '
if [[ $1 == cms && $2 == -D && $3 == -i ]]; then
    cat "$4"
    exit 0
fi
if [[ $1 == find-certificate ]]; then
    if [[ $* == *" -c "* && ${STUB_FIND_CERT_CN_MISS:-0} == 1 ]]; then
        exit 0
    fi
    case ${STUB_IDENTITIES:-none} in
        devid) cat "'"$CERT_PEM_APPLEDEV"'" "'"$CERT_PEM_DEVID"'" ;;
        appledev) cat "'"$CERT_PEM_APPLEDEV"'" ;;
        appledev_same_cn) cat "'"$CERT_PEM_APPLEDEV_OTHER_TEAM"'" "'"$CERT_PEM_APPLEDEV"'" ;;
        appledev_no_ou) cat "'"$CERT_PEM_NO_OU"'" ;;
        ambiguous) cat "'"$CERT_PEM_DEVID"'" "'"$CERT_PEM_OTHER"'" ;;
        broken) print -u2 "security: SecKeychainSearchCopyNext: The specified keychain could not be found."; exit 50 ;;
    esac
    exit 0
fi
case ${STUB_IDENTITIES:-none} in
    none) print "     0 valid identities found" ;;
    devid)
        print "  1) '"$CERT_SHA1_APPLEDEV"' \"Apple Development: Tester (USER999999)\""
        print "  2) '"$CERT_SHA1_DEVID"' \"Developer ID Application: Tester (TEAM123456)\""
        print "     2 valid identities found" ;;
    appledev)
        print "  1) '"$CERT_SHA1_APPLEDEV"' \"Apple Development: Tester (USER999999)\""
        print "     1 valid identities found" ;;
    appledev_same_cn)
        print "  1) '"$CERT_SHA1_APPLEDEV_OTHER_TEAM"' \"Apple Development: Tester (USER999999)\""
        print "  2) '"$CERT_SHA1_APPLEDEV"' \"Apple Development: Tester (USER999999)\""
        print "     2 valid identities found" ;;
    appledev_no_ou)
        print "  1) '"$CERT_SHA1_NO_OU"' \"Apple Development: Tester (USER999999)\""
        print "     1 valid identities found" ;;
    ambiguous)
        print "  1) '"$CERT_SHA1_OTHER"' \"Developer ID Application: Tester (TEAM123456)\""
        print "  2) '"$CERT_SHA1_DEVID"' \"Developer ID Application: Tester (TEAM123456)\""
        print "     2 valid identities found" ;;
    broken) print -u2 "security: SecKeychainSearchCopyNext: The specified keychain could not be found."; exit 50 ;;
esac'
    stub codesign '
print -r -- "codesign $*" >> '"$T"'/calls
meta_dir="'"$T"'/cs-meta"
target=${argv[-1]}
key=${target:t}
if [[ $1 == --verify && -f $target/unsigned ]]; then exit 1; fi

# Exercise the real macOS requirement parser for the pinned signing leaf.
if [[ $* == *" -R "* ]]; then
    req_idx=${@[(i)-R]}
    /usr/bin/csreq -r "${@[req_idx+1]}" || exit 1
fi

# Handle codesign -d --entitlements ...
if [[ $1 == -d && $* == *--entitlements* ]]; then
    if [[ -f "$target/.stub-entitlements" ]]; then
        cat "$target/.stub-entitlements"
        exit 0
    fi
    if [[ -f "$meta_dir/${key}.entitlements" ]]; then
        cat "$meta_dir/${key}.entitlements"
        exit 0
    fi
    exit 1
fi

# Handle codesign -dvv
if [[ $1 == -dvv ]]; then
    if [[ ! -f "$meta_dir/${key}.identity" ]]; then
        print -u2 "$target: code object is not signed at all"
        exit 1
    fi
    sig_id=$(<"$meta_dir/${key}.identity")
    bundle_ident=$(<"$meta_dir/${key}.identifier")
    print -u2 "Executable=$target"
    [[ -n $bundle_ident ]] && print -u2 "Identifier=$bundle_ident"
    if [[ $sig_id == - ]]; then
        print -u2 "Signature=adhoc"
        print -u2 "TeamIdentifier=not set"
    else
        team="not set"
        auth="$sig_id"
        if [[ $sig_id == "Developer ID Application: Tester (TEAM123456)" || ${(U)sig_id} == '"$CERT_SHA1_DEVID"' || ${(U)sig_id} == '"$CERT_SHA1_OTHER"' ]]; then
            team="TEAM123456"
            auth="Developer ID Application: Tester (TEAM123456)"
        elif [[ $sig_id == "Apple Development: Tester (USER999999)" || ${(U)sig_id} == '"$CERT_SHA1_APPLEDEV"' ]]; then
            team="TEAM123456"
            auth="Apple Development: Tester (USER999999)"
        elif [[ ${(U)sig_id} == '"$CERT_SHA1_APPLEDEV_OTHER_TEAM"' ]]; then
            team="OTHER88888"
            auth="Apple Development: Tester (USER999999)"
        fi
        if [[ -n ${STUB_CODESIGN_WRONG_TEAM:-} ]]; then
            team=$STUB_CODESIGN_WRONG_TEAM
        fi
        print -u2 "Authority=$auth"
        print -u2 "TeamIdentifier=$team"
    fi
    exit 0
fi

# Handle codesign --sign
if [[ $* == *--sign* ]]; then
    case "${STUB_CODESIGN:-ok}:$key" in
        once:node|locked:probe)
            if [[ $key == probe || ! -f $meta_dir/retried ]]; then
                touch "$meta_dir/retried"
                print -u2 "$target: errSecInternalComponent"
                exit 1
            fi ;;
        denied:probe) print -u2 "$target: access denied"; exit 1 ;;
    esac
    sign_idx=${@[(i)--sign]}
    sign_val=${@[sign_idx+1]}
    ent_idx=${@[(i)--entitlements]}
    ident_idx=${@[(i)--identifier]}
    if [[ ${STUB_CODESIGN:-ok} == fail && $target == */Ambulando.app ]]; then
        print -u2 "$target: errSecInternalComponent"
        exit 1
    fi
    print -r -- "$sign_val" > "$meta_dir/${key}.identity"
    if (( ident_idx < $# )); then
        print -r -- "${@[ident_idx+1]}" > "$meta_dir/${key}.identifier"
    elif [[ -f "$target/Contents/Info.plist" ]]; then
        /usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" "$target/Contents/Info.plist" 2>/dev/null > "$meta_dir/${key}.identifier" || : > "$meta_dir/${key}.identifier"
    else
        : > "$meta_dir/${key}.identifier"
    fi
    if (( ent_idx < $# )); then
        ent_file=${@[ent_idx+1]}
        if [[ -f $ent_file ]]; then
            cp "$ent_file" "$meta_dir/${key}.entitlements"
            print -r -- "ENTITLEMENTS[${key}]=$(/usr/libexec/PlistBuddy -c "Print :keychain-access-groups:0" "$ent_file" 2>/dev/null || print none)" >> '"$T"'/calls
        fi
    fi
    exit 0
fi
exit 0'
    stub lipo 'print "x86_64 arm64"'
    stub ps 'cat '"$T"'/procs'
    stub osascript 'print -r -- "osascript $*" >> '"$T"'/calls; [[ ${STUB_QUIT:-ok} == ok ]] && : > '"$T"'/procs; exit 0'
    stub open '
print -r -- "open $*" >> '"$T"'/calls
app=$1; [[ -n ${STUB_LAUNCHES:-} ]] && app=$STUB_LAUNCHES
print -r -- "4242 $app/Contents/MacOS/Ambulando" >> '"$T"'/procs'
    stub mdfind 'cat '"$T"'/mdfind'
    stub sleep 'exit 0'
    stub pgrep 'exit 1'
    stub ditto '[[ ${STUB_DITTO:-ok} == fail && $argv[-1] == */.Ambulando.app.installing ]] && { print -u2 "ditto: No space left on device"; exit 1; }; exec /usr/bin/ditto "$@"'
    stub mv '[[ ${STUB_MV:-ok} == fail && $argv[1] == */.Ambulando.app.installing ]] && { print -u2 "mv: rename failed"; exit 1; }; exec /bin/mv "$@"'
    for tool in xcodebuild security codesign osascript open ps pgrep mdfind ditto mv; do
        [[ $(PATH=$BIN:/usr/bin:/bin:/usr/sbin command -v $tool) == $BIN/$tool ]] || { print -u2 "stub $tool not first on PATH"; exit 1; }
    done
}

# Configures valid Developer ID signing + valid matching app & helper provisioning profiles for the current test case.
enable_valid_dpk() {
    write_profile "$T/mac.provisionprofile" "TEAM123456" "studio.otherstuff.ambulando.mac"
    write_profile "$T/routine.provisionprofile" "TEAM123456" "studio.otherstuff.ambulando.mac.routines"
    STUB_ENV+=(AMBULANDO_ROUTINE_PROVISIONING_PROFILE=$T/routine.provisionprofile)
    write_profile "$T/helper.provisionprofile" "TEAM123456" "studio.otherstuff.ambulando.mac.agent-host"
    STUB_ENV+=(
        STUB_IDENTITIES=devid
        AMBULANDO_MAC_PROVISIONING_PROFILE=$T/mac.provisionprofile
        AMBULANDO_AGENT_HOST_PROVISIONING_PROFILE=$T/helper.provisionprofile
    )
}

# Runs the installer in the current case: run [args...]; sets OUT and RC.
run() {
    OUT=$(cd "$T" && env -i PATH=$BIN:/usr/bin:/bin:/usr/sbin HOME=$T/home TMPDIR=$T AMBULANDO_INSTALL_DIR=$T/Applications \
        ${STUB_ENV[@]} zsh "$ROOT/scripts/mac-install.sh" "$@" </dev/null 2>&1)
    RC=$?
}

check() {  # check <description> <condition...>
    local what=$1; shift
    if "$@"; then (( passed++ )); return; fi
    (( failed++ ))
    print -u2 "  FAIL [$CASE] $what"
    if [[ $shown != $CASE ]]; then shown=$CASE; for line in "${(@f)OUT}"; do print -u2 -r -- "    | $line"; done; fi
}
has() { [[ $OUT == *"$1"* ]] }
not() { ! "$@" }
called() { grep -qF -- "$1" "$T/calls" }
installed_build() { /usr/libexec/PlistBuddy -c "Print :CFBundleVersion" "$T/Applications/Ambulando.app/Contents/Info.plist" 2>/dev/null }
no_leftovers() { [[ ! -e $T/Applications/.Ambulando.app.installing && ! -e $T/Applications/.Ambulando.app.previous ]] }
no_dpk_temp_leftovers() {
    local -a leftover=("$T"/ambulando-profile.*(N) "$T"/ambulando-entitlements.*(N) "$T"/ambulando-verify-ent.*(N) "$T"/ambulando-check-dpk.*(N))
    (( ${#leftover} == 0 ))
}
start() { CASE=$1; STUB_ENV=("${@:2}"); setup "$CASE"; print -r -- "- $CASE" }

# The xcodebuild stub sources this to create the built app.
functions write_app > "$WORK/write_app.zsh"

start downgrade STUB_BUILD_NUMBER=425
enable_valid_dpk
write_app "$T/Applications/Ambulando.app" 0.1.0 448
run --no-open
check "blocks 448 to 425" has "Refusing downgrade from build 448 to 425"
check "preserves 448" [ "$(installed_build)" = 448 ]
check "never quits" not called osascript

for state in unsigned valid linked; do
    start "stale-helper-$state" STUB_BUILD=noerror AMBULANDO_SIGN_IDENTITY=-
    helper=$ROOT/build/mac-release-arm64/Build/Products/Release/Ambulando.app/Contents/Helpers/AmbulandoAgentHost.app
    mkdir -p "${helper:h}"
    if [[ $state == linked ]]; then
        mkdir "$T/external"
        ln -s "$T/external" "$helper"
    else
        mkdir "$helper"
    fi
    [[ $state == valid ]] || touch "$helper/unsigned"
    run --no-install
    case $state in
        unsigned) check "clears interrupted helper" [ ! -e "$helper" ] ;;
        valid) check "keeps verified helper" [ -d "$helper" ] ;;
        linked)
            check "refuses linked output" has "Refusing linked build output"
            check "preserves external files" [ -f "$T/external/unsigned" ] ;;
    esac
done

for parent in Helpers XPCServices; do
    for state in linked dangling empty missing; do
        start "generated-$parent-$state" STUB_BUILD=noerror AMBULANDO_SIGN_IDENTITY=-
        dir=$ROOT/build/mac-release-arm64/Build/Products/Release/Ambulando.app/Contents/$parent
        mkdir -p "${dir:h}"
        case $state in
            linked) mkdir "$T/external"; ln -s "$T/external" "$dir" ;;
            dangling) ln -s "$T/external" "$dir" ;;
            empty) mkdir "$dir" ;;
        esac
        run --no-install
        case $state in
            linked|dangling)
                check "rejects linked parent before staging" has "Refusing linked build output"
                check "stops before compilation" not called "xcodebuild -skipPackagePluginValidation" ;;
            empty|missing)
                check "allows absent generated bundle" called "xcodebuild -skipPackagePluginValidation" ;;
        esac
    done
done

# A stale incremental database is discarded only for this matching missing PCM.
for scenario in missing restored unrelated busy; do
    start "pcm-$scenario" STUB_BUILD=noerror
    enable_valid_dpk
    tree=${ROOT:A}/build/mac-release-arm64/Build/Intermediates.noindex
    db=$tree/XCBuildData/build.db
    module=$tree/ExplicitPrecompiledModules/_Builtin_stddef-ABC
    mkdir -p "${db:h}" "${module:h}"
    touch "$db" "$module.scan" "$tree/keep"
    diagnostic="fatal error: module file '$module.pcm' not found: module file not found"
    case $scenario in
        restored) touch "$module.pcm" ;;
        unrelated) diagnostic="fatal error: module file '/elsewhere/Other.pcm' not found" ;;
        busy) touch "$db-journal" ;;
    esac
    print -r -- "$diagnostic" > "$ROOT/build/mac-release-arm64.log"
    run --no-open
    check "preserves other intermediates" [ -f "$tree/keep" ]
    if [[ $scenario == missing ]]; then
        check "invalidates stale database" [ ! -e "$db" ]
        check "runs build once" [ "$(grep -c 'xcodebuild -skipPackagePluginValidation' "$T/calls")" = 1 ]
    else
        check "keeps database" [ -f "$db" ]
    fi
    if [[ $scenario == busy ]]; then
        check "stops before compilation" not called "xcodebuild -skipPackagePluginValidation"
        check "preserves diagnostic" grep -qF "$diagnostic" "$ROOT/build/mac-release-arm64.log"
    fi
done

# First-run failures with no prior log. The stub can succeed only after repair.
for scenario in recover repeat swift foreign noscan journal symlink; do
    start "fresh-pcm-$scenario"
    enable_valid_dpk
    log=${ROOT:A}/build/mac-release-arm64.log
    tree=${log:r}/Build/Intermediates.noindex
    db=$tree/XCBuildData/build.db
    module=$tree/ExplicitPrecompiledModules/_Builtin_stddef-B6KUS84PBEBCLOOQHMJ0W6MDU
    mkdir -p "${db:h}" "${module:h}"
    touch "$db" "$tree/keep"
    [[ $scenario == noscan ]] || touch "$module.scan"
    case $scenario in
        repeat) STUB_ENV+=(STUB_BUILD=repeat) ;;
        foreign) module=/elsewhere/_Builtin_stddef-ABC ;;
        journal) touch "$db-journal" ;;
        symlink) mv "$db" "$T/external"; ln -s "$T/external" "$db" ;;
    esac
    diagnostic="stddef.h:89:2: fatal error: module file '$module.pcm' not found: module file not found"
    if [[ $scenario == swift ]]; then
        STUB_ENV+=(STUB_BUILD=swifterror)
    else
        STUB_ENV+=("STUB_PCM_ERROR=$diagnostic")
    fi
    run --no-install
    attempts=$(grep -c 'xcodebuild -skipPackagePluginValidation' "$T/calls")
    archives=("$log".missing-pcm.*(N))
    check "other intermediates survive" [ -f "$tree/keep" ]
    if [[ $scenario == recover || $scenario == repeat ]]; then
        check "exactly two builds" [ "$attempts" = 2 ]
        check "archives first failure" [ "${#archives}" = 1 ]
        check "keeps diagnostic" grep -qF "$diagnostic" "${archives[1]:-/dev/null}"
        if [[ $scenario == recover ]]; then
            check "continues after retry" [ $RC = 0 ]
            check "final log shows success" grep -qF "BUILD SUCCEEDED" "$log"
        else
            check "repeat fails" [ $RC -ne 0 ]
            check "reports final error" has "$diagnostic"
        fi
    else
        check "no retry" [ "$attempts" = 1 ]
        check "fails" [ $RC -ne 0 ]
        check "database preserved" [ -f "$db" ]
    fi
done

# 1. The laptop report: a build failure whose log has no "error:" line used to exit silently after "Building".
start build-fails-without-error-text STUB_BUILD=noerror
enable_valid_dpk
write_app "$T/Applications/Ambulando.app" 0.1.0 2
run --no-open
check "exits non-zero" [ $RC -ne 0 ]
check "names the failed step and exit code" has "xcodebuild failed (exit 65)"
check "shows Xcode's failed-command line" has "Command PhaseScriptExecution failed with a nonzero exit code"
check "shows the failed build commands" has "The following build commands failed:"
check "shows the log tail" has "error during build:"
check "says nothing was installed" has "Ambulando was NOT installed or updated"
check "existing app untouched" [ "$(installed_build)" = 2 ]
check "does not sign the app" not called "--entitlements"

# 2. Compiler errors are listed.
start build-fails-with-compiler-error STUB_BUILD=swifterror
enable_valid_dpk
run --no-open
check "exits non-zero" [ $RC -ne 0 ]
check "lists the compiler error" has "error: cannot find 'missing' in scope"
check "no install dir change" [ ! -e "$T/Applications/Ambulando.app" ]

# 3. Missing bun stops before xcodebuild, with the install command.
start board-editor-without-bun STUB_EDITOR=nobun
run
check "exits non-zero" [ $RC -ne 0 ]
check "explains bun is required" has "bun is required"
check "gives the bun install command" has "curl -fsSL https://bun.sh/install | bash"
check "names the stage" has "while preparing the board editor"
check "does not start the app build" not called "xcodebuild -skipPackagePluginValidation"

# 3b. An installed Bun that is too old gets a specific recovery command.
start board-editor-old-bun STUB_EDITOR=oldbun
run --allow-unprovisioned
check "exits non-zero" [ $RC -ne 0 ]
check "explains the incompatible lockfile" has "cannot read BoardEditor/bun.lock"
check "gives the upgrade command" has "Upgrade bun, then run this installer again: bun upgrade"
check "does not start the app build" not called "xcodebuild -skipPackagePluginValidation"

# 4. A board editor failure without "error:" text is still reported.
start board-editor-vite-failure STUB_EDITOR=vite
run --allow-unprovisioned
check "exits non-zero" [ $RC -ne 0 ]
check "shows the editor log" has "error during build:"
check "reports the exit code" has "the board editor did not build (exit 1)"

# 5. Unaccepted Xcode licence.
start xcode-license STUB_XCODE=license
run
check "exits non-zero" [ $RC -ne 0 ]
check "shows xcodebuild's message" has "You have not agreed to the Xcode license"
check "explains how to accept it" has "accept it"

# 6. Older Xcode warns but continues.
start old-xcode-warning STUB_XCODE_VERSION=16.4
run --no-install
check "succeeds" [ $RC -eq 0 ]
check "warns about Xcode 26" has "built and tested with Xcode 26"
check "uses ad-hoc local build mode" has "Signing mode: Ad-hoc local build"

start local-adhoc-308 STUB_IDENTITIES=none STUB_BUILD_NUMBER=449
write_app "$T/Applications/Ambulando.app" 0.1.0 308
run --local
check "local ad-hoc upgrade succeeds" [ $RC -eq 0 ]
check "explains Routines" has "Routines: unlock Ambulando, turn on Agents and enrol this Mac"
check "upgrades unprovisioned 308" [ "$(installed_build)" = 449 ]

start reject-stripped-xpc STUB_XPC_STRIP=1
enable_valid_dpk
run --require-dp-keychain
check "reject final XPC without profile" [ $RC -ne 0 ]
check "names Routine service" has "Routine service signing verification failed"

start signed-local
enable_valid_dpk
run --local --require-dp-keychain --no-open
check "signed local installation succeeds" [ $RC -eq 0 ]
check "signed build installed" [ "$(installed_build)" = 5 ]

start restricted-profile
enable_valid_dpk
stub system_profiler 'print -r -- "{\"SPHardwareDataType\":[{\"provisioning_UDID\":\"LOCAL\"}]}"'
plutil -insert ProvisionedDevices -json '["OTHER"]' "$T/routine.provisionprofile"
run --preflight
check "reject unregistered Mac" [ $RC -ne 0 ]
check "explains device registration" has "Register this Mac"
plutil -replace ProvisionedDevices -json '["OTHER","LOCAL"]' "$T/routine.provisionprofile"
run --preflight
check "accept registered Mac" [ $RC -eq 0 ]

start preflight-three
enable_valid_dpk
run --preflight
check "preflight succeeds with three profiles" [ $RC -eq 0 ]
check "preflight skips compilation" not called "xcodebuild -skipPackagePluginValidation"

start reject-two-profiles
enable_valid_dpk
rm "$T/routine.provisionprofile"
run --require-dp-keychain --no-install
check "reject missing third profile" [ $RC -ne 0 ]
check "names missing profile" has "Routine service provisioning profile check failed"

# The second identity matches the vault profiles. Keep it when neither has all three.
start vault-pair-only STUB_IDENTITIES=ambiguous STUB_BUILD_NUMBER=449
write_app "$T/Applications/Ambulando.app" 0.1.0 308
write_profile "$T/Applications/Ambulando.app/Contents/embedded.provisionprofile" TEAM123456 studio.otherstuff.ambulando.mac
prof_dir="$T/home/Library/Developer/Xcode/UserData/Provisioning Profiles"
write_profile "$prof_dir/app.provisionprofile" TEAM123456 studio.otherstuff.ambulando.mac
write_profile "$prof_dir/helper.provisionprofile" TEAM123456 studio.otherstuff.ambulando.mac.agent-host
run --require-dp-keychain --allow-unprovisioned
check "strict still needs Routine profile" [ $RC -ne 0 ]
run --preflight
check "Routine preflight rejects pair" [ $RC -ne 0 ]
run --no-open
check "pair installs by default" [ $RC -eq 0 ]
check "protected installation upgraded" [ "$(installed_build)" = 449 ]
check "app protected" [ -f "$T/Applications/Ambulando.app/Contents/embedded.provisionprofile" ]
check "host protected" [ -f "$T/Applications/Ambulando.app/Contents/Helpers/AmbulandoAgentHost.app/Contents/embedded.provisionprofile" ]
check "XPC has no protected group" called "ENTITLEMENTS[studio.otherstuff.ambulando.mac.routines.xpc]=none"
check "points to machine setup" has "Routines: unlock Ambulando, turn on Agents and enrol this Mac"
STUB_ENV+=(AMBULANDO_ROUTINE_PROVISIONING_PROFILE=$T/missing)
run --no-open
check "invalid pinned Routine profile fails" [ $RC -ne 0 ]
check "names invalid pin" has "Routine service provisioning profile check failed"

# Pete's ordinary install without signing credentials.
start default-install-adhoc-no-cert-no-profiles STUB_IDENTITIES=none
write_app "$T/Applications/Ambulando.app" 0.1.0 2
run --allow-unprovisioned
check "succeeds ad-hoc without cert or profiles" [ $RC -eq 0 ]
check "reports ad-hoc signing" has "no Developer ID Application or Apple Development identity found"
check "reports ad-hoc local vault mode" has "Signing mode: Ad-hoc local build (no Apple provisioning)"
check "one automatic approval across app and helper" has "At most one automatic Keychain approval"
check "separate import is explicit" has "Previous agent keys may require explicit import"
check "signs app ad-hoc" called "--sign - ${ROOT:A}/build/mac-release-arm64/Build/Products/Release/Ambulando.app"
check "signs helper ad-hoc" called "--sign - ${ROOT:A}/build/mac-release-arm64/Build/Products/Release/Ambulando.app/Contents/Helpers/AmbulandoAgentHost.app"
check "app has no DPK keychain-access-groups" called "ENTITLEMENTS[Ambulando.app]=none"
check "helper has no DPK keychain-access-groups" called "ENTITLEMENTS[AmbulandoAgentHost.app]=none"
check "no app embedded profile" [ ! -f "$T/Applications/Ambulando.app/Contents/embedded.provisionprofile" ]
check "no helper embedded profile" [ ! -f "$T/Applications/Ambulando.app/Contents/Helpers/AmbulandoAgentHost.app/Contents/embedded.provisionprofile" ]
check "verifies ad-hoc bundles" has "Verified ad-hoc/unprovisioned app (studio.otherstuff.ambulando.mac) and helper (studio.otherstuff.ambulando.mac.agent-host)"
check "installs build 5" [ "$(installed_build)" = 5 ]
check "reports running copy" has "Running: $T/Applications/Ambulando.app, Ambulando 0.1.0 (build 5)"
check "no temp leftovers" no_dpk_temp_leftovers

# 7b. Local signed build (cert present, no provisioning profiles) installs cleanly in login-Keychain vault mode.
start default-install-signed-without-profiles STUB_IDENTITIES=devid
write_app "$T/Applications/Ambulando.app" 0.1.0 2
run --no-open
check "succeeds without profiles when --require-dp-keychain is not set" [ $RC -eq 0 ]
check "uses Developer ID" has "Signing with: Developer ID Application: Tester (TEAM123456)"
check "reports non-DPK local signed mode" has "Signing mode: Local signed build without Data Protection Keychain profiles"
check "uses a secure timestamp" called "--timestamp --entitlements"
check "app has no unprovisioned DPK access group" called "ENTITLEMENTS[Ambulando.app]=none"
check "helper has no unprovisioned DPK access group" called "ENTITLEMENTS[AmbulandoAgentHost.app]=none"
check "installs build 5" [ "$(installed_build)" = 5 ]
check "no temp leftovers" no_dpk_temp_leftovers

# 7c. Isolated ad-hoc --no-install --package writes ZIP + SHA-256 into AMBULANDO_DIST_DIR without touching Applications or repo dist/.
start adhoc-package-isolated-dist STUB_IDENTITIES=none
STUB_ENV+=(AMBULANDO_DIST_DIR=$T/isolated-dist)
run --no-install --package
check "package uses universal cache" [ "$(<$ROOT/scratch)" = default ]
check "package keeps project compilation mode" not called "SWIFT_COMPILATION_MODE="
check "package keeps project optimization level" not called "SWIFT_OPTIMIZATION_LEVEL="
check "package builds both helper slices" [ "$(<$ROOT/agent-archs)" = "arm64 x86_64" ]
check "succeeds packaging ad-hoc" [ $RC -eq 0 ]
check "writes ZIP to isolated dist dir" [ -f "$T/isolated-dist/Ambulando-mac-0.1.0-5.zip" ]
check "writes SHA-256 to isolated dist dir" [ -f "$T/isolated-dist/Ambulando-mac-0.1.0-5.zip.sha256" ]
check "repo dist untouched" [ ! -d "$ROOT/dist" ]
check "Applications untouched" [ ! -e "$T/Applications/Ambulando.app" ]

# 7c2. CRITICAL: --require-dp-keychain --no-install --package still refuses missing prerequisites.
start package-require-dpk-refuses-missing-prerequisites STUB_IDENTITIES=devid
run --no-install --package --require-dp-keychain
check "exits non-zero" [ $RC -ne 0 ]
check "explains DPK prerequisite failure" has "Data Protection Keychain prerequisites failed"
check "no dist ZIP created" [ ! -d "$ROOT/dist" ]

# 7d. Full install with valid Developer ID + matching profiles: replace, readback, launch identity, stale copies.
start valid-dpk-full-install
enable_valid_dpk
write_app "$T/Applications/Ambulando.app" 0.1.0 2
write_app "$T/home/Applications/Ambulando.app" 0.1.0 2
print -r -- "$T/home/Applications/Ambulando.app" > "$T/mdfind"
run
check "succeeds" [ $RC -eq 0 ]
check "uses Developer ID" has "Signing with: Developer ID Application: Tester (TEAM123456)"
check "uses a secure timestamp" called "--timestamp --entitlements"
check "verifies app and helper DPK readiness" has "Verified Data Protection Keychain readiness for app (TEAM123456.studio.otherstuff.ambulando.mac) and helper (TEAM123456.studio.otherstuff.ambulando.mac.agent-host)"
check "shows the replaced version" has "currently 0.1.0 (build 2)"
check "reads back the installed version" has "Installed $T/Applications/Ambulando.app: Ambulando 0.1.0 (build 5)"
check "installed build is 5" [ "$(installed_build)" = 5 ]
check "lists the stale copy with its build" has "$T/home/Applications/Ambulando.app: 0.1.0 (build 2)"
check "reports the running copy" has "Running: $T/Applications/Ambulando.app, Ambulando 0.1.0 (build 5)"
check "points at Settings > About" has "Version 0.1.0 and Build 5"
check "no staging leftovers" no_leftovers
check "no temp file leftovers" no_dpk_temp_leftovers
check "stale copy left in place" [ -d "$T/home/Applications/Ambulando.app" ]

# 8. Developer ID preferred; --no-install without profiles builds cleanly in non-DPK login-Keychain mode.
start developer-id-no-profiles-no-install STUB_IDENTITIES=devid
run --no-install
check "succeeds for --no-install" [ $RC -eq 0 ]
check "uses Developer ID" has "Signing with: Developer ID Application: Tester (TEAM123456)"
check "uses a secure timestamp" called "--timestamp --entitlements"
check "reports non-DPK mode" has "Signing mode: Local signed build without Data Protection Keychain profiles"
check "nothing installed" [ ! -e "$T/Applications/Ambulando.app" ]

# 9. A failed identity lookup must never select ad-hoc signing.
start identity-lookup-error-refuses-require-dpk STUB_IDENTITIES=broken
write_app "$T/Applications/Ambulando.app" 0.1.0 2
run --no-open --require-dp-keychain
check "exits non-zero with --require-dp-keychain" [ $RC -ne 0 ]
check "existing app untouched" [ "$(installed_build)" = 2 ]

start identity-lookup-error STUB_IDENTITIES=broken
run --no-install
check "fails closed on lookup error" [ $RC -ne 0 ]
check "no ad-hoc fallback" not called "--sign - "

start hidden-certificate
write_app "$T/Applications/Ambulando.app" 0.1.0 2
print "$CERT_SHA1_DEVID" > "$T/cs-meta/Ambulando.app.identity"
print studio.otherstuff.ambulando.mac > "$T/cs-meta/Ambulando.app.identifier"
run
check "refuses implicit downgrade" has "certificate-signed installation"
check "existing app untouched" [ "$(installed_build)" = 2 ]

start ordinary-signing-check STUB_IDENTITIES=devid
run --check-signing
check "works without profiles" [ $RC -eq 0 ]
check "tests selected identity" has "Signing check passed for $CERT_SHA1_DEVID"
check "skips build" not called "xcodebuild -skipPackagePluginValidation"

start check-no-certificate
run --check-signing
check "no false pass for ad-hoc" [ $RC -ne 0 ]

# Drive a separate PTY with a fake signer. No real keychain or terminal is used.
start interactive-signing-recovery
check "terminal consent, native unlock and exact retry" /bin/zsh "$REPO/scripts/tests/mac-sign-recovery-test.sh"

# 9b. Explicit ad-hoc signing (AMBULANDO_SIGN_IDENTITY=-): works for install, fails with --require-dp-keychain or explicit profiles.
start explicit-ad-hoc-install-succeeds STUB_IDENTITIES=devid AMBULANDO_SIGN_IDENTITY=-
write_app "$T/Applications/Ambulando.app" 0.1.0 2
run --no-open
check "succeeds installing ad-hoc" [ $RC -eq 0 ]
check "says ad-hoc was requested" has "Signing ad-hoc (AMBULANDO_SIGN_IDENTITY=-)"
check "does not claim no identity was found" not has "no Developer ID Application or Apple Development identity found"
check "signs ad-hoc" called "--sign - "
check "installs build 5" [ "$(installed_build)" = 5 ]

start explicit-ad-hoc-refuses-require-dpk STUB_IDENTITIES=devid AMBULANDO_SIGN_IDENTITY=-
write_app "$T/Applications/Ambulando.app" 0.1.0 2
run --no-open --require-dp-keychain
check "exits non-zero with --require-dp-keychain" [ $RC -ne 0 ]
check "existing app untouched" [ "$(installed_build)" = 2 ]

start explicit-ad-hoc-refuses-explicit-profile STUB_IDENTITIES=devid AMBULANDO_SIGN_IDENTITY=-
write_profile "$T/mac.provisionprofile" "TEAM123456" "studio.otherstuff.ambulando.mac"
STUB_ENV+=(AMBULANDO_MAC_PROVISIONING_PROFILE=$T/mac.provisionprofile)
run --no-install
check "exits non-zero when profiles passed with ad-hoc" [ $RC -ne 0 ]
check "explains conflict" has "provisioning profiles were specified, but signing is ad-hoc"

for failure in locked denied; do
    start "probe-$failure" STUB_CODESIGN=$failure
    enable_valid_dpk
    run --no-install
    check "rejects inaccessible signing key" [ $RC -ne 0 ]
    check "fails before building" not called "xcodebuild -skipPackagePluginValidation"
    check "explains private key check" has "matching private key"
    expected=1
    [[ $failure == locked ]] && expected=2
    check "bounded probe attempts" [ "$(grep -c 'codesign --force.* /.*probe$' "$T/calls")" -eq $expected ]
    check "removes probe" [ -z "$(find "$T" -name probe)" ]
done

start retry-node STUB_CODESIGN=once
enable_valid_dpk
run --no-install
check "recovers transient Node signing failure" [ $RC -eq 0 ]
check "reports retry" has "Retrying codesign once"
check "same pinned Node signer twice" [ "$(grep -c "codesign --force.*--sign $CERT_SHA1_DEVID .*/bin/node$" "$T/calls")" -eq 2 ]

# 10. Signing failure: actionable, nothing installed.
start signing-fails STUB_CODESIGN=fail
enable_valid_dpk
write_app "$T/Applications/Ambulando.app" 0.1.0 2
run
check "exits non-zero" [ $RC -ne 0 ]
check "shows codesign's error" has "errSecInternalComponent"
check "explains key access" has "matching private key"
check "existing app untouched" [ "$(installed_build)" = 2 ]

# 11. Copy failure: existing app unchanged, staging removed.
start copy-fails STUB_DITTO=fail
enable_valid_dpk
write_app "$T/Applications/Ambulando.app" 0.1.0 2
run
check "exits non-zero" [ $RC -ne 0 ]
check "shows the copy error" has "No space left on device"
check "existing app untouched" [ "$(installed_build)" = 2 ]
check "no staging leftovers" no_leftovers

# 12. Swap failure: the previous app is put back.
start swap-fails STUB_MV=fail
enable_valid_dpk
write_app "$T/Applications/Ambulando.app" 0.1.0 2
run
check "exits non-zero" [ $RC -ne 0 ]
check "says the previous app was put back" has "the previous app was put back"
check "previous app restored" [ "$(installed_build)" = 2 ]
check "no staging leftovers" no_leftovers

# 13. A running copy that does not quit: refuse, nothing changed.
start running-refuses-to-quit STUB_QUIT=no
enable_valid_dpk
write_app "$T/Applications/Ambulando.app" 0.1.0 2
print -r -- "777 $T/Applications/Ambulando.app/Contents/MacOS/Ambulando" > "$T/procs"
run
check "exits non-zero" [ $RC -ne 0 ]
check "asks to quit it" has "Ambulando is still running"
check "asked it to quit politely" called "tell application id \"studio.otherstuff.ambulando.mac\" to quit"
check "existing app untouched" [ "$(installed_build)" = 2 ]

# 14. A running copy elsewhere is quit too; a Debug build (other bundle id) is ignored.
start isolated-upgrade STUB_QUIT=no STUB_BUILD_NUMBER=449
write_app "$T/home/Applications/Ambulando.app" 0.1.0 317
write_app "$T/Applications/Ambulando.app" 0.1.0 317
print -r -- "777 $T/home/Applications/Ambulando.app/Contents/MacOS/Ambulando" > "$T/procs"
run --isolated --local
check "isolated upgrade succeeds" [ $RC -eq 0 ]
check "isolated upgrade leaves other copies running" not called osascript
check "isolated upgrade never opens" not called "open "
print -r -- "777 $T/Applications/Ambulando.app/Contents/MacOS/Ambulando" > "$T/procs"
run --isolated --local
check "rejects active destination" [ $RC -ne 0 ]

start running-copy-elsewhere-quits
enable_valid_dpk
write_app "$T/home/Applications/Ambulando.app" 0.1.0 2
write_app "$T/debug/Ambulando.app" 0.1.0 9 studio.otherstuff.ambulando.mac.debug
print -r -- "777 $T/home/Applications/Ambulando.app/Contents/MacOS/Ambulando" > "$T/procs"
run --no-open
check "succeeds" [ $RC -eq 0 ]
check "quit the running copy" has "Quitting the running Ambulando"

start debug-build-running-is-ignored STUB_QUIT=no
enable_valid_dpk
write_app "$T/debug/Ambulando.app" 0.1.0 9 studio.otherstuff.ambulando.mac.debug
print -r -- "778 $T/debug/Ambulando.app/Contents/MacOS/Ambulando" > "$T/procs"
run --no-open
check "succeeds" [ $RC -eq 0 ]
check "does not try to quit it" not called osascript

# 15. Opening starts a different (stale) copy: reported as a failure after install.
start different-copy-launches
enable_valid_dpk
write_app "$T/home/Applications/Ambulando.app" 0.1.0 2
STUB_ENV+=(STUB_LAUNCHES=$T/home/Applications/Ambulando.app)
run
check "exits non-zero" [ $RC -ne 0 ]
check "names the copy that runs" has "a different copy is running: $T/home/Applications/Ambulando.app, 0.1.0 (build 2)"
check "says the install itself happened" has "$T/Applications/Ambulando.app was installed before this step"
check "new app installed" [ "$(installed_build)" = 5 ]

# 16. macOS older than the app's minimum: refuse before installing.
start macos-too-old STUB_OS=14.7
enable_valid_dpk
run
check "exits non-zero" [ $RC -ne 0 ]
check "explains the minimum" has "needs macOS 15.0 or later; this Mac runs 14.7"
check "nothing installed" [ ! -e "$T/Applications/Ambulando.app" ]

# 17. An interrupted earlier install (app moved aside, not replaced) is restored, then updated.
start interrupted-earlier-install
enable_valid_dpk
write_app "$T/Applications/.Ambulando.app.previous" 0.1.0 2
run --no-open
check "succeeds" [ $RC -eq 0 ]
check "restores the set-aside app first" has "Restoring $T/Applications/Ambulando.app"
check "then installs build 5" [ "$(installed_build)" = 5 ]
check "no staging leftovers" no_leftovers

# 18. --no-install builds and signs only.
start no-install
run --no-install
check "succeeds" [ $RC -eq 0 ]
check "built line" has "Built Ambulando 0.1.0 (build 5)"
check "nothing installed" [ ! -e "$T/Applications/Ambulando.app" ]
check "nothing opened" not called "open "
check "verifies ad-hoc bundles" has "Verified ad-hoc/unprovisioned app"

check "default uses incremental compilation" called "SWIFT_COMPILATION_MODE=singlefile"
check "default keeps Release -O for package targets" called "SWIFT_OPTIMIZATION_LEVEL=-O"
check "defers agent staging" called "AMBULANDO_INSTALLER_STAGES_AGENT=YES"
check "default helper is native" [ "$(<$ROOT/agent-archs)" = arm64 ]
check "native helper cache" [ "$(<$ROOT/scratch)" = "${ROOT:A}/build/local-agent-release-arm64" ]
check "native app" called " ARCHS=arm64 "
check "records phase times" grep -Eq 'exit=0 .*xcode=[0-9.]+s companion=[0-9.]+s .*verify=.*total=' "$ROOT/build/mac-install-timings.log"
STUB_ENV+=(STUB_BUILD=swifterror)
run --no-install
check "appends failure" grep -q 'exit=1 .*xcode=.*total=' "$ROOT/build/mac-install-timings.log"
check "retains both runs" [ "$(wc -l < "$ROOT/build/mac-install-timings.log")" -eq 2 ]

start unavailable-timing-log
mkdir -p "$ROOT/build/mac-install-timings.log"
run --no-install
check "timing error does not fail build" [ $RC -eq 0 ]
check "timing warning" has "cannot append installer timings"
check "still prints timings" has "total="
STUB_ENV+=(STUB_BUILD=swifterror)
run --no-install
check "timing error preserves failure" [ $RC -eq 1 ]
check "original failure reported" has "the app did not build"

start intel-release
stub sysctl 'print 0'
stub uname 'if [[ $1 == -m ]]; then print x86_64; else print Darwin; fi'
run --no-install
check "Intel succeeds" [ $RC -eq 0 ]
check "Intel app" called " ARCHS=x86_64 "
check "Intel helper" [ "$(<$ROOT/agent-archs)" = x86_64 ]

start local-release
stub sysctl 'print 1'
run --local --no-install
check "uses incremental Release compilation" called "SWIFT_COMPILATION_MODE=singlefile"
check "local succeeds" [ $RC -eq 0 ]
check "separate derived data" called "/build/mac-release-arm64 "
check "Apple Silicon slice" called " ARCHS=arm64 "
check "matching local helper" [ "$(<$ROOT/agent-archs)" = arm64 ]

start local-package
run --local --package
check "rejects local distribution" [ $RC -eq 2 ]
check "fails before building" not called "xcodebuild"

# 19. build-board-editor.sh: bun install failure is explained (stub bun in a temporary HOME).
CASE=board-editor-bun-install-failure; print -r -- "- $CASE"
E=$WORK/$CASE; mkdir -p "$E/scripts" "$E/BoardEditor/web" "$E/home/.bun/bin"
cp "$REPO/scripts/build-board-editor.sh" "$E/scripts/"
print '{}' > "$E/BoardEditor/package.json"; print '{}' > "$E/BoardEditor/bun.lock"; print '' > "$E/BoardEditor/vite.config.mjs"
print 'x' > "$E/BoardEditor/web/main.js"
print '#!/bin/zsh\n[[ $1 == --version ]] && { print 1.0.0; exit 0 }\n[[ $1 == install ]] && { print -u2 "lockfile could not be read"; exit 1 }\nexit 0' > "$E/home/.bun/bin/bun"
chmod +x "$E/home/.bun/bin/bun"
OUT=$(env -i PATH=/usr/bin:/bin HOME=$E/home zsh "$E/scripts/build-board-editor.sh" 2>&1); RC=$?
check "exits non-zero" [ $RC -ne 0 ]
check "prints the bun version" has "Using bun 1.0.0"
check "shows bun's own message" has "lockfile could not be read"
check "explains the failure" has "bun install --frozen-lockfile failed (exit 1)"
check "suggests updating bun" has "bun upgrade"

# 20. build-board-editor.sh rejects Bun 1.2 before running install.
CASE=board-editor-old-bun-preflight; print -r -- "- $CASE"
E=$WORK/$CASE; mkdir -p "$E/scripts" "$E/BoardEditor/web" "$E/home/.bun/bin"
cp "$REPO/scripts/build-board-editor.sh" "$E/scripts/"
print '{}' > "$E/BoardEditor/package.json"; print '{"lockfileVersion": 2}' > "$E/BoardEditor/bun.lock"; print '' > "$E/BoardEditor/vite.config.mjs"
print 'x' > "$E/BoardEditor/web/main.js"
print '#!/bin/zsh\n[[ $1 == --version ]] && { print 1.2.22; exit 0 }\nprint -u2 "unexpected bun command: $*"; exit 99' > "$E/home/.bun/bin/bun"
chmod +x "$E/home/.bun/bin/bun"
OUT=$(env -i PATH=/usr/bin:/bin HOME=$E/home zsh "$E/scripts/build-board-editor.sh" 2>&1); RC=$?
check "exits non-zero" [ $RC -ne 0 ]
check "explains the incompatible versions" has "bun 1.2.22 cannot read BoardEditor/bun.lock (lockfile version 2)"
check "suggests Bun 1.3 or newer" has "Upgrade bun to 1.3 or newer with: bun upgrade"
check "does not try to install" not has "unexpected bun command: install"

# 21. Data Protection Keychain provisioning profiles embed separately for app and helper with isolated access groups.
start dpk-separate-profiles STUB_IDENTITIES=devid
write_profile "$T/mac.provisionprofile" "TEAM123456" "studio.otherstuff.ambulando.mac" "2099-01-01T00:00:00Z" "$CERT_B64_DEVID" "<array><string>TEAM123456.*</string></array>"
write_profile "$T/routine.provisionprofile" "TEAM123456" "studio.otherstuff.ambulando.mac.routines" "2099-01-01T00:00:00Z" "$CERT_B64_DEVID" "<array><string>TEAM123456.*</string></array>"
STUB_ENV+=(AMBULANDO_ROUTINE_PROVISIONING_PROFILE=$T/routine.provisionprofile)
write_profile "$T/helper.provisionprofile" "TEAM123456" "studio.otherstuff.ambulando.mac.agent-host" "2099-01-01T00:00:00Z" "$CERT_B64_DEVID" "<array><string>TEAM123456.*</string></array>"
STUB_ENV+=(AMBULANDO_MAC_PROVISIONING_PROFILE=$T/mac.provisionprofile AMBULANDO_AGENT_HOST_PROVISIONING_PROFILE=$T/helper.provisionprofile)
run --no-install --require-dp-keychain
check "succeeds with matching team-wildcard profiles" [ $RC -eq 0 ]
check "enables DP Keychain for app" has "Data Protection Keychain enabled for app (isolated access group: TEAM123456.studio.otherstuff.ambulando.mac)"
check "enables DP Keychain for helper" has "Data Protection Keychain enabled for helper (isolated access group: TEAM123456.studio.otherstuff.ambulando.mac.agent-host)"
check "signs XPC with isolated group" called "ENTITLEMENTS[studio.otherstuff.ambulando.mac.routines.xpc]=TEAM123456.studio.otherstuff.ambulando.mac.routines"
check "signs app with app-only access group" called "ENTITLEMENTS[Ambulando.app]=TEAM123456.studio.otherstuff.ambulando.mac"
check "signs helper with helper-only access group" called "ENTITLEMENTS[AmbulandoAgentHost.app]=TEAM123456.studio.otherstuff.ambulando.mac.agent-host"
check "embeds app provisioning profile" [ -f "$ROOT/build/mac-release-arm64/Build/Products/Release/Ambulando.app/Contents/embedded.provisionprofile" ]
check "embeds helper provisioning profile" [ -f "$ROOT/build/mac-release-arm64/Build/Products/Release/Ambulando.app/Contents/Helpers/AmbulandoAgentHost.app/Contents/embedded.provisionprofile" ]
check "no temp leftovers" no_dpk_temp_leftovers

# 22. Swapped/mismatched provisioning profile is rejected before signing or installing.
start dpk-mismatched-profile STUB_IDENTITIES=devid
write_profile "$T/wrong-for-helper.provisionprofile" "TEAM123456" "studio.otherstuff.ambulando.mac"
STUB_ENV+=(AMBULANDO_AGENT_HOST_PROVISIONING_PROFILE=$T/wrong-for-helper.provisionprofile)
run --no-install
check "exits non-zero on bundle mismatch" [ $RC -ne 0 ]
check "explains application-identifier mismatch" has "does not match required 'TEAM123456.studio.otherstuff.ambulando.mac.agent-host'"

# 23. --require-dp-keychain fails explicitly on ad-hoc signing or missing profiles even with --no-install.
start dpk-required-fails-adhoc STUB_IDENTITIES=none
run --no-install --require-dp-keychain
check "exits non-zero when ad-hoc" [ $RC -ne 0 ]
check "explains stable signing prerequisite" has "Data Protection Keychain prerequisites require a stable signing identity"
check "nothing installed" [ ! -e "$T/Applications/Ambulando.app" ]

start dpk-required-fails-missing-profile STUB_IDENTITIES=devid
run --no-install --require-dp-keychain
check "exits non-zero when profile missing" [ $RC -ne 0 ]
check "explains missing provisioning profile" has "no matching valid macOS provisioning profile found"
check "nothing installed" [ ! -e "$T/Applications/Ambulando.app" ]

# 24. Expired provisioning profile and missing ExpirationDate are both rejected (fail closed).
start dpk-expired-profile STUB_IDENTITIES=devid
write_profile "$T/mac.provisionprofile" "TEAM123456" "studio.otherstuff.ambulando.mac" "2020-01-01T00:00:00Z"
write_profile "$T/helper.provisionprofile" "TEAM123456" "studio.otherstuff.ambulando.mac.agent-host"
STUB_ENV+=(AMBULANDO_MAC_PROVISIONING_PROFILE=$T/mac.provisionprofile AMBULANDO_AGENT_HOST_PROVISIONING_PROFILE=$T/helper.provisionprofile)
run --no-open
check "exits non-zero on expired profile" [ $RC -ne 0 ]
check "explains profile is expired" has "provisioning profile is expired"
check "nothing installed" [ ! -e "$T/Applications/Ambulando.app" ]

start dpk-missing-expiry STUB_IDENTITIES=devid
write_profile "$T/mac.provisionprofile" "TEAM123456" "studio.otherstuff.ambulando.mac" "NONE"
write_profile "$T/helper.provisionprofile" "TEAM123456" "studio.otherstuff.ambulando.mac.agent-host"
STUB_ENV+=(AMBULANDO_MAC_PROVISIONING_PROFILE=$T/mac.provisionprofile AMBULANDO_AGENT_HOST_PROVISIONING_PROFILE=$T/helper.provisionprofile)
run --no-open
check "exits non-zero on missing ExpirationDate" [ $RC -ne 0 ]
check "explains missing ExpirationDate" has "missing ExpirationDate"
check "nothing installed" [ ! -e "$T/Applications/Ambulando.app" ]

# 25. Signing certificate membership: profile missing chosen signing cert is rejected.
start dpk-cert-not-in-profile STUB_IDENTITIES=devid
write_profile "$T/mac.provisionprofile" "TEAM123456" "studio.otherstuff.ambulando.mac" "2099-01-01T00:00:00Z" "$CERT_B64_OTHER"
write_profile "$T/helper.provisionprofile" "TEAM123456" "studio.otherstuff.ambulando.mac.agent-host"
STUB_ENV+=(AMBULANDO_MAC_PROVISIONING_PROFILE=$T/mac.provisionprofile AMBULANDO_AGENT_HOST_PROVISIONING_PROFILE=$T/helper.provisionprofile)
run --no-open
check "exits non-zero when signing cert not in DeveloperCertificates" [ $RC -ne 0 ]
check "explains cert membership failure" has "DeveloperCertificates does not include signing certificate $CERT_SHA1_DEVID"
check "nothing installed" [ ! -e "$T/Applications/Ambulando.app" ]

# 26. Team ID mismatch and iOS platform profile are rejected.
start dpk-team-mismatch STUB_IDENTITIES=devid
write_profile "$T/mac.provisionprofile" "OTHER99999" "studio.otherstuff.ambulando.mac"
write_profile "$T/helper.provisionprofile" "TEAM123456" "studio.otherstuff.ambulando.mac.agent-host"
STUB_ENV+=(AMBULANDO_MAC_PROVISIONING_PROFILE=$T/mac.provisionprofile AMBULANDO_AGENT_HOST_PROVISIONING_PROFILE=$T/helper.provisionprofile)
run --no-open
check "exits non-zero on team mismatch" [ $RC -ne 0 ]
check "explains TeamIdentifier mismatch" has "TeamIdentifier 'OTHER99999' does not match signing identity team 'TEAM123456'"

start dpk-ios-profile-rejected STUB_IDENTITIES=devid
write_profile "$T/mac.provisionprofile" "TEAM123456" "studio.otherstuff.ambulando.mac" "2099-01-01T00:00:00Z" "$CERT_B64_DEVID" "<array><string>TEAM123456.studio.otherstuff.ambulando.mac</string></array>" "<array><string>iOS</string></array>"
write_profile "$T/helper.provisionprofile" "TEAM123456" "studio.otherstuff.ambulando.mac.agent-host"
STUB_ENV+=(AMBULANDO_MAC_PROVISIONING_PROFILE=$T/mac.provisionprofile AMBULANDO_AGENT_HOST_PROVISIONING_PROFILE=$T/helper.provisionprofile)
run --no-open
check "exits non-zero on iOS profile" [ $RC -ne 0 ]
check "explains non-OSX profile" has "not a macOS (OSX) profile"

# 27. keychain-access-groups exact match: prefix/substring (agent-host group for main app) is rejected.
start dpk-access-group-substring-rejected STUB_IDENTITIES=devid
write_profile "$T/mac.provisionprofile" "TEAM123456" "studio.otherstuff.ambulando.mac" "2099-01-01T00:00:00Z" "$CERT_B64_DEVID" "<array><string>TEAM123456.studio.otherstuff.ambulando.mac.agent-host</string></array>"
write_profile "$T/helper.provisionprofile" "TEAM123456" "studio.otherstuff.ambulando.mac.agent-host"
STUB_ENV+=(AMBULANDO_MAC_PROVISIONING_PROFILE=$T/mac.provisionprofile AMBULANDO_AGENT_HOST_PROVISIONING_PROFILE=$T/helper.provisionprofile)
run --no-open
check "exits non-zero on substring-only access group" [ $RC -ne 0 ]
check "explains access group mismatch" has "keychain-access-groups does not authorize 'TEAM123456.studio.otherstuff.ambulando.mac'"

# 28. Independent helper readiness verification catches broken helper BEFORE replacing installed app.
start helper-missing-profile-caught-before-install STUB_HELPER_STRIP_PROFILE=1
enable_valid_dpk
write_app "$T/Applications/Ambulando.app" 0.1.0 2
run --no-open
check "exits non-zero when helper lacks embedded profile" [ $RC -ne 0 ]
check "reports missing helper embedded profile" has "missing Contents/embedded.provisionprofile"
check "existing working app untouched" [ "$(installed_build)" = 2 ]

start helper-adhoc-caught-before-install STUB_HELPER_ADHOC=1
enable_valid_dpk
write_app "$T/Applications/Ambulando.app" 0.1.0 2
run --no-open
check "exits non-zero when helper is signed ad-hoc" [ $RC -ne 0 ]
check "reports ad-hoc helper" has "signed ad-hoc"
check "existing working app untouched" [ "$(installed_build)" = 2 ]

start helper-leaked-access-group-caught-before-install STUB_HELPER_BAD_ENTITLEMENTS=1
enable_valid_dpk
write_app "$T/Applications/Ambulando.app" 0.1.0 2
run --no-open
check "exits non-zero when helper has extra keychain-access-group" [ $RC -ne 0 ]
check "reports non-isolated access group" has "must be strictly isolated"
check "existing working app untouched" [ "$(installed_build)" = 2 ]

# 29. SHA-1 signing identity (AMBULANDO_SIGN_IDENTITY=<40-hex>) resolves display name, uses --timestamp, and installs.
start sha1-signing-identity STUB_IDENTITIES=ambiguous AMBULANDO_SIGN_IDENTITY=$CERT_SHA1_DEVID
write_profile "$T/mac.provisionprofile" "TEAM123456" "studio.otherstuff.ambulando.mac"
write_profile "$T/routine.provisionprofile" "TEAM123456" "studio.otherstuff.ambulando.mac.routines"
STUB_ENV+=(AMBULANDO_ROUTINE_PROVISIONING_PROFILE=$T/routine.provisionprofile)
write_profile "$T/helper.provisionprofile" "TEAM123456" "studio.otherstuff.ambulando.mac.agent-host"
STUB_ENV+=(AMBULANDO_MAC_PROVISIONING_PROFILE=$T/mac.provisionprofile AMBULANDO_AGENT_HOST_PROVISIONING_PROFILE=$T/helper.provisionprofile)
run --no-open
check "succeeds with SHA-1 identity" [ $RC -eq 0 ]
check "resolves display name and team" has "Signing with: Developer ID Application: Tester (TEAM123456) (team TEAM123456)"
check "enables secure timestamp for Developer ID SHA-1" called "--timestamp --entitlements"
check "installs build 5" [ "$(installed_build)" = 5 ]

# 30. Auto-discovery skips expired/wrong-cert profiles in Xcode directory and picks the valid one.
start auto-discovery-skips-bad-profiles STUB_IDENTITIES=ambiguous
prof_dir="$T/home/Library/Developer/Xcode/UserData/Provisioning Profiles"
write_profile "$prof_dir/01-expired-app.provisionprofile" "TEAM123456" "studio.otherstuff.ambulando.mac" "2020-01-01T00:00:00Z"
write_profile "$prof_dir/02-wrong-cert-app.provisionprofile" "TEAM123456" "studio.otherstuff.ambulando.mac" "2099-01-01T00:00:00Z" "$CERT_B64_OTHER"
write_profile "$prof_dir/03-valid-app.provisionprofile" "TEAM123456" "studio.otherstuff.ambulando.mac"
write_profile "$prof_dir/05-routine.provisionprofile" "TEAM123456" "studio.otherstuff.ambulando.mac.routines"
write_profile "$prof_dir/04-valid-helper.provisionprofile" "TEAM123456" "studio.otherstuff.ambulando.mac.agent-host"
run --no-open
check "succeeds via auto-discovery" [ $RC -eq 0 ]
check "installs build 5" [ "$(installed_build)" = 5 ]

# 31. Safe temp filenames: dpk_mktemp creates randomized files (no literal XXXXXX) and cleans up.
CASE=safe-temp-names; print -r -- "- $CASE"
TMP_CHECK_DIR="$WORK/$CASE"; mkdir -p "$TMP_CHECK_DIR"
OUT=$(TMPDIR="$TMP_CHECK_DIR" zsh -c 'source "$1"; f1=$(dpk_mktemp "ambulando-profile"); f2=$(dpk_mktemp "ambulando-profile"); print "$f1|$f2"; rm -f "$f1" "$f2"' _ "$REPO/scripts/mac-dp-keychain-sign.sh" 2>&1); RC=$?
f1=${OUT%%|*}; f2=${OUT#*|}
check "dpk_mktemp succeeds" [ $RC -eq 0 ]
check "first temp name is randomized (no XXXXXX)" not has "XXXXXX"
check "two temp calls produce distinct names" [ "$f1" != "$f2" ]

# 32. Apple Development certificate with distinct display-name user suffix (USER999999) vs Subject OU Team ID (TEAM123456).
start appledev-distinct-user-suffix-vs-team STUB_IDENTITIES=appledev
write_profile "$T/mac.provisionprofile" "TEAM123456" "studio.otherstuff.ambulando.mac" "2099-01-01T00:00:00Z" "$CERT_B64_APPLEDEV"
write_profile "$T/routine.provisionprofile" "TEAM123456" "studio.otherstuff.ambulando.mac.routines" "2099-01-01T00:00:00Z" "$CERT_B64_APPLEDEV"
STUB_ENV+=(AMBULANDO_ROUTINE_PROVISIONING_PROFILE=$T/routine.provisionprofile)
write_profile "$T/helper.provisionprofile" "TEAM123456" "studio.otherstuff.ambulando.mac.agent-host" "2099-01-01T00:00:00Z" "$CERT_B64_APPLEDEV"
STUB_ENV+=(AMBULANDO_MAC_PROVISIONING_PROFILE=$T/mac.provisionprofile AMBULANDO_AGENT_HOST_PROVISIONING_PROFILE=$T/helper.provisionprofile)
run --no-open
check "succeeds when Apple Development display suffix differs from cert OU Team ID" [ $RC -eq 0 ]
check "derives team from cert OU rather than display suffix" has "Signing with: Apple Development: Tester (USER999999) (team TEAM123456)"
check "does not use Developer ID timestamp flag" called "--timestamp=none --entitlements"
check "signs app with OU team access group" called "ENTITLEMENTS[Ambulando.app]=TEAM123456.studio.otherstuff.ambulando.mac"
check "signs helper with OU team access group" called "ENTITLEMENTS[AmbulandoAgentHost.app]=TEAM123456.studio.otherstuff.ambulando.mac.agent-host"
check "verifies DPK readiness with OU team" has "Verified Data Protection Keychain readiness for app (TEAM123456.studio.otherstuff.ambulando.mac) and helper (TEAM123456.studio.otherstuff.ambulando.mac.agent-host)"
check "installs build 5" [ "$(installed_build)" = 5 ]

# 33. Profile mistakenly keyed to Apple Development display-name user suffix (USER999999) is rejected.
start appledev-rejects-user-suffix-team-profile STUB_IDENTITIES=appledev
write_profile "$T/mac.provisionprofile" "USER999999" "studio.otherstuff.ambulando.mac" "2099-01-01T00:00:00Z" "$CERT_B64_APPLEDEV"
write_profile "$T/routine.provisionprofile" "TEAM123456" "studio.otherstuff.ambulando.mac.routines" "2099-01-01T00:00:00Z" "$CERT_B64_APPLEDEV"
STUB_ENV+=(AMBULANDO_ROUTINE_PROVISIONING_PROFILE=$T/routine.provisionprofile)
write_profile "$T/helper.provisionprofile" "TEAM123456" "studio.otherstuff.ambulando.mac.agent-host" "2099-01-01T00:00:00Z" "$CERT_B64_APPLEDEV"
STUB_ENV+=(AMBULANDO_MAC_PROVISIONING_PROFILE=$T/mac.provisionprofile AMBULANDO_AGENT_HOST_PROVISIONING_PROFILE=$T/helper.provisionprofile)
run --no-open
check "exits non-zero when profile uses display suffix instead of cert OU team" [ $RC -ne 0 ]
check "reports TeamIdentifier mismatch against cert OU team" has "TeamIdentifier 'USER999999' does not match signing identity team 'TEAM123456'"
check "nothing installed" [ ! -e "$T/Applications/Ambulando.app" ]

# 34. Exact SHA-1 matching disambiguates multiple certs sharing the same CN with different OU teams (and exercises -a -p fallback).
start appledev-sha1-disambiguates-same-cn-different-ou STUB_IDENTITIES=appledev_same_cn STUB_FIND_CERT_CN_MISS=1 AMBULANDO_SIGN_IDENTITY=$CERT_SHA1_APPLEDEV
write_profile "$T/mac.provisionprofile" "TEAM123456" "studio.otherstuff.ambulando.mac" "2099-01-01T00:00:00Z" "$CERT_B64_APPLEDEV"
write_profile "$T/routine.provisionprofile" "TEAM123456" "studio.otherstuff.ambulando.mac.routines" "2099-01-01T00:00:00Z" "$CERT_B64_APPLEDEV"
STUB_ENV+=(AMBULANDO_ROUTINE_PROVISIONING_PROFILE=$T/routine.provisionprofile)
write_profile "$T/helper.provisionprofile" "TEAM123456" "studio.otherstuff.ambulando.mac.agent-host" "2099-01-01T00:00:00Z" "$CERT_B64_APPLEDEV"
STUB_ENV+=(AMBULANDO_MAC_PROVISIONING_PROFILE=$T/mac.provisionprofile AMBULANDO_AGENT_HOST_PROVISIONING_PROFILE=$T/helper.provisionprofile)
run --no-open
check "succeeds selecting exact SHA-1 cert OU over earlier same-CN cert" [ $RC -eq 0 ]
check "resolves exact cert OU TEAM123456" has "Signing with: Apple Development: Tester (USER999999) (team TEAM123456)"
check "installs build 5" [ "$(installed_build)" = 5 ]

# 35. Missing Subject OU fails closed and never falls back to the display name parenthetical suffix.
start appledev-missing-ou-no-display-suffix-fallback STUB_IDENTITIES=appledev_no_ou
write_profile "$T/mac.provisionprofile" "USER999999" "studio.otherstuff.ambulando.mac" "2099-01-01T00:00:00Z" "$CERT_B64_NO_OU"
write_profile "$T/helper.provisionprofile" "USER999999" "studio.otherstuff.ambulando.mac.agent-host" "2099-01-01T00:00:00Z" "$CERT_B64_NO_OU"
STUB_ENV+=(AMBULANDO_MAC_PROVISIONING_PROFILE=$T/mac.provisionprofile AMBULANDO_AGENT_HOST_PROVISIONING_PROFILE=$T/helper.provisionprofile)
run --no-open
check "exits non-zero when cert has no Subject OU" [ $RC -ne 0 ]
check "explains missing Subject OU Team ID" has "could not determine 10-character Apple Team ID from Subject OU"
check "nothing installed" [ ! -e "$T/Applications/Ambulando.app" ]

# 36. Signed bundle TeamIdentifier mismatch (e.g. codesign -dvv reports wrong TeamIdentifier) is caught before install.
start signed-bundle-wrong-team-caught-before-install STUB_IDENTITIES=appledev STUB_CODESIGN_WRONG_TEAM=USER999999
write_profile "$T/mac.provisionprofile" "TEAM123456" "studio.otherstuff.ambulando.mac" "2099-01-01T00:00:00Z" "$CERT_B64_APPLEDEV"
write_profile "$T/routine.provisionprofile" "TEAM123456" "studio.otherstuff.ambulando.mac.routines" "2099-01-01T00:00:00Z" "$CERT_B64_APPLEDEV"
STUB_ENV+=(AMBULANDO_ROUTINE_PROVISIONING_PROFILE=$T/routine.provisionprofile)
write_profile "$T/helper.provisionprofile" "TEAM123456" "studio.otherstuff.ambulando.mac.agent-host" "2099-01-01T00:00:00Z" "$CERT_B64_APPLEDEV"
STUB_ENV+=(AMBULANDO_MAC_PROVISIONING_PROFILE=$T/mac.provisionprofile AMBULANDO_AGENT_HOST_PROVISIONING_PROFILE=$T/helper.provisionprofile)
write_app "$T/Applications/Ambulando.app" 0.1.0 2
run --no-open
check "exits non-zero when signed bundle TeamIdentifier mismatches cert OU team" [ $RC -ne 0 ]
check "reports signed TeamIdentifier mismatch" has "code signature TeamIdentifier 'USER999999' does not match expected 'TEAM123456'"
check "existing working app untouched" [ "$(installed_build)" = 2 ]

# 37. CRITICAL ANTI-DOWNGRADE: Refuses to replace an existing Data Protection Keychain installation with an ad-hoc build.
start refuses-downgrade-existing-dpk-install-with-adhoc STUB_IDENTITIES=none
write_app "$T/Applications/Ambulando.app" 0.1.0 2
write_profile "$T/Applications/Ambulando.app/Contents/embedded.provisionprofile" "TEAM123456" "studio.otherstuff.ambulando.mac"
run --no-open
check "exits non-zero when replacing DPK install with ad-hoc" [ $RC -ne 0 ]
check "explains DPK downgrade refusal" has "refusing to downgrade it with an ad-hoc or unprovisioned build"
check "does not build" not called "xcodebuild -skipPackagePluginValidation"
check "existing DPK app untouched" [ "$(installed_build)" = 2 ]
check "no temp leftovers" no_dpk_temp_leftovers

# 37b. Anti-downgrade also triggers when existing install carries signed DPK entitlements (even without embedded profile file).
start refuses-downgrade-existing-dpk-entitlements STUB_IDENTITIES=none
write_app "$T/Applications/Ambulando.app" 0.1.0 2
cat > "$T/Applications/Ambulando.app/.stub-entitlements" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>com.apple.application-identifier</key><string>TEAM123456.studio.otherstuff.ambulando.mac</string>
<key>keychain-access-groups</key><array><string>TEAM123456.studio.otherstuff.ambulando.mac</string></array>
</dict></plist>
PLIST
run --no-open
check "exits non-zero when existing install has DPK entitlements" [ $RC -ne 0 ]
check "explains DPK downgrade refusal" has "refusing to downgrade it with an ad-hoc or unprovisioned build"
check "existing DPK app untouched" [ "$(installed_build)" = 2 ]
check "no temp leftovers" no_dpk_temp_leftovers

# 38. Partial auto-discovered profiles (only 1 of 2 present in Xcode dir) stay consistent in non-DPK mode (no half-provisioned bundle).
start partial-autodiscovered-profiles-stay-consistent STUB_IDENTITIES=devid
prof_dir="$T/home/Library/Developer/Xcode/UserData/Provisioning Profiles"
write_profile "$prof_dir/01-only-app.provisionprofile" "TEAM123456" "studio.otherstuff.ambulando.mac"
run --no-open --allow-unprovisioned
check "succeeds consistently in non-DPK mode" [ $RC -eq 0 ]
check "explains local setup" has "Routines: unlock Ambulando, turn on Agents and enrol this Mac"
check "does not embed stale app profile" [ ! -f "$T/Applications/Ambulando.app/Contents/embedded.provisionprofile" ]
check "does not embed helper profile" [ ! -f "$T/Applications/Ambulando.app/Contents/Helpers/AmbulandoAgentHost.app/Contents/embedded.provisionprofile" ]
check "app has no unprovisioned DPK entitlements" called "ENTITLEMENTS[Ambulando.app]=none"
check "helper has no unprovisioned DPK entitlements" called "ENTITLEMENTS[AmbulandoAgentHost.app]=none"
check "installs build 5" [ "$(installed_build)" = 5 ]

# 39. Explicitly supplied single profile (missing the partner profile) fails closed rather than silently dropping it.
start explicit-single-profile-fails-closed STUB_IDENTITIES=devid
write_profile "$T/mac.provisionprofile" "TEAM123456" "studio.otherstuff.ambulando.mac"
STUB_ENV+=(AMBULANDO_MAC_PROVISIONING_PROFILE=$T/mac.provisionprofile)
run --no-install
check "exits non-zero when only one explicit profile is provided and partner is missing" [ $RC -ne 0 ]
check "explains helper profile check failed" has "helper provisioning profile check failed"

# 40. Explicitly requested missing signing identity fails closed (never silently downgrades to ad-hoc).
start explicit-missing-identity-fails-closed STUB_IDENTITIES=none AMBULANDO_SIGN_IDENTITY="Developer ID Application: Missing (NOPE123456)"
run --no-install
check "exits non-zero when explicit identity is missing" [ $RC -ne 0 ]
check "reports signing identity validation failed" has "signing identity validation failed"

# 41. Build diagnostics: evidence-based per-module reporting, plugin/wrapper vs C distinction, no guessing.
CASE=build-diagnostics-evidence; print -r -- "- $CASE"
D=$WORK/$CASE
mkdir -p "$D/repo/AmbulandoCore/Sources/AmbulandoSyncCrypto" \
         "$D/repo/AmbulandoCore/Sources/AmbulandoCore" \
         "$D/repo/AmbulandoLocalAgent/Sources/AmbulandoLocalAgent" \
         "$D/repo/AmbulandoLocalAgent/Sources/FxProtocol" \
         "$D/repo/AmbulandoLocalAgent/Sources/AmbulandoAgentHost" \
         "$D/repo/AmbulandoLocalAgent/Sources/AmbulandoRoutineService" \
         "$D/repo/AmbulandoLocalAgent/Sources/AmbulandoFxHelper" \
         "$D/repo/AmbulandoMac" "$D/repo/Ambulando.xcodeproj"
print 'v1' > "$D/repo/AmbulandoCore/Sources/AmbulandoSyncCrypto/SyncCipher.swift"
print 'v1' > "$D/repo/AmbulandoCore/Sources/AmbulandoCore/App.swift"
print 'v1' > "$D/repo/AmbulandoLocalAgent/Sources/AmbulandoLocalAgent/Host.swift"
print 'v1' > "$D/repo/AmbulandoMac/App.swift"
print 'pkg' > "$D/repo/AmbulandoCore/Package.swift"
print 'pkg' > "$D/repo/AmbulandoLocalAgent/Package.swift"
print 'pbx' > "$D/repo/Ambulando.xcodeproj/project.pbxproj"

cat > "$D/swift-warm-plugin.log" <<'LOG'
[0/1] Planning build
[1/1] Compiling plugin SharedSourcesPlugin
Building for production...
[1/5] Write swift-version--58304C5D6DBC2206.txt
[3/5] Compiling P256K Placeholder.swift
Build complete! (5.81s)
LOG
cat > "$D/swift-cold-c.log" <<'LOG'
[1/1] Compiling plugin SharedSourcesPlugin
Building for production...
[17/29] Compiling precomputed_ecmult_gen.c
[18/29] Compiling Utility.c
[19/29] Compiling precomputed_ecmult.c
[23/30] Compiling secp256k1.c
[26/31] Compiling P256K Placeholder.swift
[27/31] Compiling AmbulandoSyncCrypto SyncCipher.swift
[28/31] Compiling AmbulandoLocalAgent Host.swift
[30/31] Linking AmbulandoAgentHost
Build complete! (25.00s)
LOG
cat > "$D/swift-shared-edit.log" <<'LOG'
[1/1] Compiling plugin SharedSourcesPlugin
Building for production...
[1/6] Compiling AmbulandoSyncCrypto SyncCipher.swift
[2/6] Compiling AmbulandoLocalAgent Host.swift
[3/6] Linking AmbulandoRoutineService
[4/6] Linking AmbulandoAgentHost
Build complete! (4.20s)
LOG
cat > "$D/xcode-edit.log" <<'LOG'
SwiftDriver AmbulandoCore normal arm64 com.apple.xcode.tools.swift.compiler (in target 'AmbulandoCore' from project 'AmbulandoCore')
    /Applications/Xcode.app/Contents/Developer/Toolchains/XcodeDefault.xctoolchain/usr/bin/swiftc -incremental -O -module-name AmbulandoCore
SwiftCompile normal arm64 Compiling\ App.swift (in target 'AmbulandoCore' from project 'AmbulandoCore')
SwiftEmitModule normal arm64 Emitting\ module\ for\ AmbulandoCore (in target 'AmbulandoCore' from project 'AmbulandoCore')
Build Timing Summary
SwiftEmitModule (1 task) | 6.100 seconds
SwiftCompile (1 task) | 1.200 seconds
** BUILD SUCCEEDED **
LOG

OUT=$(zsh -c '
    source "$1"
    diag_write_companion_stamps "$2" "$3/prev.tsv"
    print 'v1' > "$2/AmbulandoCore/Sources/AmbulandoSyncCrypto/SyncCipher.swift"
    diag_write_companion_stamps "$2" "$3/curr.tsv"
    diag_summarize_swiftpm "$3/swift-warm-plugin.log" arm64 6.100 0 "$3/prev.tsv" "$3/curr.tsv"
' _ "$REPO/scripts/build-diagnostics.sh" "$D/repo" "$D" 2>&1); RC=$?
check "warm plugin/wrapper summary succeeds" [ $RC -eq 0 ]
check "labels plugin separately from C" has "plugin: SharedSourcesPlugin (SwiftPM build-tool plugin, not C)"
check "proves C was reused" has "C (libsecp256k1): reused (0 .c files compiled)"
check "labels P256K wrapper without guessing" has "wrapper (P256K): compiled (1 Swift step: Placeholder.swift; reason: not evidenced in tracked inputs)"
check "confirms Core and CryptoSwift excluded" has "excluded from companion: AmbulandoCore=not built, CryptoSwift=not built"

OUT=$(zsh -c '
    source "$1"
    diag_write_companion_stamps "$2" "$3/cold.tsv"
    diag_summarize_swiftpm "$3/swift-cold-c.log" arm64 25.400 1 "$3/missing.tsv" "$3/cold.tsv"
' _ "$REPO/scripts/build-diagnostics.sh" "$D/repo" "$D" 2>&1); RC=$?
check "cold C summary succeeds" [ $RC -eq 0 ]
check "reports 4 libsecp256k1 C files on cold build" has "C (libsecp256k1): compiled (4 .c files: precomputed_ecmult_gen.c,Utility.c,precomputed_ecmult.c,secp256k1.c; reason: cold cache)"

OUT=$(zsh -c '
    source "$1"
    diag_write_companion_stamps "$2" "$3/p2.tsv"
    print 'v2' > "$2/AmbulandoCore/Sources/AmbulandoSyncCrypto/SyncCipher.swift"
    diag_write_companion_stamps "$2" "$3/c2.tsv"
    diag_summarize_swiftpm "$3/swift-shared-edit.log" arm64 4.300 0 "$3/p2.tsv" "$3/c2.tsv"
' _ "$REPO/scripts/build-diagnostics.sh" "$D/repo" "$D" 2>&1); RC=$?
check "shared edit summary succeeds" [ $RC -eq 0 ]
check "evidences shared crypto input change" has "AmbulandoSyncCrypto=compiled (1 step: SyncCipher.swift; reason: inputs changed)"
check "evidences upstream propagation to LocalAgent" has "AmbulandoLocalAgent=compiled (1 step: Host.swift; reason: upstream AmbulandoSyncCrypto changed)"
check "reports linked companion binaries" has "linked: AmbulandoRoutineService,AmbulandoAgentHost"

OUT=$(zsh -c '
    source "$1"
    diag_write_xcode_stamps "$2" "$3/xp.tsv"
    print 'v2' > "$2/AmbulandoCore/Sources/AmbulandoCore/App.swift"
    diag_write_xcode_stamps "$2" "$3/xc.tsv"
    diag_summarize_xcode "$3/xcode-edit.log" arm64 8.500 0 "$3/xp.tsv" "$3/xc.tsv"
' _ "$REPO/scripts/build-diagnostics.sh" "$D/repo" "$D" 2>&1); RC=$?
check "xcode summary succeeds" [ $RC -eq 0 ]
check "xcode reports C reused" has "C (CompileC / libsecp256k1): reused (0 CompileC tasks)"
check "xcode reports Core compiled with mode and reason" has "AmbulandoCore=compiled (1 SwiftCompile, 1 EmitModule; mode: singlefile -O; reason: inputs changed)"
check "xcode reports LocalAgent reused on Core edit" has "AmbulandoLocalAgent=reused"
check "xcode includes timing summary" has "timing summary: SwiftEmitModule (1 task)=6.100 seconds; SwiftCompile (1 task)=1.200 seconds"

print "\n$passed passed, $failed failed"
(( failed == 0 ))
