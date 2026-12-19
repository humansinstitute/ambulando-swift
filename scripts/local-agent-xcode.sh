#!/bin/zsh
# Xcode build phase (AmbulandoMac): stages the local agent helper app and bundled Pi Durable runtime into Ambulando.app so
# normal Xcode Debug, Release, and Test builds are complete without requiring scripts/mac-install.sh.
# Skips rebuilding when the staged app already matches the sources, architecture, signing identity, and build version (stamp).
set -euo pipefail
# Prevent SIGTTIN/SIGTTOU stops when xcodebuild runs this build phase in a background process group attached to a terminal PTY.
unsetopt MONITOR 2>/dev/null || true
trap '' TTIN TTOU

# mac-install.sh always builds and signs these pieces after xcodebuild with
# the final identity and profiles. Leave standalone Xcode builds self-contained.
if [[ ${AMBULANDO_INSTALLER_STAGES_AGENT:-NO} == YES ]]; then
    print "Deferring local agent staging to mac-install.sh"
    exit 0
fi

# This phase invokes codesign itself. Honor Xcode's unsigned source-validation builds too.
if [[ ${CODE_SIGNING_ALLOWED:-YES} == NO ]]; then
    print "Skipping local agent staging and signing for unsigned build"
    exit 0
fi

root=${0:A:h:h}
app=${CODESIGNING_FOLDER_PATH:-${TARGET_BUILD_DIR:-}/${FULL_PRODUCT_NAME:-}}
[[ -n "$app" && -d "$app" ]] || { print -u2 "error: local agent staging: app bundle not found at '$app'"; exit 1; }

# Include common macOS tool paths that Xcode's stripped build environment omits.
path=(
    "$HOME/.local/bin"
    /opt/homebrew/bin
    /usr/local/bin
    "$HOME/.volta/bin"
    "$HOME/.local/share/mise/shims"
    "$HOME/.asdf/shims"
    "$HOME/.nodenv/shims"
    "$HOME/.bun/bin"
    $path
)

# Choose signing identity matching Xcode's current target build.
sign_id=${EXPANDED_CODE_SIGN_IDENTITY:-${CODE_SIGN_IDENTITY:--}}
[[ -n "$sign_id" ]] || sign_id=-
sign_name=${EXPANDED_CODE_SIGN_IDENTITY_NAME:-}

# Choose helper architectures matching Xcode's build: host arch for active-arch Debug/Test, universal for multi-arch Release.
if [[ ${ONLY_ACTIVE_ARCH:-YES} == NO && ${ARCHS:-} == *arm64* && ${ARCHS:-} == *x86_64* ]]; then
    target_archs="arm64 x86_64"
else
    target_archs=${NATIVE_ARCH_ACTUAL:-$(uname -m)}
fi

# This phase runs before Xcode writes the app's Info.plist, which still holds the previous build's number on an in-place
# rebuild. The generated plist takes CFBundleVersion from CURRENT_PROJECT_VERSION, so that is the authoritative value.
app_build_ver=${CURRENT_PROJECT_VERSION:-$(/usr/libexec/PlistBuddy -c "Print :CFBundleVersion" "$app/Contents/Info.plist" 2>/dev/null || true)}

stamp_file="$app/Contents/Resources/LocalAgentRuntime/.stage-stamp"
stamp=$({
    cd "$root"
    cat \
        AmbulandoLocalAgent/Package.swift \
        AmbulandoLocalAgent/Package.resolved \
        LocalAgentRuntime/package.json \
        LocalAgentRuntime/package-lock.json \
        LocalAgentRuntime/worker.mjs LocalAgentRuntime/managed.mjs LocalAgentRuntime/inactivity.mjs \
        Config/AmbulandoAgentHost-Info.plist \
        Config/AmbulandoFxHelper-Info.plist \
        Config/RoutineService-Info.plist \
        Config/RoutineService.entitlements \
        Config/FxHelper.entitlements \
        Config/LocalAgentHost.entitlements \
        Config/LocalAgentNode.entitlements \
        scripts/build-local-agent-runtime.sh \
        scripts/mac-dp-keychain-sign.sh \
        scripts/local-agent-xcode.sh
    [[ -f AmbulandoCore/Package.swift ]] && cat AmbulandoCore/Package.swift
    [[ -f AmbulandoCore/Package.resolved ]] && cat AmbulandoCore/Package.resolved
    [[ -f scripts/build-diagnostics.sh ]] && cat scripts/build-diagnostics.sh
    if [[ -d AmbulandoCore/Sources/AmbulandoSyncCrypto ]]; then
        find AmbulandoCore/Sources/AmbulandoSyncCrypto -type f | LC_ALL=C sort | xargs cat
    fi
    find AmbulandoLocalAgent/Sources -type f | LC_ALL=C sort | xargs cat
    print -r -- "sign=$sign_id|name=$sign_name|archs=$target_archs|ver=$app_build_ver|node=${AMBULANDO_NODE_BIN:-}|routine=${AMBULANDO_ROUTINE_PROVISIONING_PROFILE:-}|profile=${AMBULANDO_AGENT_HOST_PROVISIONING_PROFILE:-}"
} | shasum -a 256 | cut -d' ' -f1)

