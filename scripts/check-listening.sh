#!/usr/bin/env bash
#
# Check Replay's per-day aggregation and the week that spans two months.
#
# # Why this exists
#
# `ListeningStore` is where Replay's numbers are computed, and the numbers are
# wrong in ways a build cannot see: a per-day row seeded from a month's running
# total reports minutes that never happened, and a week whose Monday falls in the
# previous month reads a file the month buckets do not open. Both are off-by-a-
# bucket mistakes rather than crashes, so they survive every build and every
# screenshot.
#
# This compiles the shipped store with a checker that records samples on chosen
# days into a temporary folder and asks for the summaries. It never touches the
# real listening library.

set -euo pipefail

cd "$(dirname "$0")/.."
ROOT="$PWD"
APP="$ROOT/AppleApp"
FW="$APP/Frameworks/BitChordShared.xcframework/macos-arm64"
CHECK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/bitchord-listening-check.XXXXXXXX")"
trap 'rm -rf -- "$CHECK_DIR"' EXIT
store="$APP/Sources/PlaybackSession/ListeningStore.swift"
checker="$ROOT/scripts/listening-verify/main.swift"
if [[ "$(uname -s)" == "Linux" ]]; then
  # These two files import the Apple framework but use only Foundation here.
  sed '/^import BitChordShared/d' "$store" > "$CHECK_DIR/ListeningStore.swift"
  sed '/^import BitChordShared/d' "$checker" > "$CHECK_DIR/main.swift"
  store="$CHECK_DIR/ListeningStore.swift"
  checker="$CHECK_DIR/main.swift"
  compiler=(swiftc)
else
  if [ ! -d "$FW" ]; then
    echo "BitChordShared.xcframework is missing — run ./scripts/build-shared-framework.sh first." >&2
    exit 1
  fi
  compiler=(xcrun swiftc -sdk "$(xcrun --show-sdk-path --sdk macosx)" -target arm64-apple-macos15.0
    -module-cache-path "$CHECK_DIR/modules" -F "$FW" -framework BitChordShared
    -Xlinker -rpath -Xlinker "$FW/BitChordShared.framework/Versions/A")
fi

"${compiler[@]}" \
  -D DEBUG \
  -swift-version 5 \
  -o "$CHECK_DIR/check" \
  "$store" \
  "$APP/Sources/UI/AnnualReplayDeck.swift" \
  "$APP/Sources/UI/Library/PlaylistFileReader.swift" \
  "$APP/Sources/PlaybackSession/QueueEntry.swift" \
  "$APP/Sources/PlaybackSession/ImportedListeningHistory.swift" \
  "$APP/Sources/PlaybackSession/LivePlaylistSong.swift" \
  "$APP/Sources/PlaybackSession/LivePlaylistSearch.swift" \
  "$APP/Sources/PlaybackSession/SmartPlaylist.swift" \
  "$ROOT/scripts/listening-verify/LiveSearchChecks.swift" \
  "$checker"

source "$ROOT/scripts/verification-home.sh"
prepare_verification_home "$CHECK_DIR"
"$CHECK_DIR/check"
