#!/bin/bash
set -euo pipefail
repo="$(cd "$(dirname "$0")/.." && pwd)"
fw="$repo/AppleApp/Frameworks/BitChordShared.xcframework/macos-arm64"
verification_dir="$(mktemp -d)" || exit 2
trap 'rm -rf -- "$verification_dir"' EXIT
bin="$verification_dir/playback-settings-verify"
xcrun swiftc -module-cache-path "$verification_dir/modules" -o "$bin" \
  -F "$fw" -framework BitChordShared \
  -Xlinker -rpath -Xlinker "$fw/BitChordShared.framework/Versions/A" \
  "$repo/scripts/settings-verify/main.swift"
source "$repo/scripts/verification-home.sh"
prepare_verification_home "$verification_dir"
for mode in missing off on; do "$bin" "$mode"; done