complete() {
    [[ -x "$app/Contents/XPCServices/studio.otherstuff.ambulando.mac.routines.xpc/Contents/MacOS/AmbulandoRoutineService" \
       && -x "$app/Contents/Helpers/AmbulandoAgentHost.app/Contents/MacOS/AmbulandoAgentHost" \
       && -x "$app/Contents/Helpers/AmbulandoAgentHost.app/Contents/Helpers/AmbulandoFxHelper.app/Contents/MacOS/AmbulandoFxHelper" \
       && -f "$app/Contents/Helpers/AmbulandoAgentHost.app/Contents/Info.plist" \
       && -x "$app/Contents/Resources/LocalAgentRuntime/node/bin/node" \
       && -f "$app/Contents/Resources/LocalAgentRuntime/inactivity.mjs" \
       && -f "$app/Contents/Resources/LocalAgentRuntime/managed.mjs" \
       && -f "$app/Contents/Resources/LocalAgentRuntime/node_modules/tinfoil/package.json" \
       && -f "$app/Contents/Resources/LocalAgentRuntime/worker.mjs" \
       && -f "$app/Contents/Resources/LocalAgentRuntime/node_modules/@earendil-works/pi-durable/package.json" ]]
}

# Provisioning can change or expire without a source or pathname change.
# Re-stage signed products and only reuse verified ad hoc development output.
if [[ $sign_id == - && ${AMBULANDO_REQUIRE_DP_KEYCHAIN:-0} == 0 &&
      -z ${AMBULANDO_ROUTINE_PROVISIONING_PROFILE:-} && -z ${AMBULANDO_AGENT_HOST_PROVISIONING_PROFILE:-} &&
      -f "$stamp_file" && "$(<$stamp_file)" == "$stamp" ]] && complete \
   && codesign --verify --strict "$app/Contents/XPCServices/studio.otherstuff.ambulando.mac.routines.xpc" >/dev/null 2>&1 \
   && codesign --verify --strict "$app/Contents/Helpers/AmbulandoAgentHost.app" >/dev/null 2>&1; then
    print "Local agent helper and Pi Durable runtime up to date ($target_archs)"
    exit 0
fi

# SwiftPM must not inherit Xcode's SDKROOT, ARCHS, or target build settings, so invoke build-local-agent-runtime.sh cleanly.
# Redirect stdin from /dev/null so child tools in Xcode's background script process group can never stop on SIGTTIN.
env -i \
    HOME="$HOME" \
    PATH="${(j.:.)path}" \
    TMPDIR="${TMPDIR:-/tmp}" \
    ${DEVELOPER_DIR:+DEVELOPER_DIR=$DEVELOPER_DIR} \
    ${AMBULANDO_AGENT_BUILD_SCRATCH:+AMBULANDO_AGENT_BUILD_SCRATCH=$AMBULANDO_AGENT_BUILD_SCRATCH} \
    ${AMBULANDO_NODE_BIN:+AMBULANDO_NODE_BIN=$AMBULANDO_NODE_BIN} \
    ${sign_name:+AMBULANDO_SIGN_IDENTITY_NAME=$sign_name} \
    ${app_build_ver:+AMBULANDO_APP_BUILD_VERSION=$app_build_ver} \
    ${AMBULANDO_ROUTINE_PROVISIONING_PROFILE:+AMBULANDO_ROUTINE_PROVISIONING_PROFILE=$AMBULANDO_ROUTINE_PROVISIONING_PROFILE} \
    ${AMBULANDO_AGENT_HOST_PROVISIONING_PROFILE:+AMBULANDO_AGENT_HOST_PROVISIONING_PROFILE=$AMBULANDO_AGENT_HOST_PROVISIONING_PROFILE} \
    ${AMBULANDO_REQUIRE_DP_KEYCHAIN:+AMBULANDO_REQUIRE_DP_KEYCHAIN=$AMBULANDO_REQUIRE_DP_KEYCHAIN} \
    zsh "$root/scripts/build-local-agent-runtime.sh" "$app" "$sign_id" "$target_archs" </dev/null

complete || { print -u2 "error: local agent staging finished but $app is still missing a helper, plist, or runtime piece"; exit 1; }
print -r -- "$stamp" >| "$stamp_file"
