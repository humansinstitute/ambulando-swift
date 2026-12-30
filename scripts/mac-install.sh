#!/bin/zsh
# Builds the native Mac app (Release, native by default), signs it, installs it and optionally packages a ZIP.
#
#   scripts/mac-install.sh                     build, sign, verify, install to /Applications (or ~/Applications), open it
#   scripts/mac-install.sh --local             alias for native default (cannot be packaged)
#   scripts/mac-install.sh --package           build universal with whole-module compilation and write dist/Ambulando-mac-<version>-<build>.zip and its SHA-256
#   scripts/mac-install.sh --no-install        build and sign without installing (may be unprovisioned)
#   scripts/mac-install.sh --isolated       require AMBULANDO_INSTALL_DIR, never quit or open an app
#   scripts/mac-install.sh --no-open           install without opening the app
#   scripts/mac-install.sh --require-dp-keychain require stable signing + all three provisioning profiles (Data Protection Keychain)
#
# Needs Xcode (selected with xcode-select) and bun (https://bun.sh) for the embedded board editor; see docs/mac.md.
# Every step says what it is doing; if one fails the script prints why, the relevant log lines and whether anything
# in Applications changed, and exits non-zero. After installing it reads the version and build back from the
# installed app, lists other Ambulando copies on this Mac (which would open an older version) and, when it opens the
# app, reports which copy is actually running.
#
# Signing and encrypted local vaults:
#   --check-signing tests the selected certificate without building or requiring profiles.
#   --preflight checks signing for the desktop, agent host and Routine XPC without building.
#   --allow-unprovisioned is optional. Local installs use the Agent vault. Explicit
#   AMBULANDO_SIGN_IDENTITY=- also selects ad hoc development. Strict mode always wins.
#   AMBULANDO_SIGN_IDENTITY pins a certificate name or SHA-1. Otherwise search
#   Developer ID Application and Apple Development identities for all three profiles.
#   The app is not notarized by this script.
#
# AMBULANDO_INSTALL_DIR installs into that folder instead of /Applications.
# AMBULANDO_DIST_DIR writes --package archives into that folder instead of dist/.
#
# Your data is kept across reinstalls: it lives in the app's sandbox container
# (~/Library/Containers/studio.otherstuff.ambulando.mac), not inside Ambulando.app.
set -euo pipefail
autoload -Uz is-at-least

ROOT=${0:A:h:h}
cd "$ROOT"

isolated=0 check_signing=0 preflight=0 local_only=0 package=0 install=1 open_app=1 require_dp_keychain=${AMBULANDO_REQUIRE_DP_KEYCHAIN:-0}
for arg in "$@"; do
    case $arg in
        --check-signing) check_signing=1 ;;
        --preflight) preflight=1 ;;
        --allow-unprovisioned) : ;; # compatibility with 310–312
        --local) local_only=1 ;;
        --package) package=1 ;;
        --no-install) install=0 ;;
        --isolated) isolated=1; open_app=0 ;;
        --no-open) open_app=0 ;;
        --require-dp-keychain) require_dp_keychain=1 ;;
        -h|--help) sed -n '2,35p' "$0"; exit 0 ;;
        *) print -u2 "Unknown option: $arg"; exit 2 ;;
    esac
done

archs_requested="arm64 x86_64"
build_name=mac-release
if (( package )); then
    if (( local_only )); then
        print -u2 -- "--local cannot be combined with --package. Omit --local for universal distribution."
        exit 2
    fi
else
    local_only=1
    archs_requested=$(uname -m)
    # A shell running under Rosetta reports x86_64 even on Apple Silicon.
    if [[ $(sysctl -n hw.optional.arm64 2>/dev/null || true) == 1 ]]; then
        archs_requested=arm64
    fi
    build_name=mac-release-$archs_requested
