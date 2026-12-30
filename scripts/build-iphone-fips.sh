#!/bin/bash
set -euo pipefail

repo="$(cd "$(dirname "$0")/.." && pwd)"
work="$repo/tmp/ios-fips"
export PATH="/opt/homebrew/bin:$PATH"
export IPHONEOS_DEPLOYMENT_TARGET=18.0
export RUSTC="$(rustup which --toolchain 1.98.0 rustc)"
export RUSTDOC="$(rustup which --toolchain 1.98.0 rustdoc)"
if [ "$#" -eq 0 ]; then set -- aarch64-apple-ios; fi

mkdir -p "$work/engine"
# Preserve unchanged mtimes for Cargo, even after a checkout. Vendor
# sources are patched and synchronized separately. Keep old targets safe.
rsync -rc --delete --exclude=/vendor --exclude=/target \
    "$repo/FipsPacketTunnel/Engine/" "$work/engine/"
export CARGO_TARGET_DIR="$work/target"
export AMBULANDO_FIPS_HEAD="$(git -C "$repo" rev-parse HEAD 2>/dev/null || true)"
export AMBULANDO_FIPS_DIRTY=0
if [[ -n "$(git -C "$repo" status --porcelain 2>/dev/null || true)" ]]; then
    export AMBULANDO_FIPS_DIRTY=1
fi
python3 "$repo/scripts/prepare-iphone-fips.py" "$work"

# The output is a static library for each SDK, never embedded as a dylib.
for target in "$@"; do
    rustup run 1.98.0 cargo build --locked --release --manifest-path "$work/engine/Cargo.toml" --target "$target"
    mkdir -p "$work/lib/$target"
    rsync -c "$CARGO_TARGET_DIR/$target/release/libwmapp_fips_ios.a" "$work/lib/$target/"
done
