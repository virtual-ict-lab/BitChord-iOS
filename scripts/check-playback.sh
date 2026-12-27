#!/bin/bash
# Playback resolution, against YouTube.
#
# The one thing in this app a fixture cannot check: whether a stream URL can be
# minted *and served*. Resolves a few real tracks and then reads a real 64 KiB
# window off each minted URL, because a resolution that hands back something the
# engine cannot read is not a resolution — and accepting one is exactly how the
# muxed-format bug shipped.
set -uo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
repo="$(cd "$here/.." && pwd)"

fw="$repo/AppleApp/Frameworks/BitChordShared.xcframework/macos-arm64"
verification_dir="$(mktemp -d)" || exit 2
trap 'rm -rf -- "$verification_dir"' EXIT
bin="$verification_dir/playback-verify"
xcrun swiftc -O -module-cache-path "$verification_dir/modules" -o "$bin" \
  -F "$fw" -framework BitChordShared -framework WebKit \
  -Xlinker -rpath -Xlinker "$fw/BitChordShared.framework/Versions/A" \
  "$repo/AppleApp/Sources/App/YouTubeChallengeSolver.swift" \
  "$repo/AppleApp/Sources/App/GuardedHTTP.swift" \
  "$repo/AppleApp/Sources/App/YouTubePlayerJs.swift" \
  "$repo/AppleApp/Sources/App/ApplePoTokenProvider.swift" \
  "$here/playback-verify/main.swift"

source "$repo/scripts/verification-home.sh" || exit 2
prepare_verification_home "$verification_dir" || exit 2
"$bin" "$repo/AppleApp/Resources/YouTubeSolver"
