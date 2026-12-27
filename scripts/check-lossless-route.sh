#!/usr/bin/env bash
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
python3 - "$root" <<'PY'
import sys
from pathlib import Path

root = Path(sys.argv[1])
route = (root / "AppleApp/Sources/PlaybackSession/LosslessRoute.swift").read_text()
state = (root / "AppleApp/Sources/PlaybackSession/AudioRouteState.swift").read_text()
upgrade = (root / "AppleApp/Sources/PlaybackSession/PlaybackController+QualityUpgrade.swift").read_text()
source = (root / "AppleApp/Sources/PlaybackSession/PlaybackController+SourceResolution.swift").read_text()
session = (root / "AppleApp/Sources/PlaybackSession/AudioSessionManager.swift").read_text()
kotlin = (root / "shared/src/commonMain/kotlin/com/music/bitchord/data/sources/SourceResolver.kt").read_text()
preferences = (root / "AppleApp/Sources/PlaybackSession/PlaybackController+Preferences.swift").read_text()
checks = {
    "unknown Bluetooth codec is conservatively capped": "guard let codec = bluetoothCodec?.lowercased() else { return false }" in route,
    "source quality can remain lossless independently of the physical Bluetooth output": "PlaybackCodecCapabilities.allowLosslessSources" in kotlin and "StreamRequest.Best" in kotlin and "val allowLosslessSources" in (root / "shared/src/commonMain/kotlin/com/music/bitchord/data/sources/PlaybackCodecCapabilities.kt").read_text(),
    "direct wired routes can carry lossless": "guard route.contains(\"bluetooth\") else { return true }" in route,
    "bit-perfect requires lossless integer PCM and a direct route": "guard sourceIsLossless, integerPcm else { return false }" in route and "!route.contains(\"airplay\")" in route,
    "the route policy drives codec capability": "LosslessRoute.permitsLossless(routeKind: kind)" in state,
    "AirPlay output rate is clamped to 44.1–48 kHz": "cappedLosslessSampleRate" in session and "44_100" in route and "48_000" in route,
    "speaker normalization compares the AVAudioSession raw port value": "AVAudioSession.Port.builtInSpeaker.rawValue" in preferences,
    "bit-perfect remains opt-in and engine startup applies eligibility gating": 'bit_perfect_output", default: false' in (root / "AppleApp/Sources/PlaybackSession/PlaybackController.swift").read_text() and "let startBitPerfect = effectiveBitPerfectOutput" in (root / "AppleApp/Sources/PlaybackSession/PlaybackController.swift").read_text() and "setBitPerfectEnabled(enabled: startBitPerfect)" in (root / "AppleApp/Sources/PlaybackSession/PlaybackController.swift").read_text() and "guard bitPerfectOutput" in preferences,
    "Settings UI keeps automatic bit-perfect opt-in": 'bit_perfect_output", default: false' in (root / "AppleApp/Sources/UI/Settings/SettingsView.swift").read_text(),
    "route changes follow source preference and re-offer after returning to wired": "qualityUpgradeTask?.cancel()" in (root / "AppleApp/Sources/PlaybackSession/PlaybackController.swift").read_text() and "returnedFromBluetooth" in (root / "AppleApp/Sources/PlaybackSession/PlaybackController.swift").read_text(),
}
for label, passed in checks.items():
    print(f"{'PASS' if passed else 'FAIL'} {label}")
if not all(checks.values()):
    raise SystemExit(1)
PY

scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT
sed '/^import BitChordShared$/d' "$root/AppleApp/Sources/PlaybackSession/QualityUpgrade.swift" > "$scratch/QualityUpgrade.swift"
cat > "$scratch/RoutePolicySelfCheck.swift" <<'SWIFT'
import Foundation

// Keep the host's actual pending-search state machine. The shared codec
// judgement and provider catalogue are external to this offline test.
struct KotlinInt { let value: Int32 }
struct SourceResolverBridge {
    static let shared = SourceResolverBridge()
    func sameRecordingAs(candidateSec: KotlinInt?, playingSec: KotlinInt?) -> Bool {
        candidateSec?.value == playingSec?.value
    }
    func worthSwapping(candidateJson: String, playingJson: String?) -> Bool { true }
    func canSubstituteForYouTube() -> Bool { true }
}

