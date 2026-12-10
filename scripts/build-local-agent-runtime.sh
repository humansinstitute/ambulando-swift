#!/bin/zsh
# Builds and stages the companion AmbulandoAgentHost binary + bundled Pi Durable 1.5.0 runtime into an Ambulando.app bundle,
# signing every nested Mach-O leaf before the enclosing app is signed.
#
# Usage:
#   scripts/build-local-agent-runtime.sh <path-to-Ambulando.app> [sign-identity]
set -euo pipefail

ROOT=${0:A:h:h}
APP=${1:?Usage: scripts/build-local-agent-runtime.sh <Ambulando.app> [sign-identity]}
IDENTITY=${2:--}
SCRATCH="$ROOT/build/local-agent-release"
RUNTIME_SRC="$ROOT/LocalAgentRuntime"

[[ -d "$APP" ]] || { print -u2 "error: app bundle not found: $APP"; exit 1; }

print "==> Ensuring LocalAgentRuntime Pi Durable 1.5.0 dependencies"
(cd "$RUNTIME_SRC" && npm ci --ignore-scripts --no-audit --no-fund >/dev/null)

print "==> Building AmbulandoAgentHost (Release, arm64)"
swift build -c release --arch arm64 \
    --package-path "$ROOT/AmbulandoLocalAgent" \
    --scratch-path "$SCRATCH"

HOST_BIN="$SCRATCH/arm64-apple-macosx/release/AmbulandoAgentHost"
[[ -x "$HOST_BIN" ]] || { print -u2 "error: AmbulandoAgentHost binary missing at $HOST_BIN"; exit 1; }

# Locate Node >= 22 binary to bundle alongside Pi Durable 1.5.0.
NODE_BIN=${AMBULANDO_NODE_BIN:-$(command -v node || true)}
[[ -n "$NODE_BIN" && -x "$NODE_BIN" ]] || { print -u2 "error: node >= 22.19 is required to bundle LocalAgentRuntime"; exit 1; }
NODE_VER=$("$NODE_BIN" -p 'process.versions.node')
print "    Bundling Node $NODE_VER from $NODE_BIN"

HELPERS_DIR="$APP/Contents/Helpers"
LAUNCH_DIR="$APP/Contents/Library/LaunchAgents"
RUNTIME_DST="$APP/Contents/Resources/LocalAgentRuntime"

rm -rf "$RUNTIME_DST"
mkdir -p "$HELPERS_DIR" "$LAUNCH_DIR" "$RUNTIME_DST/node/bin"

cp "$HOST_BIN" "$HELPERS_DIR/AmbulandoAgentHost"
chmod 755 "$HELPERS_DIR/AmbulandoAgentHost"
cp "$ROOT/Config/studio.otherstuff.ambulando.mac.agent-host.plist" "$LAUNCH_DIR/studio.otherstuff.ambulando.mac.agent-host.plist"

cp "$NODE_BIN" "$RUNTIME_DST/node/bin/node"
chmod 755 "$RUNTIME_DST/node/bin/node"
cp "$RUNTIME_SRC/worker.mjs" "$RUNTIME_SRC/package.json" "$RUNTIME_SRC/package-lock.json" "$RUNTIME_DST/"
ditto "$RUNTIME_SRC/node_modules" "$RUNTIME_DST/node_modules"

# Sign nested Mach-O binaries cleanly (node + any native addons + companion host binary).
timestamp=--timestamp=none
[[ $IDENTITY == "Developer ID Application"* ]] && timestamp=--timestamp

print "==> Signing bundled LocalAgentRuntime Mach-O leaves with $IDENTITY"
while IFS= read -r -d '' file; do
    if file -b "$file" | grep -q "Mach-O"; then
        codesign --force --options runtime $timestamp \
            --entitlements "$ROOT/Config/LocalAgentNode.entitlements" \
            --sign "$IDENTITY" "$file"
    fi
done < <(find "$RUNTIME_DST" -type f -print0)

print "==> Signing companion AmbulandoAgentHost with $IDENTITY"
codesign --force --options runtime $timestamp \
    --identifier "studio.otherstuff.ambulando.mac.agent-host" \
    --entitlements "$ROOT/Config/LocalAgentHost.entitlements" \
    --sign "$IDENTITY" "$HELPERS_DIR/AmbulandoAgentHost"

codesign --verify --strict --verbose=1 "$HELPERS_DIR/AmbulandoAgentHost"
codesign --verify --strict --verbose=1 "$RUNTIME_DST/node/bin/node"
print "==> Staged and signed AmbulandoAgentHost + Pi Durable 1.5.0 inside $APP"
