#!/bin/bash
set -euo pipefail
repo="$(cd "$(dirname "$0")/.." && pwd)"
verification_dir="$(mktemp -d)" || exit 2
trap 'rm -rf -- "$verification_dir"' EXIT
bin="$verification_dir/transport-verify"
xcrun swiftc -module-cache-path "$verification_dir/modules" -o "$bin" \
  "$repo/AppleApp/Sources/PlaybackSession/PlaybackLoadSubmissionGate.swift" \
  "$repo/scripts/transport-verify/main.swift"
"$bin"
