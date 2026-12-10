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
cp -R "$repo/FipsPacketTunnel/Engine/." "$work/engine/"
python3 "$repo/scripts/prepare-iphone-fips.py" "$work"

# The output is a static library for each SDK, never embedded as a dylib.
for target in "$@"; do
    rustup run 1.98.0 cargo build --locked --release --manifest-path "$work/engine/Cargo.toml" --target "$target"
    mkdir -p "$work/lib/$target"
    cp "$work/engine/target/$target/release/libwmapp_fips_ios.a" "$work/lib/$target/"
done
