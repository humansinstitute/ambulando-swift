#!/bin/zsh
# Fails if the vendored NStack sync-encryption vectors differ from the NStack source of truth.
# Usage: scripts/check-sync-enc-vectors.sh [path-to-nstack-repo]  (default ~/code/wm/tower)
set -e
SRC="${1:-$HOME/code/wm/tower}/docs/contract/fixtures/workspace-sync-encryption-v1-vectors.json"
DST="$(cd "$(dirname "$0")/.." && pwd)/AmbulandoCore/Tests/AmbulandoCoreTests/Fixtures/workspace-sync-encryption-v1-vectors.json"
cmp "$SRC" "$DST" && echo "vectors identical ($(shasum -a 256 "$DST" | cut -c1-16))"
