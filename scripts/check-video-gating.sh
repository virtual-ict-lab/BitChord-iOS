#!/bin/bash
# The O9 picture gate, with fake surfaces and scene values.
#
# A device check can only say "the picture did/didn't show" once. The two rules
# that broke — a surface leaving is not the scene backgrounding, and a track
# without a videoId must clear the previous one — are arithmetic on state, so
# this compiles the real gate and pins them.
#
# Run: scripts/check-video-gating.sh
set -uo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
repo="$(cd "$here/.." && pwd)"

scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT
bin="$scratch/video-gating-verify"
compiler=(swiftc)
if command -v xcrun >/dev/null 2>&1; then compiler=(xcrun swiftc); fi
"${compiler[@]}" -O -o "$bin" \
  "$repo/AppleApp/Sources/App/ResolvedVideoSide.swift" \
  "$repo/AppleApp/Sources/UI/VideoSurfaceState.swift" \
  "$here/video-gating-verify/main.swift" || exit 2

"$bin"
