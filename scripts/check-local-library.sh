#!/bin/bash
set -euo pipefail
repo="$(cd "$(dirname "$0")/.." && pwd)"
scratch="$(mktemp -d)"
trap 'rm -rf -- "$scratch"' EXIT
bin="$scratch/local-library-verify"
if [[ "$(uname -s)" == Linux ]]; then
  compiler=(swiftc)
else
  compiler=(xcrun swiftc -module-cache-path "$scratch/modules")
fi
"${compiler[@]}" -o "$bin" \
  "$repo/AppleApp/Sources/PlaybackSession/LocalTrackOrder.swift" \
  "$repo/scripts/local-library-verify/main.swift"
"$bin"
