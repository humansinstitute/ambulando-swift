#!/bin/zsh
# Builds the native Mac app (Release, Apple Silicon + Intel), signs it, installs it and optionally packages a ZIP.
#
#   scripts/mac-install.sh                     build, sign, verify, install to /Applications (or ~/Applications), open it
#   scripts/mac-install.sh --package           also write dist/Ambulando-mac-<version>-<build>.zip and its SHA-256
#   scripts/mac-install.sh --no-install        development-only build without installing (unusable for real credentials if unsigned/unprofiled)
#   scripts/mac-install.sh --no-open           install without opening the app
#   scripts/mac-install.sh --require-dp-keychain enforce Data Protection Keychain prerequisites even with --no-install
#
# Needs Xcode (selected with xcode-select) and bun (https://bun.sh) for the embedded board editor; see docs/mac.md.
# Every step says what it is doing; if one fails the script prints why, the relevant log lines and whether anything
# in Applications changed, and exits non-zero. After installing it reads the version and build back from the
# installed app, lists other Ambulando copies on this Mac (which would open an older version) and, when it opens the
# app, reports which copy is actually running.
#
# Signing and Data Protection Keychain (ENFORCED by default for install and --package):
#   AMBULANDO_SIGN_IDENTITY if set (display name or 40-char SHA-1), otherwise the first "Developer ID Application",
#   then "Apple Development" identity in your keychain. Only the identity's public certificate metadata (name, SHA-1,
#   and Subject OU Team ID) is read; no private keys are exported.
#   Installing or packaging (--package) REQUIRES BOTH a stable signing identity (not ad-hoc) AND valid, unexpired,
#   certificate-matching macOS provisioning profiles for BOTH Ambulando.app (studio.otherstuff.ambulando.mac) and
#   AmbulandoAgentHost.app (studio.otherstuff.ambulando.mac.agent-host), passed via
#   AMBULANDO_MAC_PROVISIONING_PROFILE / AMBULANDO_AGENT_HOST_PROVISIONING_PROFILE or installed in Xcode's
#   Provisioning Profiles directory. This prevents replacing a working app with a locked-out build.
#   Only --no-install (without --package) permits ad-hoc or unprofiled builds for local development; those builds
#   fail closed on Data Protection Keychain access and are unusable for real credentials.
#   The app is not notarized by this script.
#
# AMBULANDO_INSTALL_DIR installs into that folder instead of /Applications.
#
# Your data is kept across reinstalls: it lives in the app's sandbox container
# (~/Library/Containers/studio.otherstuff.ambulando.mac), not inside Ambulando.app.
set -euo pipefail
autoload -Uz is-at-least

ROOT=${0:A:h:h}
cd "$ROOT"

package=0 install=1 open_app=1 require_dp_keychain=${AMBULANDO_REQUIRE_DP_KEYCHAIN:-0}
for arg in "$@"; do
    case $arg in
        --package) package=1 ;;
        --no-install) install=0 ;;
        --no-open) open_app=0 ;;
        --require-dp-keychain) require_dp_keychain=1 ;;
        -h|--help) sed -n '2,31p' "$0"; exit 0 ;;
        *) print -u2 "Unknown option: $arg"; exit 2 ;;
    esac
done

# Never replace a working installed app or emit a distribution package without verified Data Protection Keychain signing.
if (( install || package )); then
    require_dp_keychain=1
fi

DERIVED=$ROOT/build/mac-release
APP=$DERIVED/Build/Products/Release/Ambulando.app
LOG=$ROOT/build/mac-release.log
EDITOR_LOG=$ROOT/build/board-editor.log
EXPECTED_APP_BUNDLE_ID="studio.otherstuff.ambulando.mac"
EXPECTED_HELPER_BUNDLE_ID="studio.otherstuff.ambulando.mac.agent-host"