fi
DERIVED=$ROOT/build/$build_name
APP=$DERIVED/Build/Products/Release/Ambulando.app
LOG=$ROOT/build/$build_name.log
EDITOR_LOG=$ROOT/build/board-editor.log
EXPECTED_ROUTINE_BUNDLE_ID="studio.otherstuff.ambulando.mac.routines"
EXPECTED_APP_BUNDLE_ID="studio.otherstuff.ambulando.mac"
EXPECTED_HELPER_BUNDLE_ID="studio.otherstuff.ambulando.mac.agent-host"

# What the script is doing, for the message printed if it stops. installed is the app's path once it has been replaced.
stage="checking prerequisites" installed=""
typeset -F 3 SECONDS=0 phase_start=0
phase=setup
timings=""
begin_phase() {
    local -F 3 now=$SECONDS
    local -F 3 elapsed=$(( now - phase_start ))
    timings+=" $phase=${elapsed}s"
    phase=$1
    phase_start=$now
}
report_exit() {
    local rc=$?
    begin_phase done
    local summary="arch=${archs_requested// /+} package=$package install=$install exit=$rc$timings total=${SECONDS}s"
    print -r -- "==> Timing $summary"
    if [[ -d $ROOT/build ]]; then
        print -r -- "$(date -u +%FT%TZ) $summary" >> "$ROOT/build/mac-install-timings.log" ||
            print -u2 "warning: cannot append installer timings"
    fi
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
    print -u2 "    To enable provisioned Data Protection Keychain signing (0 prompts across rebuilds), you need:"
    print -u2 "      1. A valid Developer ID Application or Apple Development signing certificate in your keychain"
    print -u2 "         (inspect with: security find-identity -v -p codesigning)."
    print -u2 "      2. Three unexpired macOS provisioning profiles that include that signing certificate:"
    print -u2 "         - $EXPECTED_APP_BUNDLE_ID (AMBULANDO_MAC_PROVISIONING_PROFILE)"
    print -u2 "         - $EXPECTED_HELPER_BUNDLE_ID (AMBULANDO_AGENT_HOST_PROVISIONING_PROFILE)"
    print -u2 "         - $EXPECTED_ROUTINE_BUNDLE_ID (AMBULANDO_ROUTINE_PROVISIONING_PROFILE)"
    print -u2 "         or install all three .provisionprofile files in ~/Library/Developer/Xcode/UserData/Provisioning Profiles."
    print -u2 "    See docs/mac.md for step-by-step profile setup and failure recovery."
}

[[ $(uname -s) == Darwin ]] || fail "macOS is required."
# Resolve target install path early so we can refuse downgrading an existing Data Protection Keychain install before building.
target="" dest=""
if (( install )); then
    if [[ -n ${AMBULANDO_INSTALL_DIR:-} ]]; then
        target=$AMBULANDO_INSTALL_DIR
    elif [[ -w /Applications ]]; then
        target=/Applications
    else
        target=$HOME/Applications
    fi
    if (( isolated )) && [[ -z ${AMBULANDO_INSTALL_DIR:-} || ${target:A} == /Applications || ${target:A} == ${HOME:A}/Applications ]]; then
        fail "--isolated needs a disposable AMBULANDO_INSTALL_DIR outside Applications."
    fi
    dest=$target/Ambulando.app
fi

# Only installation follows main. Release jobs package a specific checkout.
check_checkout() {
    local changes
    [[ $(git rev-parse --show-toplevel) == "$ROOT" && $(git symbolic-ref -q HEAD) == refs/heads/main ]] ||
        fail "Install from a main checkout. Use --no-install for pinned builds."
    changes=$(git status --porcelain --untracked-files=all --ignore-submodules=none) || fail "Cannot inspect checkout."
    [[ -z $changes ]] || fail "Dirty checkout. Preserve your edits and review git status before installing."
}

fetch_main() {
    git fetch --no-tags origin refs/heads/main:refs/remotes/origin/main ||
        fail "Cannot refresh origin/main. Refusing a potentially stale install."
    latest=$(git rev-parse --verify refs/remotes/origin/main) || fail "Cannot identify origin/main."
}

