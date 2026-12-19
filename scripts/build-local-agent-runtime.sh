#!/bin/zsh
# Builds and stages the companion helper app (Contents/Helpers/AmbulandoAgentHost.app) + bundled Pi Durable 1.5.0 runtime into an
# Ambulando.app bundle, signing every nested Mach-O leaf before the enclosing app is signed. The helper is a nested .app bundle,
# not a LaunchAgent: a sandboxed Ambulando.app cannot register an unsandboxed LaunchAgent, but it can launch a nested companion
# app via LaunchServices, and that helper registers itself as a login item (SMAppService.mainApp).
#
# Usage:
#   scripts/build-local-agent-runtime.sh <path-to-Ambulando.app> [sign-identity] [archs]
#
# Optional environment variables:
#   AMBULANDO_NODE_BIN                       explicit path to Node >= 22.19.0
#   AMBULANDO_SIGN_IDENTITY_NAME             signing certificate display name (used to enable --timestamp for Developer ID SHA-1 hashes)
#   AMBULANDO_AGENT_ARCHS                    space-separated architectures to build (default: host uname -m)
#   AMBULANDO_APP_BUILD_VERSION              helper CFBundleVersion (default: the enclosing app's CFBundleVersion)
#   AMBULANDO_AGENT_HOST_PROVISIONING_PROFILE optional path to macOS provisioning profile for studio.otherstuff.ambulando.mac.agent-host
#   AMBULANDO_REQUIRE_DP_KEYCHAIN            set to 1 to fail if Data Protection Keychain signing prerequisites are missing
set -euo pipefail
unsetopt MONITOR 2>/dev/null || true
trap '' TTIN TTOU
autoload -Uz is-at-least

ROOT=${0:A:h:h}
APP=${1:?Usage: scripts/build-local-agent-runtime.sh <Ambulando.app> [sign-identity] [archs]}
IDENTITY=${2:--}
ARCHS_RAW=${3:-${AMBULANDO_AGENT_ARCHS:-$(uname -m)}}
IDENTITY_NAME=${AMBULANDO_SIGN_IDENTITY_NAME:-$IDENTITY}
SCRATCH="${AMBULANDO_AGENT_BUILD_SCRATCH:-$ROOT/build/local-agent-release}"
RUNTIME_SRC="$ROOT/LocalAgentRuntime"
MIN_NODE="22.19.0"

[[ -d "$APP" ]] || { print -u2 "error: app bundle not found: $APP"; exit 1; }
[[ -f "$ROOT/scripts/build-diagnostics.sh" ]] && source "$ROOT/scripts/build-diagnostics.sh"

typeset -F 3 SECONDS=0 comp_phase_start=0
comp_phase=deps
comp_timings=""
comp_begin_phase() {
    local -F 3 now=$SECONDS
    local -F 3 elapsed=$(( now - comp_phase_start ))
    comp_timings+=" $comp_phase=${elapsed}s"
    comp_phase=$1
    comp_phase_start=$now
}

