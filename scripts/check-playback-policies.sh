#!/usr/bin/env bash
# Platform-neutral policy checks. These do not build or exercise AVAudioSession.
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
  AppleApp/Sources/PlaybackSession/PlaybackLoadSubmissionGate.swift \
  scripts/transport-verify/main.swift -o "$scratch/transport"
"$scratch/transport"
"${compiler[@]}" -swift-version 5 -parse-as-library \
  AppleApp/Sources/PlaybackSession/PlaybackLoadBackgroundTime.swift \
  scripts/background-load-verify/check.swift -o "$scratch/background-load"
"$scratch/background-load"
"${compiler[@]}" -swift-version 5 -parse-as-library \
  AppleApp/Sources/PlaybackSession/PlaybackRecoveryPolicy.swift \
  scripts/stream-recovery-verify/check.swift -o "$scratch/recovery"
"$scratch/recovery"
"${compiler[@]}" -swift-version 5 \
  AppleApp/Sources/PlaybackSession/PlaybackEngineEventPolicy.swift \
  scripts/playback-event-source-verify/main.swift -o "$scratch/events"
"$scratch/events"
"${compiler[@]}" -swift-version 5 \
  AppleApp/Sources/UI/NowPlaying/PlaybackScrubSelection.swift \
  scripts/player-scrubbing-verify/main.swift -o "$scratch/scrubbing"
"$scratch/scrubbing"
"${compiler[@]}" -swift-version 5 -parse-as-library \
  AppleApp/Sources/PlaybackSession/AudioSessionReadiness.swift \
  AppleApp/Sources/PlaybackSession/NowPlayingLifecycle.swift \
  scripts/now-playing-verify/main.swift -o "$scratch/now-playing"
"$scratch/now-playing"
bash scripts/check-progressive-cancellation.sh