# What the script is doing, for the message printed if it stops. installed is the app's path once it has been replaced.
stage="checking prerequisites" installed=""
report_exit() {
    local rc=$?
    (( rc == 0 )) && return
    print -u2 ""
    if [[ -n $installed ]]; then
        print -u2 "==> FAILED (exit $rc) while $stage. $installed was installed before this step."
    else
        print -u2 "==> FAILED (exit $rc) while $stage. Ambulando was NOT installed or updated;"
        print -u2 "    any Ambulando already in Applications is unchanged, and your data and identity are untouched."
    fi
    print -u2 "    To save everything this script printed: zsh scripts/mac-install.sh 2>&1 | tee ~/Desktop/ambulando-install.txt"
}
trap report_exit EXIT

fail() { print -u2 "error: $*"; exit 1 }
show_tail() {  # file, line count
    print -u2 -r -- "---- last $2 lines of $1 ----"
    tail -n "$2" "$1" >&2 || true
    print -u2 -r -- "---- end of $1 ----"
}
plist_value() { /usr/libexec/PlistBuddy -c "Print :$2" "$1/Contents/Info.plist" 2>/dev/null }
describe_app() {  # "0.1.0 (build 5)" for an Ambulando.app, or "unknown version"
    local v b
    v=$(plist_value "$1" CFBundleShortVersionString) || v=""
    b=$(plist_value "$1" CFBundleVersion) || b=""
    if [[ -n $v ]]; then print -r -- "$v (build $b)"; else print -r -- "unknown version"; fi
}
print_dpk_setup_hint() {
    print -u2 "    To install or package Ambulando for real credentials, you need:"
    print -u2 "      1. A valid Developer ID Application or Apple Development signing certificate in your keychain"
    print -u2 "         (inspect with: security find-identity -v -p codesigning)."
    print -u2 "      2. Two unexpired macOS provisioning profiles that include that signing certificate:"
    print -u2 "         - $EXPECTED_APP_BUNDLE_ID (AMBULANDO_MAC_PROVISIONING_PROFILE)"
    print -u2 "         - $EXPECTED_HELPER_BUNDLE_ID (AMBULANDO_AGENT_HOST_PROVISIONING_PROFILE)"
    print -u2 "         or install both .provisionprofile files in ~/Library/Developer/Xcode/UserData/Provisioning Profiles."
    print -u2 "    See docs/mac.md for step-by-step profile setup and failure recovery."
    print -u2 "    For a development-only build without installing (UNUSABLE for real credentials): zsh scripts/mac-install.sh --no-install"
}

[[ $(uname -s) == Darwin ]] || fail "macOS is required."
mkdir -p "$ROOT/build"

