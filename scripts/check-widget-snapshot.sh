#!/usr/bin/env bash
# Exercise the shared file codec without WidgetKit or an App Group entitlement.
set -euo pipefail
cd "$(dirname "$0")/.."
scratch="$(mktemp -d "${TMPDIR:-/tmp}/bitchord-widget.XXXXXXXX")"
trap 'rm -rf -- "$scratch"' EXIT
swiftc -swift-version 5 AppleApp/Sources/Shared/WidgetSnapshot.swift \
  scripts/widget-snapshot-verify/main.swift -o "$scratch/check"
source "scripts/verification-home.sh" || exit 2
prepare_verification_home "$scratch" || exit 2
"$scratch/check" "$scratch"