if (( install && ! preflight && ! check_signing )); then
    current_build="not installed"
    if [[ -d $dest ]]; then
        current_build=$(plist_value "$dest" CFBundleVersion) || current_build=unknown
        [[ $current_build == <-> ]] || current_build=unknown
    fi
    print -r -- "==> Installed build: $current_build ($dest)"
    print "==> Checking main for the target build..."
    stage="updating main"
    check_checkout
    fetch_main
    check_checkout
    source_commit=$(git rev-parse HEAD)
    if [[ $source_commit != "$latest" ]]; then
        git merge-base --is-ancestor "$source_commit" "$latest" ||
            fail "Local main is ahead or divergent. Review git log origin/main...HEAD."
        git merge --ff-only --no-autostash --no-overwrite-ignore "$latest" ||
            fail "Cannot safely fast-forward main."
        # Reload the updated script and its options.
        exec /bin/zsh "$ROOT/scripts/mac-install.sh" "$@"
    fi
    # Read the refreshed Mac Release configuration without starting Xcode.
    target_build=$(awk -v id="$EXPECTED_APP_BUNDLE_ID" '
        $1 == "isa" && $3 == "XCBuildConfiguration;" { build = bundle = "" }
        $1 == "CURRENT_PROJECT_VERSION" { build = $3; sub(/;$/, "", build) }
        $1 == "PRODUCT_BUNDLE_IDENTIFIER" { bundle = $3 }
        $1 == "name" && $3 == "Release;" && bundle == id ";" { print build; exit }
    ' Ambulando.xcodeproj/project.pbxproj 2>/dev/null) || target_build=unknown
    [[ $target_build == <-> ]] || target_build=unknown
    print "==> Target build: $target_build"
    if [[ -t 0 ]]; then
        print "==> Starting in 5 seconds. Press Ctrl+C to cancel."
        sleep 5
    fi
    print "==> Building main at $source_commit"
fi

mkdir -p "$ROOT/build"
# Local and universal installs share staging paths and the board editor.
zmodload zsh/system
touch "$ROOT/build/.mac-install.lock"
zsystem flock -t 0 -f installer_fd "$ROOT/build/.mac-install.lock" \
    || fail "Another Mac installer is running in this checkout."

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

begin_phase identity
stage="checking signing identity and vault signing mode"
source "$ROOT/scripts/mac-dp-keychain-sign.sh"
[[ -f "$ROOT/scripts/build-diagnostics.sh" ]] && source "$ROOT/scripts/build-diagnostics.sh"

explicit_identity_set=0
[[ -n ${AMBULANDO_SIGN_IDENTITY:-} ]] && explicit_identity_set=1
explicit_profiles_set=0
[[ -n ${AMBULANDO_ROUTINE_PROVISIONING_PROFILE:-} || -n ${AMBULANDO_MAC_PROVISIONING_PROFILE:-} || -n ${AMBULANDO_AGENT_HOST_PROVISIONING_PROFILE:-} ]] && explicit_profiles_set=1

identity=${AMBULANDO_SIGN_IDENTITY:-}
identity_name=""
identity_sha1=""
identity_team=""
dpk_enabled=0
routine_prof_ok=0

if (( preflight )) || [[ -n ${AMBULANDO_ROUTINE_PROVISIONING_PROFILE:-} ]]; then
    require_dp_keychain=1
fi

# Select by hash even when display names collide. Remember a fallback for
# explicit development builds and for per-bundle failure diagnostics.
if [[ -z $identity ]]; then
    vault_identity=""
    identities=$(security find-identity -v -p codesigning 2>/dev/null) || fail "Cannot list signing identities in this session. Refusing to assume ad-hoc signing."
    for kind in "Developer ID Application" "Apple Development"; do
        for line in ${(f)identities}; do
            [[ $line == *"${kind}:"* && $line =~ '([0-9a-fA-F]{40})' ]] || continue
            candidate=$match[1]
            [[ -n $identity ]] || identity=$candidate
            resolved=$(dpk_resolve_identity "$candidate" 2>/dev/null) || continue
            team=${resolved##*|}
            dpk_find_profile "$EXPECTED_APP_BUNDLE_ID" "$team" "$candidate" "${AMBULANDO_MAC_PROVISIONING_PROFILE:-}" >/dev/null 2>&1 || continue
            dpk_find_profile "$EXPECTED_HELPER_BUNDLE_ID" "$team" "$candidate" "${AMBULANDO_AGENT_HOST_PROVISIONING_PROFILE:-}" >/dev/null 2>&1 || continue
            [[ -n $vault_identity ]] || vault_identity=$candidate
            dpk_find_profile "$EXPECTED_ROUTINE_BUNDLE_ID" "$team" "$candidate" "${AMBULANDO_ROUTINE_PROVISIONING_PROFILE:-}" >/dev/null 2>&1 || continue
            vault_identity=$candidate
            break 2
        done
    done
    identity=${vault_identity:-$identity}
fi
if [[ $identity == - ]]; then
    print "==> Signing ad-hoc (AMBULANDO_SIGN_IDENTITY=-)."
elif [[ -z $identity ]]; then
    if [[ -d $dest ]]; then
        dest_sig=$(codesign -dvv "$dest" 2>&1 || true)
        if [[ $dest_sig == Authority=* || $dest_sig == *$'\n'Authority=* ]]; then
            fail "No valid signing identity visible. Refusing to replace a certificate-signed installation with automatic ad-hoc signing."
        fi
    fi
    identity=-
    print "==> Signing ad-hoc: no Developer ID Application or Apple Development identity found in your keychain."
fi

if [[ $identity == - ]]; then
    if (( require_dp_keychain )); then
        print_dpk_setup_hint
        fail "Data Protection Keychain prerequisites require a stable signing identity (not ad-hoc)."
    fi
    if (( explicit_profiles_set )); then
        print_dpk_setup_hint
        fail "provisioning profiles were specified, but signing is ad-hoc (AMBULANDO_SIGN_IDENTITY=-)."
    fi
    print "==> Signing mode: Ad-hoc local build (no Apple provisioning)."
    print "    Separate encrypted vaults. Personal unlock authorizes in-memory local agent access."
    print "    At most one automatic Keychain approval. Previous agent keys may require explicit import."
else
    resolved_id=""
    if ! resolved_id=$(dpk_resolve_identity "$identity" 2>&1); then
        if (( require_dp_keychain || explicit_identity_set || explicit_profiles_set )); then
            print -u2 "$resolved_id"
            print_dpk_setup_hint
            fail "signing identity validation failed."
        fi
        print "    warning: could not validate signing identity Team ID in keychain: $resolved_id"
        identity_name=$identity
        print "==> Signing with: $identity_name (unprovisioned login-Keychain vault mode)"
    else
        identity_sha1=${resolved_id%%|*}
        resolved_rest=${resolved_id#*|}
        identity_name=${resolved_rest%%|*}
        identity_team=${resolved_rest#*|}
        print "==> Signing with: $identity_name (team $identity_team)"

        app_prof_out="" helper_prof_out=""
        app_prof_ok=0 helper_prof_ok=0
        if app_prof_out=$(dpk_find_profile "$EXPECTED_APP_BUNDLE_ID" "$identity_team" "$identity_sha1" "${AMBULANDO_MAC_PROVISIONING_PROFILE:-}" 2>&1); then
            app_prof_ok=1
        fi
        if helper_prof_out=$(dpk_find_profile "$EXPECTED_HELPER_BUNDLE_ID" "$identity_team" "$identity_sha1" "${AMBULANDO_AGENT_HOST_PROVISIONING_PROFILE:-}" 2>&1); then
            helper_prof_ok=1
        fi

        if routine_prof_out=$(dpk_find_profile "$EXPECTED_ROUTINE_BUNDLE_ID" "$identity_team" "$identity_sha1" "${AMBULANDO_ROUTINE_PROVISIONING_PROFILE:-}" 2>&1); then
            routine_prof_ok=1
        fi
        if (( app_prof_ok && helper_prof_ok && (routine_prof_ok || ! require_dp_keychain) )); then
            identity=$identity_sha1
            export AMBULANDO_MAC_PROVISIONING_PROFILE=${app_prof_out%%|*}
            export AMBULANDO_AGENT_HOST_PROVISIONING_PROFILE=${helper_prof_out%%|*}
            if (( routine_prof_ok )); then
                export AMBULANDO_ROUTINE_PROVISIONING_PROFILE=${routine_prof_out%%|*}
            fi
            dpk_enabled=1
            print "==> Signing mode: Provisioned Data Protection Keychain (verified profiles for $EXPECTED_APP_BUNDLE_ID, $EXPECTED_HELPER_BUNDLE_ID)"
        else
            if (( require_dp_keychain || explicit_profiles_set )); then
                (( ! routine_prof_ok )) && print -u2 "Routine service provisioning profile check failed: $routine_prof_out"
                (( ! app_prof_ok )) && print -u2 "app provisioning profile check failed: $app_prof_out"
                (( ! helper_prof_ok )) && print -u2 "helper provisioning profile check failed: $helper_prof_out"
                print_dpk_setup_hint
                fail "Data Protection Keychain prerequisites failed; refusing to continue."
            fi
            print "==> Signing mode: Local signed build without Data Protection Keychain profiles (personal unlock for separate vaults)."
        fi
    fi
fi

# Never overwrite an existing Data Protection Keychain installation with an ad-hoc/unprovisioned build
# because an unprovisioned build cannot open or downgrade an existing Data Protection Keychain vault.
if (( install && ! dpk_enabled )) && [[ -d $dest ]] && dpk_bundle_uses_dpk "$dest"; then
    print_dpk_setup_hint
    fail "existing installation at $dest uses macOS Data Protection Keychain signing/provisioning; refusing to downgrade it with an ad-hoc or unprovisioned build."
fi

routine_enabled=$(( dpk_enabled && routine_prof_ok ))
if (( ! routine_enabled )); then
    print "==> Routines: unlock Ambulando, turn on Agents and enrol this Mac in Routines."
fi
# Developer ID signatures carry Apple's secure timestamp (needed for notarization); others do not need one.
timestamp=--timestamp=none
if [[ $identity == "Developer ID Application"* || $identity_name == "Developer ID Application"* ]]; then
    timestamp=--timestamp
fi
if [[ $identity != - ]]; then
    identity=${identity_sha1:-$identity}
    print "==> Testing signing access with $identity"
    mac_probe_signing "$identity" "$timestamp" || fail "Signing probe failed before compilation."
fi
if (( check_signing )); then
    [[ $identity != - ]] || fail "No certificate selected for the signing check."
    print "Signing check passed for $identity."
    exit 0
fi
if (( preflight )); then
    print "Signing preflight passed. Final signatures are checked during installation."
    exit 0
fi

# The app targets also run this from an Xcode build phase, where a failure is easy to miss in the log; running it
# first shows its result directly. Xcode's run then finds it up to date.
begin_phase editor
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

begin_phase xcode
stage="building the app with xcodebuild"
print "==> Building Ambulando for Mac (Release, $archs_requested); log: $LOG"
print "    This takes several minutes, longer the first time. To watch it: tail -f $LOG"
# Keep Release optimisation. Let Swift track dependencies across
# local edits. Universal builds retain the project's whole-module settings.
typeset -a local_settings=()
if (( local_only )); then
    # SwiftPM's Xcode PIF sets SWIFT_OPTIMIZATION_LEVEL=-Owholemodule in Release,
    # which overrides SWIFT_COMPILATION_MODE=singlefile unless SWIFT_OPTIMIZATION_LEVEL=-O is set too.
    local_settings=(SWIFT_COMPILATION_MODE=singlefile SWIFT_OPTIMIZATION_LEVEL=-O COMPILER_INDEX_STORE_ENABLE=NO "ARCHS=$archs_requested")
fi
# Interrupted runtime staging can leave unsigned nested code that prevents
# Xcode from signing its intermediate product. Both are regenerated below.
for nested in "$APP/Contents/Helpers/AmbulandoAgentHost.app" "$APP/Contents/XPCServices/$EXPECTED_ROUTINE_BUNDLE_ID.xpc"; do
    # Staging creates missing bundles, so validate their parents first.
    [[ ! -L ${nested:h} && ${nested:h:A} == "${nested:h}" && ! -L $nested ]] ||
        fail "Refusing linked build output: $nested"
    [[ -d $nested ]] || continue
    [[ ${nested:A} == "$nested" ]] || fail "Refusing linked build output: $nested"
    if ! codesign --verify --strict "$nested" >/dev/null 2>&1; then
        print "==> Removing incomplete build product: $nested"
        rm -rf "$nested" || fail "Cannot clear $nested"
    fi
done

# Rescanning C inputs alone can leave Xcode treating absent PCMs as built.
# Accept only a diagnostic backed by a surviving scan in this exact tree.
repair_missing_pcm() {
    local intermediates=$DERIVED/Build/Intermediates.noindex
    local build_db=$intermediates/XCBuildData/build.db scan pcm saved_log
    [[ -f $LOG && -f $build_db && ${build_db:A} == "$build_db" ]] || return 1
    grep -qF "fatal error: module file '" "$LOG" || return 1
    for scan in "$intermediates"/ExplicitPrecompiledModules/*.scan(N.); do
        pcm=${scan:r}.pcm
        [[ ${scan:A} == "$scan" && ! -e $pcm && ! -L $pcm ]] || continue
        grep -qF "fatal error: module file '$pcm' not found" "$LOG" || continue
        if /usr/sbin/lsof -t "$build_db" >/dev/null 2>&1 ||
           [[ -e $build_db-wal || -e $build_db-journal || -e $build_db-shm ]]; then
            fail "Release build database may be in use. Wait for the other build to finish. See $LOG."
        fi
        saved_log=$(mktemp "$LOG.missing-pcm.XXXXXXXX") || fail "Cannot archive $LOG."
        cp "$LOG" "$saved_log" || fail "Cannot save $LOG to $saved_log."
        print "==> Rebuilding Xcode's dependency database for missing ${pcm:t}. Failure log: $saved_log"
        rm "$build_db" || fail "Cannot reset $build_db."
        return 0
    done
    return 1
}

build_release() {
    xcodebuild -skipPackagePluginValidation -project Ambulando.xcodeproj -scheme AmbulandoMac -configuration Release \
        -destination 'generic/platform=macOS' -derivedDataPath "$DERIVED" ONLY_ACTIVE_ARCH=NO \
        AMBULANDO_INSTALLER_STAGES_AGENT=YES "${local_settings[@]}" -showBuildTimingSummary build >"$LOG" 2>&1
}

# A repair from a previous run also consumes this invocation's one repair.
repaired=0
if repair_missing_pcm; then repaired=1; fi
xcode_cold=0
[[ ! -f "$DERIVED/Build/Intermediates.noindex/XCBuildData/build.db" ]] && xcode_cold=1
xcode_prev_stamps="$DERIVED/.ambulando-xcode-inputs.tsv"
xcode_curr_stamps="$DERIVED/.ambulando-xcode-inputs.current.tsv"
if (( $+functions[diag_write_xcode_stamps] )); then
    diag_write_xcode_stamps "$ROOT" "$xcode_curr_stamps"
fi
typeset -F 3 xcode_t0=$SECONDS
build_rc=0
build_release || build_rc=$?
if (( build_rc == 65 && ! repaired )) && repair_missing_pcm; then
    print "==> Retrying xcodebuild once. Log: $LOG"
    xcode_cold=1
    build_rc=0
    build_release || build_rc=$?
fi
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
typeset -F 3 xcode_elapsed=$(( SECONDS - xcode_t0 ))
if (( $+functions[diag_summarize_xcode] )); then
    diag_summarize_xcode "$LOG" "$archs_requested" "$xcode_elapsed" "$xcode_cold" "$xcode_prev_stamps" "$xcode_curr_stamps"
    [[ -f "$xcode_curr_stamps" ]] && /bin/mv -f "$xcode_curr_stamps" "$xcode_prev_stamps"
fi

begin_phase companion
stage="staging and signing local Pi Durable agent host"
print "==> Staging companion AmbulandoAgentHost.app ($archs_requested) and Pi Durable 1.5.0 runtime"
# Keep SwiftPM's dependency database separate from multi-architecture packaging.
if (( local_only )); then
    export AMBULANDO_AGENT_BUILD_SCRATCH=${AMBULANDO_AGENT_BUILD_SCRATCH:-$ROOT/build/local-agent-release-$archs_requested}
fi
AMBULANDO_SIGN_IDENTITY_NAME="${identity_name:-$identity}" \
AMBULANDO_REQUIRE_AGENT_HOST_DP_KEYCHAIN="$dpk_enabled" \
AMBULANDO_REQUIRE_DP_KEYCHAIN="$routine_enabled" \
AMBULANDO_DISABLE_DP_KEYCHAIN="$(( 1 - dpk_enabled ))" \
"$ROOT/scripts/build-local-agent-runtime.sh" "$APP" "$identity" "$archs_requested"

begin_phase sign
stage="signing the app"
app_bundle_id=$(plist_value "$APP" CFBundleIdentifier) || app_bundle_id="$EXPECTED_APP_BUNDLE_ID"
AMBULANDO_DISABLE_DP_KEYCHAIN="$(( 1 - dpk_enabled ))" \
dpk_prepare_bundle \
    "$APP" \
    "$app_bundle_id" \
    "$ROOT/Config/AmbulandoMac.entitlements" \
    "$identity" \
    "${identity_name:-$identity}" \
    "${AMBULANDO_MAC_PROVISIONING_PROFILE:-}" \
    "$dpk_enabled" || fail "Data Protection Keychain signing prerequisites failed for $app_bundle_id."
if [[ $DPK_MODE == enabled ]]; then
    print "==> Data Protection Keychain enabled for app (isolated access group: $DPK_ACCESS_GROUP)"
else
    print "==> App signed in ad-hoc/login-Keychain vault mode (no provisioning profile embedded)"
fi
mac_sign --force --options runtime $timestamp --entitlements "$DPK_ENTITLEMENTS_FILE" \
    --sign "$identity" "$APP" || {
    if [[ -n $DPK_TEMP_ENTITLEMENTS ]]; then rm -f "$DPK_TEMP_ENTITLEMENTS"; fi
    fail "signing failed."
}
if [[ -n $DPK_TEMP_ENTITLEMENTS ]]; then rm -f "$DPK_TEMP_ENTITLEMENTS"; fi

begin_phase verify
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

ROUTINE_XPC="$APP/Contents/XPCServices/$EXPECTED_ROUTINE_BUNDLE_ID.xpc"
[[ -x "$ROUTINE_XPC/Contents/MacOS/AmbulandoRoutineService" ]] || fail "Routine service executable missing."
[[ $app_bundle_id == $EXPECTED_APP_BUNDLE_ID ]] || fail "Unexpected desktop bundle identifier."
if (( routine_enabled )); then
    dpk_verify_signed_bundle "$ROUTINE_XPC" "$EXPECTED_ROUTINE_BUNDLE_ID" "$identity_team" "$identity_sha1" 0 \
        || fail "Routine service signing verification failed."
else
    dpk_verify_non_dpk_bundle "$ROUTINE_XPC" "$EXPECTED_ROUTINE_BUNDLE_ID" 0 || fail "Routine service verification failed."
fi
if (( dpk_enabled )); then
    dpk_verify_signed_bundle "$APP" "$app_bundle_id" "$identity_team" "$identity_sha1" 1 \
        || fail "independent Data Protection Keychain verification failed for $APP; refusing to package or install."
    dpk_verify_signed_bundle "$HELPER_APP" "$helper_bundle_id" "$identity_team" "$identity_sha1" 0 \
        || fail "independent Data Protection Keychain verification failed for $HELPER_APP; refusing to package or install."
    print "==> Verified Data Protection Keychain readiness for app ($identity_team.$app_bundle_id) and helper ($identity_team.$helper_bundle_id)"
else
    dpk_verify_non_dpk_bundle "$APP" "$app_bundle_id" 1 \
        || fail "independent non-provisioned bundle verification failed for $APP; refusing to package or install."
    dpk_verify_non_dpk_bundle "$HELPER_APP" "$helper_bundle_id" 0 \
        || fail "independent non-provisioned bundle verification failed for $HELPER_APP; refusing to package or install."
    print "==> Verified ad-hoc/unprovisioned app ($app_bundle_id) and helper ($helper_bundle_id) bundles (no provisioning profiles or unprovisioned DPK entitlements)"
fi

stage="reading the built app's version"
version=$(plist_value "$APP" CFBundleShortVersionString) || fail "cannot read the version from $APP."
build=$(plist_value "$APP" CFBundleVersion) || fail "cannot read the build number from $APP."
bundle_id=$(plist_value "$APP" CFBundleIdentifier) || fail "cannot read the bundle identifier from $APP."
min_os=$(plist_value "$APP" LSMinimumSystemVersion) || min_os=""
archs=$(lipo -archs "$APP/Contents/MacOS/Ambulando" 2>/dev/null) || archs="unknown"
print "==> Built Ambulando $version (build $build), architectures: $archs"

if (( package )); then
    begin_phase zip
    stage="packaging the ZIP"
    dist_dir=${AMBULANDO_DIST_DIR:-$ROOT/dist}
    mkdir -p "$dist_dir"
    zip=$dist_dir/Ambulando-mac-$version-$build.zip
    rm -f "$zip"
    ditto -c -k --keepParent "$APP" "$zip"
    shasum -a 256 "$zip" | tee "$zip.sha256"
fi

if (( ! install )); then
    exit 0
fi

begin_phase install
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
    mkdir -p "$target"
elif [[ ! -w /Applications ]]; then
    mkdir -p "$target"
    print "==> /Applications is not writable for this account; installing to $target instead."
fi

stage="checking source and installed build"
fetch_main
check_checkout
[[ $source_commit == "$latest" && $(git rev-parse HEAD) == "$source_commit" ]] ||
    fail "Main changed during the build. Run the installer again."

check_downgrade() {
    local existing
    [[ $build == <-> ]] || fail "Invalid candidate build number."
    [[ -d $1 ]] || return 0
    existing=$(plist_value "$1" CFBundleVersion) || fail "Cannot read installed build at $1."
    [[ $existing == <-> ]] || fail "Invalid installed build number at $1."
    is-at-least "$existing" "$build" || fail "Refusing downgrade from build $existing to $build."
}
check_downgrade "$dest"
if [[ ! -e $dest ]]; then
    check_downgrade "$target/.Ambulando.app.previous"
fi

stage="quitting the running Ambulando"
if (( isolated )); then
    while read -r pid running; do
        [[ -z $running || ${running:A} != ${dest:A} ]] || fail "Isolated destination is running."
    done < <(running_copies)
elif [[ -n $(running_copies) ]]; then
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
if (( ! dpk_enabled )) && [[ -d $dest ]] && dpk_bundle_uses_dpk "$dest"; then
    print_dpk_setup_hint
    fail "existing installation at $dest uses macOS Data Protection Keychain signing/provisioning; refusing to downgrade it with an ad-hoc or unprovisioned build."
fi
rm -rf "$staged" "$previous"
copy_out=$( { ditto "$APP" "$staged" && codesign --verify --strict --deep "$staged"; } 2>&1) || {
    print -u2 -r -- "$copy_out"
    rm -rf "$staged"
    fail "could not copy the app to $target."
}
if [[ -d $dest ]]; then
    check_downgrade "$dest"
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
    begin_phase launch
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