struct AudioRouteState {
    static let shared = Self()
    let carriesLossless = true
}
struct PlaybackCodecCapabilities {
    static let shared = Self()
    let allowLosslessSources = true
}
final class RouteFixture {
    struct Entry { let id = "active" }
    var routeUpgradeGeneration: (selection: UInt64, handoff: UInt64)? = (1, 0)
    var playGeneration: UInt64 = 1, handoffGeneration: UInt64 = 0
    var pendingStartGeneration: UInt64?
    var isPlaying = true, dolbyRenderer: String?, current: Entry? = Entry(), engineLoadedId: String? = "active"
    var nerd: (codec: String, kbps: UInt32)?
    var upgradeFor: String? = "active"
    var qualityUpgradeTask: Task<Void, Never>?
    var searches = 0
    func lookForBetterCopy(_ entry: Entry, codec: String, kbps: UInt32) {
        guard upgradeFor != entry.id else { return }
        searches += 1
    }
}

@main
struct RoutePolicySelfCheck {
    static func main() async {
        // AVAudioSession.Port.builtInSpeaker.rawValue is "Speaker"; .airPlay.rawValue is "AirPlay".
        precondition(LosslessRoute.permitsLossless(routeKind: "Speaker"))
        precondition(LosslessRoute.permitsLossless(routeKind: "USB"))
        precondition(LosslessRoute.permitsLossless(routeKind: "HDMI"))
        precondition(LosslessRoute.permitsLossless(routeKind: "AirPlay"))
        precondition(LosslessRoute.permitsLossless(routeKind: ""))
        precondition(!LosslessRoute.permitsLossless(routeKind: "BluetoothA2DP"))
        precondition(!LosslessRoute.permitsLossless(routeKind: "BluetoothA2DP", bluetoothCodec: "AAC"))
        precondition(!LosslessRoute.permitsLossless(routeKind: "BluetoothA2DP", bluetoothCodec: "SBC"))
        precondition(!LosslessRoute.permitsLossless(routeKind: "BluetoothA2DP", bluetoothCodec: "LDAC"))
        precondition(LosslessRoute.permitsLossless(routeKind: "BluetoothA2DP", bluetoothCodec: "aptX Lossless"))
        precondition(LosslessRoute.permitsBitPerfect(routeKind: "USB", sourceIsLossless: true, integerPcm: true))
        precondition(!LosslessRoute.permitsBitPerfect(routeKind: "AirPlay", sourceIsLossless: true, integerPcm: true))
        precondition(!LosslessRoute.permitsBitPerfect(routeKind: "BluetoothA2DP", sourceIsLossless: true, integerPcm: true))
        precondition(LosslessRoute.cappedLosslessSampleRate(routeKind: "AirPlay", requested: 96_000) == 48_000)
        precondition(LosslessRoute.cappedLosslessSampleRate(routeKind: "AirPlay", requested: 44_100) == 44_100)
        precondition(LosslessRoute.cappedLosslessSampleRate(routeKind: "USB", requested: 96_000) == 96_000)
        print("PASS executable route-policy self-check")

        var route = PlaybackQualityRoute()
        precondition(!route.observe(kind: "Speaker", carriesLossless: true))
        precondition(!route.observe(kind: "BluetoothA2DP", carriesLossless: false))
        precondition(!route.observe(kind: "", carriesLossless: true))
        precondition(route.observe(kind: "USB", carriesLossless: true))
        precondition(!route.observe(kind: "USB", carriesLossless: true))
        precondition(!route.observe(kind: "Speaker", carriesLossless: true))
        print("PASS repeated route notices and temporary disconnects re-offer once")

        let id = "track"
        let target = QualityUpgrade.Target(title: "Song", artist: "Artist", durationSec: 180)
        func adopt() -> Bool {
            QualityUpgrade.adoptUnresolved(mediaId: id, target: target, playingCodec: "AAC",
                                            playing: nil, canSubstitute: true)
        }
        precondition(adopt())
        _ = await QualityUpgrade.lookAgain(mediaId: id, playingDurationSec: 180) { nil }
        precondition(!adopt())
        QualityUpgrade.resetAutomaticAttemptForRoute(id)
        precondition(adopt())
        let stale = await QualityUpgrade.lookAgain(mediaId: id, playingDurationSec: 180) {
            QualityUpgrade.resetAutomaticAttemptForRoute(id)
            return QualityUpgrade.Candidate(url: "fixture", headers: [:],
                format: .init(codec: "FLAC", kbps: 900, lossless: true), durationSec: 180)
        }
        precondition(stale == nil && QualityUpgrade.isPending(id))
        _ = await QualityUpgrade.lookAgain(mediaId: id, playingDurationSec: 180) { nil }
        precondition(!QualityUpgrade.isPending(id))
        QualityUpgrade.refuseUpgrades(id)
        QualityUpgrade.resetAutomaticAttemptForRoute(id)
        precondition(!adopt())
        precondition(!QualityUpgrade.sameRecordingAs(Int.max, 180))
        print("PASS retry misses, discard stale results, and retain verification refusals")

        let lookup = Task<QualityUpgrade.Candidate?, Never> {
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            return nil
        }
        precondition(QualityUpgrade.settledForLess(mediaId: "active", target: target,
                                                  inFlight: lookup, canSubstitute: true))
        QualityUpgrade.resetAutomaticAttemptForRoute("active")
        precondition(lookup.isCancelled && QualityUpgrade.isPending("active"))
        _ = await lookup.value
        print("PASS cancelling an obsolete provider retains the playing track's target")

        let player = RouteFixture()
        player.pendingStartGeneration = player.playGeneration
        player.resumeQualitySearchAfterRouteChange()
        precondition(player.searches == 0 && player.routeUpgradeGeneration != nil)
        player.pendingStartGeneration = nil
        player.handoffGeneration += 1
        player.resumeQualitySearchAfterRouteChange()
        precondition(player.searches == 0 && player.routeUpgradeGeneration == nil)
        player.routeUpgradeGeneration = (player.playGeneration, player.handoffGeneration)
        let oldSearch = Task<Void, Never> { try? await Task.sleep(nanoseconds: 5_000_000_000) }
        player.qualityUpgradeTask = oldSearch
        player.resumeQualitySearchAfterRouteChange()
        player.resumeQualitySearchAfterRouteChange()
        precondition(oldSearch.isCancelled && player.searches == 1)
        await oldSearch.value
        print("PASS route retry waits for activation, ignores an old handoff and replaces a pending job once")

        let copy = QualityUpgrade.Candidate(url: "fixture", headers: [:],
            format: .init(codec: "FLAC", kbps: nil, lossless: true), durationSec: 180)
        QualityUpgrade.shelve("active", stream: copy)
        QualityUpgrade.force("active", stream: copy)
        QualityUpgrade.refuseUpgrades("active")
        QualityUpgrade.resetAutomaticAttemptForRoute("active")
        QualityUpgrade.shelve("active", stream: copy)
        QualityUpgrade.force("active", stream: copy)
        precondition(!QualityUpgrade.isPending("active") && !QualityUpgrade.isRacing("active"))
        precondition(QualityUpgrade.shelvedFor("active") == nil && QualityUpgrade.forcedStream("active") == nil)
        QualityUpgrade.askByHand("active")
        precondition(QualityUpgrade.settledForLess(mediaId: "active", target: target, canSubstitute: true))
        print("PASS route changes and late callbacks cannot revive a rejected copy before a manual retry")
    }
}
SWIFT
{
    echo 'extension RouteFixture {'
    sed -n '/^    func resumeQualitySearchAfterRouteChange()/,/^    }$/p' \
        "$root/AppleApp/Sources/PlaybackSession/PlaybackController.swift"
    echo '}'
} >> "$scratch/RoutePolicySelfCheck.swift"
swiftc "$root/AppleApp/Sources/PlaybackSession/LosslessRoute.swift" \
    "$root/AppleApp/Sources/PlaybackSession/PlaybackPreparationPolicy.swift" \
    "$scratch/QualityUpgrade.swift" "$scratch/RoutePolicySelfCheck.swift" -o "$scratch/route-policy-self-check"
"$scratch/route-policy-self-check"