# Find a real Node >= 22.19.0 binary (checking explicit override, PATH, and standard macOS / version-manager paths).
# Resolves symlinks and shim wrappers via process.execPath so the bundled binary is always a real Mach-O executable.
resolve_node() {
    local -a candidates=()
    local -a seen=()
    local -a rejected=()
    local cand real ver

    if [[ -n ${AMBULANDO_NODE_BIN:-} ]]; then
        candidates+=("$AMBULANDO_NODE_BIN")
    fi
    if command -v node >/dev/null 2>&1; then
        candidates+=("$(command -v node)")
    fi
    local dir
    for dir in \
        "$HOME/.local/bin" \
        /opt/homebrew/bin \
        /usr/local/bin \
        "$HOME/.volta/bin" \
        "$HOME/.local/share/mise/shims" \
        "$HOME/.asdf/shims" \
        "$HOME/.nodenv/shims"; do
        [[ -x "$dir/node" ]] && candidates+=("$dir/node")
    done
    local -a nvm_bins=("$HOME"/.nvm/versions/node/v*/bin/node(NOn))
    local -a fnm_bins1=("$HOME/Library/Application Support/fnm/node-versions"/v*/installation/bin/node(NOn))
    local -a fnm_bins2=("$HOME/.local/share/fnm/node-versions"/v*/installation/bin/node(NOn))
    candidates+=($nvm_bins $fnm_bins1 $fnm_bins2)

    for cand in $candidates; do
        [[ -n "$cand" && -x "$cand" ]] || continue
        local key=${cand:A}
        (( ${seen[(Ie)$key]} )) && continue
        seen+=("$key")

        ver=$("$cand" -p 'process.versions.node' 2>/dev/null) || continue
        if ! is-at-least "$MIN_NODE" "$ver"; then
            rejected+=("$cand (v$ver)")
            continue
        fi
        real=$("$cand" -p 'process.execPath' 2>/dev/null) || continue
        real=${real:A}
        [[ -x "$real" ]] || continue
        if ! file -b "$real" | grep -q "Mach-O"; then
            rejected+=("$cand -> $real (not Mach-O)")
            continue
        fi
        print -r -- "$real|$ver|${cand:h}"
        return 0
    done

    print -u2 "error: Node >= $MIN_NODE is required to bundle LocalAgentRuntime (Pi Durable 1.5.0)."
    if (( ${#rejected} )); then
        print -u2 "    Found incompatible Node installations: ${(j:, :)rejected}"
    else
        print -u2 "    No node executable found in PATH, Homebrew, /usr/local/bin, ~/.local/bin, nvm, fnm, volta, mise, or asdf."
    fi
    print -u2 "    Install Node 22.19+ (https://nodejs.org or brew install node) or set AMBULANDO_NODE_BIN."
    return 1
}

NODE_INFO=$(resolve_node)
NODE_BIN=${NODE_INFO%%|*}
NODE_REST=${NODE_INFO#*|}
NODE_VER=${NODE_REST%%|*}
NODE_CAND_DIR=${NODE_REST#*|}
NODE_REAL_DIR=${NODE_BIN:h}

# Ensure npm matching the chosen Node is discoverable.
path=("$NODE_CAND_DIR" "$NODE_REAL_DIR" $path)

print "==> Ensuring LocalAgentRuntime Pi Durable 1.5.0 dependencies"
LOCK_STAMP=$(shasum -a 256 "$RUNTIME_SRC/package.json" "$RUNTIME_SRC/package-lock.json" | shasum -a 256 | cut -d' ' -f1)
LOCK_STAMP_FILE="$RUNTIME_SRC/node_modules/.ambulando-lock-stamp"
if [[ -f "$RUNTIME_SRC/node_modules/@earendil-works/pi-durable/package.json" \
      && -f "$LOCK_STAMP_FILE" \
      && "$(<$LOCK_STAMP_FILE)" == "$LOCK_STAMP" ]]; then
    print "    LocalAgentRuntime node_modules up to date"
else
    command -v npm >/dev/null 2>&1 || {
        print -u2 "error: npm is required to install LocalAgentRuntime dependencies (selected Node $NODE_VER at $NODE_BIN)."
        exit 1
    }
    (cd "$RUNTIME_SRC" && npm ci --ignore-scripts --no-audit --no-fund >/dev/null)
    print -r -- "$LOCK_STAMP" >| "$LOCK_STAMP_FILE"
fi

# Build AmbulandoAgentHost for each requested architecture (separately, because SwiftPM's multi-arch XCBuild mode
# fails on swift-secp256k1's SharedSourcesPlugin), then combine with lipo when multiple architectures are built.
local -a req_archs=(${=ARCHS_RAW})
local -a valid_archs=()
local a
for a in $req_archs; do
    case "$a" in
        arm64|x86_64) (( ${valid_archs[(Ie)$a]} )) || valid_archs+=("$a") ;;
    esac
done
(( ${#valid_archs} )) || valid_archs=("$(uname -m)")

comp_begin_phase swift
local -a built_bins=() fx_bins=() routine_bins=()
for a in $valid_archs; do
    print "==> Building AmbulandoAgentHost (Release, $a)"
    # SwiftPM keeps a single build database at the scratch root. Switching
    # triples there can invalidate the other slice on the next package run.
    slice_scratch=$SCRATCH
    if (( ${#valid_archs} > 1 )); then
        slice_scratch="$SCRATCH/$a"
    fi
    mkdir -p "$slice_scratch"
    local slice_cold=0
    [[ ! -f "$slice_scratch/build.db" ]] && slice_cold=1
    local prev_stamps="$slice_scratch/.ambulando-companion-inputs-$a.tsv"
    local curr_stamps="$slice_scratch/.ambulando-companion-inputs-$a.current.tsv"
    local swift_log="$slice_scratch/swift-build-$a.log"
    if (( $+functions[diag_write_companion_stamps] )); then
        diag_write_companion_stamps "$ROOT" "$curr_stamps"
    fi
    local -F 3 slice_t0=$SECONDS
    swift build -c release --arch "$a" \
        --package-path "$ROOT/AmbulandoLocalAgent" \
        --scratch-path "$slice_scratch" 2>&1 | /usr/bin/tee "$swift_log"
    local -F 3 slice_elapsed=$(( SECONDS - slice_t0 ))
    if (( $+functions[diag_summarize_swiftpm] )); then
        diag_summarize_swiftpm "$swift_log" "$a" "$slice_elapsed" "$slice_cold" "$prev_stamps" "$curr_stamps"
        [[ -f "$curr_stamps" ]] && /bin/mv -f "$curr_stamps" "$prev_stamps"
    fi
    local bin="$slice_scratch/${a}-apple-macosx/release/AmbulandoAgentHost"
    [[ -x "$bin" ]] || { print -u2 "error: AmbulandoAgentHost binary missing at $bin"; exit 1; }
    routine_bins+=("${bin:h}/AmbulandoRoutineService")
    fx_bins+=("${bin:h}/AmbulandoFxHelper")
    built_bins+=("$bin")
done
comp_begin_phase stage

if (( ${#built_bins} == 1 )); then
    HOST_BIN=${built_bins[1]}
else
    HOST_BIN="$SCRATCH/AmbulandoAgentHost-universal"
    lipo -create $built_bins -output "$HOST_BIN"
    chmod 755 "$HOST_BIN"
fi
HOST_ARCHS=$(lipo -archs "$HOST_BIN" 2>/dev/null || print unknown)
NODE_ARCHS=$(lipo -archs "$NODE_BIN" 2>/dev/null || print unknown)
print "    Bundling AmbulandoAgentHost ($HOST_ARCHS) and Node $NODE_VER ($NODE_ARCHS) from $NODE_BIN"

HELPER_APP="$APP/Contents/Helpers/AmbulandoAgentHost.app"
RUNTIME_DST="$APP/Contents/Resources/LocalAgentRuntime"

rm -rf "$RUNTIME_DST" "$HELPER_APP" "$APP/Contents/Helpers/AmbulandoAgentHost" "$APP/Contents/Library/LaunchAgents/studio.otherstuff.ambulando.mac.agent-host.plist"
mkdir -p "$HELPER_APP/Contents/MacOS" "$RUNTIME_DST/node/bin"

cp "$HOST_BIN" "$HELPER_APP/Contents/MacOS/AmbulandoAgentHost"
chmod 755 "$HELPER_APP/Contents/MacOS/AmbulandoAgentHost"
cp "$ROOT/Config/AmbulandoAgentHost-Info.plist" "$HELPER_APP/Contents/Info.plist"

# Align the helper's CFBundleVersion with the enclosing Ambulando.app when available so LaunchServices tracks upgrades cleanly.
# Xcode passes the build being produced (its Info.plist may not be written yet); otherwise read the finished app's plist.
APP_BUILD_VER=${AMBULANDO_APP_BUILD_VERSION:-$(/usr/libexec/PlistBuddy -c "Print :CFBundleVersion" "$APP/Contents/Info.plist" 2>/dev/null || true)}
if [[ -n "$APP_BUILD_VER" ]]; then
    /usr/libexec/PlistBuddy -c "Set :CFBundleVersion $APP_BUILD_VER" "$HELPER_APP/Contents/Info.plist"
fi

cp "$NODE_BIN" "$RUNTIME_DST/node/bin/node"
chmod 755 "$RUNTIME_DST/node/bin/node"
cp "$RUNTIME_SRC/worker.mjs" "$RUNTIME_SRC/managed.mjs" "$RUNTIME_SRC/inactivity.mjs" "$RUNTIME_SRC/package.json" "$RUNTIME_SRC/package-lock.json" "$RUNTIME_DST/"
ditto "$RUNTIME_SRC/node_modules" "$RUNTIME_DST/node_modules"
rm -f "$RUNTIME_DST/node_modules/.ambulando-lock-stamp"

source "$ROOT/scripts/mac-dp-keychain-sign.sh"
# Sign nested Mach-O binaries cleanly (node + any native addons + companion helper app).
timestamp=--timestamp=none
if [[ $IDENTITY == "Developer ID Application"* || $IDENTITY_NAME == "Developer ID Application"* ]]; then
    timestamp=--timestamp
fi

comp_begin_phase sign
print "==> Signing bundled LocalAgentRuntime Mach-O leaves with $IDENTITY"
find "$RUNTIME_DST" -type f \( -perm -111 -o -name '*.node' -o -name '*.dylib' -o -name '*.so' \) -print0 | while IFS= read -r -d '' file; do
    if file -b "$file" | grep -q "Mach-O"; then
        mac_sign --force --options runtime $timestamp \
            --entitlements "$ROOT/Config/LocalAgentNode.entitlements" \
            --sign "$IDENTITY" "$file"
    fi
done

FX_APP="$HELPER_APP/Contents/Helpers/AmbulandoFxHelper.app"
mkdir -p "$FX_APP/Contents/MacOS"
cp "$ROOT/Config/AmbulandoFxHelper-Info.plist" "$FX_APP/Contents/Info.plist"
if [[ -n "$APP_BUILD_VER" ]]; then
    /usr/libexec/PlistBuddy -c "Set :CFBundleVersion $APP_BUILD_VER" "$FX_APP/Contents/Info.plist"
fi
lipo -create $fx_bins -output "$FX_APP/Contents/MacOS/AmbulandoFxHelper"
# An ad hoc code change cannot inherit the prior sandbox container's
# signing identity. Fx is stateless. Pin a container for these exact inputs
# in the signed parent instead of prompting for access to earlier builds.
if [[ $IDENTITY == "-" ]]; then
    fx_hash=$(cat "$FX_APP/Contents/MacOS/AmbulandoFxHelper" "$FX_APP/Contents/Info.plist" \
        "$ROOT/Config/FxHelper.entitlements" | shasum -a 256 | cut -c1-32)
    fx_id="studio.otherstuff.ambulando.mac.fx.local-$fx_hash"
    plutil -replace CFBundleIdentifier -string "$fx_id" "$FX_APP/Contents/Info.plist"
    plutil -insert AmbulandoFxIdentifier -string "$fx_id" "$HELPER_APP/Contents/Info.plist"
fi
mac_sign --force --options runtime $timestamp --entitlements "$ROOT/Config/FxHelper.entitlements" --sign "$IDENTITY" "$FX_APP"
codesign --verify --strict "$FX_APP"

print "==> Signing companion AmbulandoAgentHost.app with $IDENTITY"
ROUTINE_XPC="$APP/Contents/XPCServices/studio.otherstuff.ambulando.mac.routines.xpc"
mkdir -p "$ROUTINE_XPC/Contents/MacOS"
cp "$ROOT/Config/RoutineService-Info.plist" "$ROUTINE_XPC/Contents/Info.plist"
if [[ -n "$APP_BUILD_VER" ]]; then
    /usr/libexec/PlistBuddy -c "Set :CFBundleVersion $APP_BUILD_VER" "$ROUTINE_XPC/Contents/Info.plist"
fi
lipo -create $routine_bins -output "$ROUTINE_XPC/Contents/MacOS/AmbulandoRoutineService"
routine_required=${AMBULANDO_REQUIRE_DP_KEYCHAIN:-0}
[[ -n ${AMBULANDO_ROUTINE_PROVISIONING_PROFILE:-} ]] && routine_required=1
host_required=${AMBULANDO_REQUIRE_DP_KEYCHAIN:-0}
if [[ ${AMBULANDO_REQUIRE_AGENT_HOST_DP_KEYCHAIN:-0} == 1 ]]; then
    host_required=1
fi
AMBULANDO_DISABLE_DP_KEYCHAIN="$(( host_required && ! routine_required ? 1 : ${AMBULANDO_DISABLE_DP_KEYCHAIN:-0} ))" \
dpk_prepare_bundle "$ROUTINE_XPC" "studio.otherstuff.ambulando.mac.routines" \
    "$ROOT/Config/RoutineService.entitlements" "$IDENTITY" "$IDENTITY_NAME" \
    "${AMBULANDO_ROUTINE_PROVISIONING_PROFILE:-}" "$routine_required"
mac_sign --force --options runtime $timestamp --entitlements "$DPK_ENTITLEMENTS_FILE" --sign "$IDENTITY" "$ROUTINE_XPC"
if [[ -n $DPK_TEMP_ENTITLEMENTS ]]; then rm -f "$DPK_TEMP_ENTITLEMENTS"; fi
codesign --verify --strict "$ROUTINE_XPC"

dpk_prepare_bundle \
    "$HELPER_APP" \
    "studio.otherstuff.ambulando.mac.agent-host" \
    "$ROOT/Config/LocalAgentHost.entitlements" \
    "$IDENTITY" \
    "$IDENTITY_NAME" \
    "${AMBULANDO_AGENT_HOST_PROVISIONING_PROFILE:-}" \
    "$host_required"
if [[ $DPK_MODE == enabled ]]; then
    print "    Data Protection Keychain enabled for helper (isolated access group: $DPK_ACCESS_GROUP)"
else
    print "    Ad-hoc/unprovisioned helper signing ($DPK_REASON)."
    print "    Personal unlock supplies the separate agent vault key in memory. Existing Data Protection Keychain vaults cannot be downgraded."
fi
mac_sign --force --options runtime $timestamp \
    --identifier "studio.otherstuff.ambulando.mac.agent-host" \
    --entitlements "$DPK_ENTITLEMENTS_FILE" \
    --sign "$IDENTITY" "$HELPER_APP"
if [[ -n $DPK_TEMP_ENTITLEMENTS ]]; then rm -f "$DPK_TEMP_ENTITLEMENTS"; fi

if (( host_required )); then
    signing=$(dpk_resolve_identity "$IDENTITY" "$IDENTITY_NAME")
    if (( routine_required )); then
        dpk_verify_signed_bundle "$ROUTINE_XPC" studio.otherstuff.ambulando.mac.routines "${signing##*|}" "${signing%%|*}" 0
    fi
    dpk_verify_signed_bundle "$HELPER_APP" studio.otherstuff.ambulando.mac.agent-host "${signing##*|}" "${signing%%|*}" 0
fi
codesign --verify --strict --verbose=1 "$HELPER_APP"
codesign --verify --strict --verbose=1 "$RUNTIME_DST/node/bin/node"
comp_begin_phase done
print -r -- "==> Companion timing archs=${(j:+:)valid_archs}$comp_timings total=${SECONDS}s"
print "==> Staged and signed AmbulandoAgentHost ($HOST_ARCHS) + Pi Durable 1.5.0 inside $APP"
