#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
tmp="$(mktemp -d "${TMPDIR:-/tmp}/bitchord-module.XXXXXX")"
trap 'rm -rf -- "$tmp"' EXIT
swiftc -parse-as-library -swift-version 5 \
  AppleApp/Sources/App/GuardedHTTP.swift AppleApp/Sources/PlaybackSession/ModuleRequest.swift \
  scripts/module-requests-verify/check.swift -o "$tmp/check"
"$tmp/check"
