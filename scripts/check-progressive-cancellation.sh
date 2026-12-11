#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT
if command -v xcrun >/dev/null 2>&1; then
  compiler=(xcrun swiftc)
else
  compiler=(swiftc)
fi
"${compiler[@]}" -swift-version 5 \
  AppleApp/Sources/PlaybackSession/ProgressivePlaybackCancellation.swift \
  scripts/progressive-cancellation-verify/main.swift -o "$scratch/check"
"$scratch/check"