xcode_out=$(xcodebuild -version 2>&1) || {
    print -u2 "$xcode_out"
    developer_dir=$(xcode-select -p 2>/dev/null) || developer_dir="(none)"
    if [[ $xcode_out == *[Ll]icense* ]]; then
        print -u2 "Xcode's license has not been accepted on this Mac. Open Xcode once and accept it (or run"
        print -u2 "sudo xcodebuild -license), then run this again."
    elif [[ $developer_dir == *CommandLineTools* || $xcode_out == *"requires Xcode"* ]]; then
        print -u2 "Only the Command Line Tools are selected ($developer_dir); the full Xcode app is needed."
        print -u2 "Install Xcode, open it once, then: sudo xcode-select --switch /Applications/Xcode.app/Contents/Developer"
    else
        print -u2 "Install Xcode, open it once, then select it: sudo xcode-select --switch /Applications/Xcode.app/Contents/Developer"
    fi
    fail "xcodebuild is not usable (selected developer directory: $developer_dir)."
}
xcode_line=${${(f)xcode_out}[1]}
print "==> Using $xcode_line ($(xcode-select -p 2>/dev/null || print unknown)) on macOS $(sw_vers -productVersion)"
xcode_major=${${xcode_line#Xcode }%%.*}
if [[ $xcode_major == <-> ]] && (( xcode_major < 26 )); then
    print -u2 "warning: this project is built and tested with Xcode 26; $xcode_line may fail to compile it."
fi

# The app targets also run this from an Xcode build phase, where a failure is easy to miss in the log; running it
# first shows its result directly. Xcode's run then finds it up to date.
stage="preparing the board editor (scripts/build-board-editor.sh, needs bun)"
print "==> Preparing the board editor; log: $EDITOR_LOG"
editor_rc=0
"$ROOT/scripts/build-board-editor.sh" >"$EDITOR_LOG" 2>&1 || editor_rc=$?
if (( editor_rc )); then
    show_tail "$EDITOR_LOG" 30
    if grep -q "bun is required" "$EDITOR_LOG"; then
        print -u2 "Install bun (https://bun.sh): curl -fsSL https://bun.sh/install | bash"
        print -u2 "then open a new Terminal window and run this again."
    elif grep -q "cannot read BoardEditor/bun.lock" "$EDITOR_LOG"; then
        print -u2 "Upgrade bun, then run this installer again: bun upgrade"
    fi
    fail "the board editor did not build (exit $editor_rc); the lines above say why."
fi
grep -E "^(Using bun|Board editor)" "$EDITOR_LOG" | sed 's/^/    /' || true

stage="checking signing identity and Data Protection Keychain prerequisites"
source "$ROOT/scripts/mac-dp-keychain-sign.sh"

identity=${AMBULANDO_SIGN_IDENTITY:-}
identity_name=""
identity_sha1=""
identity_team=""

if [[ -z $identity ]]; then
    identities=$(security find-identity -v -p codesigning 2>/dev/null) || identities=""
    for kind in "Developer ID Application" "Apple Development"; do
        for line in ${(f)identities}; do
            if [[ $line =~ "\"($kind:[^\"]*)\"" ]]; then identity=$match[1]; break; fi
        done
        [[ -n $identity ]] && break
    done
fi
if [[ $identity == - ]]; then
    print "==> Signing ad-hoc (AMBULANDO_SIGN_IDENTITY=-)."
elif [[ -z $identity ]]; then
    identity=-
    print "==> Signing ad-hoc: no Developer ID Application or Apple Development identity found in your keychain."
fi

if [[ $identity == - ]]; then
    if (( require_dp_keychain )); then
        print_dpk_setup_hint
        fail "Data Protection Keychain prerequisites require a stable signing identity (not ad-hoc); refusing to install or package a locked-out build."
    fi
    print "    warning: DEVELOPMENT-ONLY BUILD — ad-hoc signing cannot authorize macOS Data Protection Keychain wrapping keys."
    print "    This build is UNUSABLE for real credentials (both app and helper encrypted vaults fail closed)."
else
    resolved_id=""
    if ! resolved_id=$(dpk_resolve_identity "$identity" 2>&1); then
        if (( require_dp_keychain )) || [[ -n ${AMBULANDO_MAC_PROVISIONING_PROFILE:-} || -n ${AMBULANDO_AGENT_HOST_PROVISIONING_PROFILE:-} ]]; then
            print -u2 "$resolved_id"
            print_dpk_setup_hint
            fail "signing identity validation failed."
        fi
        print "    warning: could not validate signing identity in keychain: $resolved_id"
        identity_name=$identity
    else
        identity_sha1=${resolved_id%%|*}
        resolved_rest=${resolved_id#*|}
        identity_name=${resolved_rest%%|*}
        identity_team=${resolved_rest#*|}
        print "==> Signing with: $identity_name (team $identity_team)"
    fi

    if (( require_dp_keychain )); then
        app_prof_out=""
        if ! app_prof_out=$(dpk_find_profile "$EXPECTED_APP_BUNDLE_ID" "$identity_team" "$identity_sha1" "${AMBULANDO_MAC_PROVISIONING_PROFILE:-}" 2>&1); then
            print -u2 "app provisioning profile check failed: $app_prof_out"
            print_dpk_setup_hint
            fail "Data Protection Keychain prerequisites failed for $EXPECTED_APP_BUNDLE_ID; refusing to install or package a locked-out build."
        fi
        helper_prof_out=""
        if ! helper_prof_out=$(dpk_find_profile "$EXPECTED_HELPER_BUNDLE_ID" "$identity_team" "$identity_sha1" "${AMBULANDO_AGENT_HOST_PROVISIONING_PROFILE:-}" 2>&1); then
            print -u2 "helper provisioning profile check failed: $helper_prof_out"
            print_dpk_setup_hint
            fail "Data Protection Keychain prerequisites failed for $EXPECTED_HELPER_BUNDLE_ID; refusing to install or package a locked-out build."
        fi
        print "==> Verified provisioning profiles for $EXPECTED_APP_BUNDLE_ID and $EXPECTED_HELPER_BUNDLE_ID"
    else
        # Even in --no-install development mode, reject explicitly supplied invalid/mismatched profiles right away.
        if [[ -n ${AMBULANDO_MAC_PROVISIONING_PROFILE:-} ]]; then
            if ! app_prof_out=$(dpk_validate_profile "$AMBULANDO_MAC_PROVISIONING_PROFILE" "$EXPECTED_APP_BUNDLE_ID" "$identity_team" "$identity_sha1" 2>&1); then
                fail "invalid provisioning profile for $EXPECTED_APP_BUNDLE_ID: $app_prof_out"
            fi
        fi
        if [[ -n ${AMBULANDO_AGENT_HOST_PROVISIONING_PROFILE:-} ]]; then
            if ! helper_prof_out=$(dpk_validate_profile "$AMBULANDO_AGENT_HOST_PROVISIONING_PROFILE" "$EXPECTED_HELPER_BUNDLE_ID" "$identity_team" "$identity_sha1" 2>&1); then
                fail "invalid provisioning profile for $EXPECTED_HELPER_BUNDLE_ID: $helper_prof_out"
            fi
        fi
    fi
fi

stage="building the app with xcodebuild"
print "==> Building Ambulando for Mac (Release, arm64 + x86_64); log: $LOG"
print "    This takes several minutes, longer the first time. To watch it: tail -f $LOG"
build_rc=0
xcodebuild -skipPackagePluginValidation -project Ambulando.xcodeproj -scheme AmbulandoMac -configuration Release \
    -destination 'generic/platform=macOS' -derivedDataPath "$DERIVED" ONLY_ACTIVE_ARCH=NO build >"$LOG" 2>&1 \
    || build_rc=$?
if (( build_rc )); then
    print -u2 "xcodebuild failed (exit $build_rc)."
    errors=$(grep -E "error:|failed with a nonzero exit code" "$LOG" | sort -u | head -20) || errors=""
    if [[ -n $errors ]]; then
        print -u2 "Errors in the log:"
        print -u2 -r -- "$errors"
    fi
    failed=$(sed -n '/The following build commands failed:/,$p' "$LOG" | head -12) || failed=""
    [[ -n $failed ]] && print -u2 -r -- "$failed"
    show_tail "$LOG" 40
    if grep -q "Could not resolve package dependencies" "$LOG"; then
        print -u2 "Swift packages could not be fetched: check the network connection to github.com and run this again."
    fi
    fail "the app did not build; see the lines above and $LOG."
fi
[[ -d $APP ]] || fail "xcodebuild reported success but $APP does not exist."

stage="staging and signing local Pi Durable agent host"
print "==> Staging companion AmbulandoAgentHost.app (arm64 + x86_64) and Pi Durable 1.5.0 runtime"
AMBULANDO_SIGN_IDENTITY_NAME="${identity_name:-$identity}" \
AMBULANDO_REQUIRE_DP_KEYCHAIN="$require_dp_keychain" \
"$ROOT/scripts/build-local-agent-runtime.sh" "$APP" "$identity" "arm64 x86_64"

stage="signing the app"
app_bundle_id=$(plist_value "$APP" CFBundleIdentifier) || app_bundle_id="$EXPECTED_APP_BUNDLE_ID"
dpk_prepare_bundle \
    "$APP" \
    "$app_bundle_id" \
    "$ROOT/Config/AmbulandoMac.entitlements" \
    "$identity" \
    "${identity_name:-$identity}" \
    "${AMBULANDO_MAC_PROVISIONING_PROFILE:-}" \
    "$require_dp_keychain" || fail "Data Protection Keychain signing prerequisites failed for $app_bundle_id."
if [[ $DPK_MODE == enabled ]]; then
    print "==> Data Protection Keychain enabled for app (isolated access group: $DPK_ACCESS_GROUP)"
else
    print "    warning: Data Protection Keychain unavailable for app: $DPK_REASON"
    print "    Development-only build: the app encrypted vault will fail closed (UNUSABLE for real credentials)."
fi
# Developer ID signatures carry Apple's secure timestamp (needed for notarization); others do not need one.
timestamp=--timestamp=none
if [[ $identity == "Developer ID Application"* || $identity_name == "Developer ID Application"* ]]; then
    timestamp=--timestamp
fi
sign_out=$(codesign --force --options runtime $timestamp --entitlements "$DPK_ENTITLEMENTS_FILE" \
    --sign "$identity" "$APP" 2>&1) || {
    if [[ -n $DPK_TEMP_ENTITLEMENTS ]]; then rm -f "$DPK_TEMP_ENTITLEMENTS"; fi
    print -u2 -r -- "$sign_out"
    if [[ $identity != - ]]; then
        print -u2 "codesign could not use \"$identity\". If the login keychain is locked or the certificate's private"
        print -u2 "key is missing, unlock it in Keychain Access, or choose another valid identity with AMBULANDO_SIGN_IDENTITY."
        print -u2 "For a development-only build without installing (unusable for real credentials):"
        print -u2 "  AMBULANDO_SIGN_IDENTITY=- zsh scripts/mac-install.sh --no-install"
        [[ $sign_out == *ambiguous* ]] && print -u2 "Several certificates share that name: set AMBULANDO_SIGN_IDENTITY to its SHA-1 hash (security find-identity -v -p codesigning)."
    fi
    fail "signing failed."
}
if [[ -n $DPK_TEMP_ENTITLEMENTS ]]; then rm -f "$DPK_TEMP_ENTITLEMENTS"; fi

stage="verifying app and helper readiness"
verify_out=$(codesign --verify --strict --deep "$APP" 2>&1) || { print -u2 -r -- "$verify_out"; fail "the signed app did not verify."; }
HELPER_APP="$APP/Contents/Helpers/AmbulandoAgentHost.app"
for required_exec in \
    "Contents/Helpers/AmbulandoAgentHost.app/Contents/MacOS/AmbulandoAgentHost" \
    "Contents/Resources/LocalAgentRuntime/node/bin/node"; do
    [[ -x "$APP/$required_exec" ]] || fail "the built app is missing executable local-agent piece: $required_exec"
done
for required_file in \
    "Contents/Helpers/AmbulandoAgentHost.app/Contents/Info.plist" \
    "Contents/Resources/LocalAgentRuntime/worker.mjs" \
    "Contents/Resources/LocalAgentRuntime/node_modules/@earendil-works/pi-durable/package.json"; do
    [[ -f "$APP/$required_file" ]] || fail "the built app is missing required local-agent piece: $required_file"
done
codesign --verify --strict "$HELPER_APP" >/dev/null 2>&1 || fail "the bundled AmbulandoAgentHost.app signature did not verify."
codesign --verify --strict "$APP/Contents/Resources/LocalAgentRuntime/node/bin/node" >/dev/null 2>&1 || fail "the bundled Node runtime signature did not verify."

helper_bundle_id=$(plist_value "$HELPER_APP" CFBundleIdentifier) || helper_bundle_id=""
if [[ $helper_bundle_id != $EXPECTED_HELPER_BUNDLE_ID ]]; then
    fail "the bundled AmbulandoAgentHost.app reports CFBundleIdentifier '$helper_bundle_id', expected '$EXPECTED_HELPER_BUNDLE_ID'."
fi
if [[ $app_bundle_id == $helper_bundle_id ]]; then
    fail "app and helper must use distinct bundle identifiers (both are '$app_bundle_id')."
fi

if (( require_dp_keychain )); then
    dpk_verify_signed_bundle "$APP" "$app_bundle_id" "$identity_team" "$identity_sha1" 1 \
        || fail "independent Data Protection Keychain verification failed for $APP; refusing to package or install."
    dpk_verify_signed_bundle "$HELPER_APP" "$helper_bundle_id" "$identity_team" "$identity_sha1" 0 \
        || fail "independent Data Protection Keychain verification failed for $HELPER_APP; refusing to package or install."
    print "==> Verified Data Protection Keychain readiness for app ($identity_team.$app_bundle_id) and helper ($identity_team.$helper_bundle_id)"
fi

stage="reading the built app's version"
version=$(plist_value "$APP" CFBundleShortVersionString) || fail "cannot read the version from $APP."
build=$(plist_value "$APP" CFBundleVersion) || fail "cannot read the build number from $APP."
bundle_id=$(plist_value "$APP" CFBundleIdentifier) || fail "cannot read the bundle identifier from $APP."
min_os=$(plist_value "$APP" LSMinimumSystemVersion) || min_os=""
archs=$(lipo -archs "$APP/Contents/MacOS/Ambulando" 2>/dev/null) || archs="unknown"
print "==> Built Ambulando $version (build $build), architectures: $archs"

if (( package )); then
    stage="packaging the ZIP"
    mkdir -p dist
    zip=dist/Ambulando-mac-$version-$build.zip
    rm -f "$zip"
    ditto -c -k --keepParent "$APP" "$zip"
    shasum -a 256 "$zip" | tee "$zip.sha256"
fi

if (( ! install )); then
    if [[ $DPK_MODE != enabled || ! -f "$HELPER_APP/Contents/embedded.provisionprofile" ]]; then
        print "==> Development-only build (NOT installed, UNUSABLE for real credentials: Data Protection Keychain prerequisites missing)."
    fi
    exit 0
fi

stage="checking this Mac can run the app"
os_version=$(sw_vers -productVersion)
if [[ -n $min_os ]] && ! is-at-least "$min_os" "$os_version"; then
    fail "this build needs macOS $min_os or later; this Mac runs $os_version."
fi

# Running copies of this app (any location): "pid path-to-Ambulando.app" per line.
running_copies() {
    local pid exe app id
    ps -axo pid=,comm= 2>/dev/null | while read -r pid exe; do
        [[ $exe == */Ambulando.app/Contents/MacOS/Ambulando ]] || continue
        app=${exe%/Contents/MacOS/Ambulando}
        id=$(plist_value "$app" CFBundleIdentifier) || id=""
        if [[ $id == $bundle_id ]]; then print -r -- "$pid $app"; fi
    done
    return 0
}

if [[ -n ${AMBULANDO_INSTALL_DIR:-} ]]; then
    target=$AMBULANDO_INSTALL_DIR
    mkdir -p "$target"
elif [[ -w /Applications ]]; then
    target=/Applications
else
    target=$HOME/Applications
    mkdir -p "$target"
    print "==> /Applications is not writable for this account; installing to $target instead."
fi
dest=$target/Ambulando.app

stage="quitting the running Ambulando"
if [[ -n $(running_copies) ]]; then
    print "==> Quitting the running Ambulando (unsent messages and changes stay queued and are sent next launch)"
    osascript -e "tell application id \"$bundle_id\" to quit" >/dev/null 2>&1 || true
    for _ in {1..40}; do [[ -z $(running_copies) ]] && break; sleep 0.25; done
    if [[ -n $(running_copies) ]]; then
        running_copies | sed 's/^/    still running: pid /' >&2
        fail "Ambulando is still running; quit it (Ambulando > Quit) and run this again."
    fi
fi

stage="installing to $target"
# Copy first, then swap: the installed app is replaced only once a complete, verified copy exists, and it is put
# back if the swap fails.
staged=$target/.Ambulando.app.installing previous=$target/.Ambulando.app.previous
if [[ ! -e $dest && -d $previous ]]; then
    print "==> Restoring $dest left aside by an interrupted earlier install"
    mv "$previous" "$dest"
fi
rm -rf "$staged" "$previous"
copy_out=$( { ditto "$APP" "$staged" && codesign --verify --strict --deep "$staged"; } 2>&1) || {
    print -u2 -r -- "$copy_out"
    rm -rf "$staged"
    fail "could not copy the app to $target."
}
if [[ -d $dest ]]; then
    print "    replacing $dest, currently $(describe_app "$dest")"
    mv "$dest" "$previous"
fi
if ! mv "$staged" "$dest"; then
    [[ -d $previous ]] && mv "$previous" "$dest"
    rm -rf "$staged"
    fail "could not move the new app into $dest; the previous app was put back."
fi
rm -rf "$previous"
installed=$dest

stage="verifying the installed app"
installed_version=$(plist_value "$dest" CFBundleShortVersionString) || installed_version=""
installed_build=$(plist_value "$dest" CFBundleVersion) || installed_build=""
installed_id=$(plist_value "$dest" CFBundleIdentifier) || installed_id=""
if [[ $installed_version != $version || $installed_build != $build || $installed_id != $bundle_id ]]; then
    fail "$dest reports $installed_id $installed_version (build $installed_build), expected $bundle_id $version (build $build)."
fi
verify_out=$(codesign --verify --strict --deep "$dest" 2>&1) || { print -u2 -r -- "$verify_out"; fail "$dest did not verify."; }
print "==> Installed $dest: Ambulando $installed_version (build $installed_build)"

# Other copies open the version they contain (from the Dock, Spotlight or Finder). Left in place; only reported.
others=() seen=()
for candidate in /Applications/Ambulando.app $HOME/Applications/Ambulando.app \
        ${(f)"$(mdfind "kMDItemCFBundleIdentifier == '$bundle_id'" 2>/dev/null || true)"}; do
    [[ -d $candidate && ${candidate:A} != ${dest:A} && ${candidate:A} != ${ROOT:A}/build/* ]] || continue
    (( ${seen[(Ie)${candidate:A}]} )) && continue
    seen+=(${candidate:A}) others+=($candidate)
done
if (( ${#others} )); then
    print "==> Other Ambulando copies on this Mac (opening one of these starts that version, not this one):"
    for other in $others; do print "    $other: $(describe_app "$other")"; done
    print "    Open $dest, and remove or replace the old copies (and their Dock icons) once you have checked it."
fi

if (( open_app )); then
    stage="opening $dest"
    open "$dest" || fail "macOS could not open $dest."
    launched=""
    for _ in {1..40}; do launched=$(running_copies); [[ -n $launched ]] && break; sleep 0.25; done
    if [[ -z $launched ]]; then
        print -u2 "warning: opened $dest, but no running Ambulando was seen within 10 seconds."
    else
        stage="checking which copy is running"
        for line in ${(f)launched}; do
            running_app=${line#* }
            if [[ ${running_app:A} == ${dest:A} ]]; then
                print "==> Running: $running_app, Ambulando $(describe_app "$running_app")"
            else
                fail "a different copy is running: $running_app, $(describe_app "$running_app"). Quit it and open $dest."
            fi
        done
    fi
fi
print "    In Ambulando, Settings > About should show Version $version and Build $build."
exit 0
