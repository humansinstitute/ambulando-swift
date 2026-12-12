#!/bin/bash
# Pass the derived data directory from a native-architecture AmbulandoMac Debug build.
set -euo pipefail
derived=${1:?Supply the Debug build derived data directory}
derived=$(cd "$derived" && pwd)
cd "$(dirname "$0")/.."
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
products="$derived/Build/Products/Debug"
intermediates="$derived/Build/Intermediates.noindex"
arch=$(uname -m)
objects="$intermediates/AmbulandoCore.build/Debug/AmbulandoCore.build/Objects-normal/$arch"

swiftc -swift-version 6 AmbulandoMac/MacUsageReport.swift scripts/mac-usage-check.swift -o "$scratch/pages"
"$scratch/pages"
swiftc -swift-version 6 -target "$arch-apple-macos15" -I "$products" \
    -Xcc -fmodule-map-file="$intermediates/GeneratedModuleMaps/libsecp256k1.modulemap" \
    AmbulandoMac/MacUsage{Client,Report}.swift scripts/mac-usage-request-check.swift \
    "$products"/{CryptoSwift,P256K,libsecp256k1}.o "$objects"/*.o -lsqlite3 -o "$scratch/request"
"$scratch/request"
