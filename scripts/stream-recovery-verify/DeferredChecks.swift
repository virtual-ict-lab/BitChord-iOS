import Foundation

enum State { case playing, paused, buffering, stopped }
enum TrackEndReason { case natural, error }
enum RepeatMode { case off, one }
enum Command { case toggle, seek(Double) }
struct Entry { let id = "song", source = "yt:song", title = "Test", albumName: String? = nil }
enum Origin: String { case cache }
struct Failure { let source: String }
final class NetworkQuality {
    static let shared = NetworkQuality()
    var connected = false, pathChanges = 0
}
final class Engine {
    var seeks: [Double] = []
    func seek(seconds: Double) { seeks.append(seconds) }
    func pause() throws {}
    func stop() throws {}
    func holdTrackEnd(hold: Bool) throws {}
    func setSleepGain(gain: Float) throws {}
    var sourceErrors: [Failure] = []
    func drainSourceErrors() -> [Failure] { defer { sourceErrors.removeAll() }; return sourceErrors }
    struct Output { let bufferedFrames: UInt64 = 0 }
    func outputHealth() -> Output { Output() }
}
struct OutputStubs {
    func publish(entry: Entry?, isPlaying: Bool, canNext: Bool, canPrevious: Bool) {}
    func begin() {}
    func end() {}
    func pause() {}
    func stop() {}
    func seek(_ seconds: Double) {}
    func updateRate(_ rate: Double, position: Double) {}
    func update(position: Double) {}
    func advance(to: UInt64, _ op: () -> Void) { op() }
    func record(_ message: String, about: String? = nil) {}
}
enum AudioSessionManager { static let isActive = false }
enum QualityUpgrade { static func forget(_ id: String) {} }
struct VideoPlayback { static let shared = Self(); func transportClockChanged() {} }
final class PlaybackTrackerBridge {
    static let shared = PlaybackTrackerBridge()
    var starts: [String] = []
    func onTrackChanged(positionSeconds: Int64) {}
    func onPlaying(videoId: String) { starts.append(videoId) }
}
final class QueueBuilderBridge {
    static let shared = QueueBuilderBridge()
    var played: [String] = []
    func rememberPlayed(videoId: String) { played.append(videoId) }
}
final class ScrobbleBridge {
    static let shared = ScrobbleBridge()
    var durations: [Int32] = []
    func nowPlaying(artist: String, title: String, album: String?, durationSec: Int32, positionMs: Int64) {
        durations.append(durationSec)
    }
}
enum HeadphoneRouting { static let shared = OutputStubs() }
extension OutputStubs { func releaseWhenIdle() async {} }

final class PlaybackController {
    struct SearchFixture { var waitingAtNaturalEnd: Bool }
    var liveSearchQueue: SearchFixture?
    func toggleWaitingLiveSearch() -> Bool { false }
    static let backRestartsAfter = 3.0
    let engine = Engine(), nowPlaying = OutputStubs(), debugLog = OutputStubs()
    let widgetPublisher = OutputStubs(), canPlayNext = false, canPlayPrevious = true
    let loadBackgroundTime = OutputStubs(), loadSubmissionGate = OutputStubs()
    var dolbyRenderer: OutputStubs?
    var state: State = .playing, repeatMode: RepeatMode = .off
    var isPlaying: Bool { state == .playing }
    var current: Entry? = Entry(), queue = [Entry()], playingIndex = 0
    var engineLoadedId: String? = "song", loadedSourcePath: String? = "https://example.invalid/song"
    var historyVideoID: String?, lastError: String?, recoveringEntryID: String?
    var playGeneration: UInt64 = 2, resumeGeneration: UInt64 = 0, loadingGeneration: UInt64?
    var pendingStartGeneration: UInt64?
    var pendingFirstListenGeneration: UInt64?
    var sleepAfterTrack = false
    var scrobbleArmed = false, scrobbleSent = false, presenceUpdates = 0
    func scrobbleArtist(for entry: Entry) -> String { "Test" }
    func publishPresence() { presenceUpdates += 1 }
    var deferredNetworkRecovery: (entryID: String, position: Double, generation: UInt64)?
    var resolvedOrigin: [String: Origin] = [:], sourceDecisionNotes: [String: String] = [:]
    var streamRecovery = PlaybackRecoveryPolicy(), streamRecoveryPathChanges = 0
    var restoredStart: (String, Double)?, recoveryNeedsFreshResolution = false
    var partyOutputResumeFailed = false, wasInterrupted = false, smartMixInProgress = false, holdAfterLoad = false
    var playbackPosition = 23.0, position = 23.0, duration = 200.0, positionSampledAt = Date()
    var ordinaryPlayAttempts = 0, acceptedEndEvents = 0, freshLoads: [Double?] = []
    func startEngineIfNeeded() {}
    func persistSession() {}
    func deactivateAudioSessionIfIdle() {}
    func syncEngineQueueNext() {}
    func recordSourceFailure(_ id: String) {}
    func routePartyCommand(_ command: Command) -> Bool { false }
    func loadCurrent(_ index: Int, startAt: Double?, refreshAutoplay: Bool = true, freshResolution: Bool = false) {
        precondition(index == playingIndex && !refreshAutoplay && freshResolution)
        deferredNetworkRecovery = nil
        freshLoads.append(startAt)
        loadedSourcePath = nil
        loadingGeneration = playGeneration
        state = .buffering
        lastError = nil
    }
}

@main struct Verify {
    static func offlineFailure() -> PlaybackController {
        NetworkQuality.shared.connected = false
        let c = PlaybackController()
        precondition(c.recoverInterruptedStream(source: c.loadedSourcePath!, explanation: "offline"))
        return c
    }

    static func main() {
        var failures = 0
        func check(_ ok: Bool, _ description: String) {
            print("\(ok ? "PASS" : "FAIL") \(description)")
            if !ok { failures += 1 }
        }
        let held = PlaybackController()
        held.historyVideoID = "song"
        held.duration = .infinity
        held.holdAfterLoad = true
        held.finishLoadedTransport(held: true, restoredStream: false)
        held.reportPlaybackStartIfNeeded()
        check(held.state == .paused && !held.holdAfterLoad && held.presenceUpdates == 0
              && PlaybackTrackerBridge.shared.starts.isEmpty && QueueBuilderBridge.shared.played.isEmpty
              && ScrobbleBridge.shared.durations.isEmpty, "a prepared paused track reports no playback")
        held.beginLoadedResume()
        held.handleTrackEnded(.natural, source: "")
        check(held.isPlaying && held.pendingStartGeneration == held.playGeneration && held.acceptedEndEvents == 0,
              "resume intent ignores stale EOF during session activation")
        held.reportPlaybackStartIfNeeded()
        held.reportPlaybackStartIfNeeded()
        check(held.presenceUpdates == 1 && PlaybackTrackerBridge.shared.starts == ["song"]
              && QueueBuilderBridge.shared.played == ["song"] && ScrobbleBridge.shared.durations == [0],
              "first successful resume announces once with a safe unknown duration")
        held.pausePlayback()
        held.beginLoadedResume()
        let cancelledIntent = held.resumeGeneration
        held.pausePlayback()
        held.reportPlaybackStartIfNeeded()
        check(cancelledIntent != held.resumeGeneration && held.presenceUpdates == 1,
              "cancelling ordinary resume cannot announce playback")
        held.beginLoadedResume()
        check(held.pendingStartGeneration == held.playGeneration && held.presenceUpdates == 1,
              "ordinary resume waits for successful audio activation")
        check(!held.canCompleteLoadedResume(intent: cancelledIntent, selection: held.playGeneration)
              && held.canCompleteLoadedResume(intent: held.resumeGeneration, selection: held.playGeneration),
              "only the latest resume may prepare output for the same track")
        held.reportPlaybackStartIfNeeded()
        held.reportPlaybackStartIfNeeded()
        check(held.pendingStartGeneration == nil && held.presenceUpdates == 2 &&
              PlaybackTrackerBridge.shared.starts == ["song"] && QueueBuilderBridge.shared.played == ["song"]
              && ScrobbleBridge.shared.durations == [0],
              "ordinary resume restores presence without duplicate history or scrobbles")
        let ended = PlaybackController()
        ended.state = .stopped
        ended.engineLoadedId = nil
        ended.handleTrackEnded(.natural, source: "")
        check(ended.acceptedEndEvents == 0, "duplicate EOF cannot restart a completed session")
        let sleeping = PlaybackController()
        sleeping.sleepAfterTrack = true
        sleeping.dolbyRenderer = OutputStubs()
        sleeping.pauseAtSleepBoundary()
        check(sleeping.state == .paused && sleeping.position == 0 && !sleeping.sleepAfterTrack &&
              sleeping.engineLoadedId == nil && sleeping.dolbyRenderer == nil && sleeping.playGeneration == 3,
              "after-song sleep leaves the selected row ready to reopen rather than resuming EOF")
        held.scrobbleSent = true
        held.finishLoadedTransport(held: false, restoredStream: true)
        check(held.scrobbleSent && PlaybackTrackerBridge.shared.starts == ["song"],
              "stream recovery preserves the listening session")
        held.finishLoadedTransport(held: true, restoredStream: false)
        held.playGeneration += 1
        held.state = .playing
        held.reportPlaybackStartIfNeeded()
        check(PlaybackTrackerBridge.shared.starts == ["song"], "superseded held load cannot publish a stale start")
        held.duration = 213.5
        held.finishLoadedTransport(held: false, restoredStream: false)
        check(ScrobbleBridge.shared.durations == [0, 213], "ordinary load reports a valid duration")

        let preparing = PlaybackController()
        preparing.state = .buffering
        preparing.loadingGeneration = preparing.playGeneration
        preparing.position = 43
        preparing.recoveringEntryID = "song"
        preparing.pausePlayback(releaseAudioSession: true)
        check(preparing.restoredStart?.0 == "song" && preparing.restoredStart?.1 == 43
              && preparing.recoveryNeedsFreshResolution, "interruption preserves the pending recovery target")
        let unbounded = PlaybackController()
        unbounded.duration = 0
        unbounded.seek(to: .greatestFiniteMagnitude)
        check(unbounded.position == 23 && unbounded.engine.seeks.isEmpty,
              "an unknown track length cannot allow an unrepresentable seek")
        for connected in [true, false] {
            NetworkQuality.shared.connected = connected
            let c = PlaybackController()
            c.smartMixInProgress = true
            c.playbackPosition = 198
            c.engine.sourceErrors = [Failure(source: c.loadedSourcePath!)]
            c.pollStreamRecovery()
            if connected {
                check(c.freshLoads == [197.75], "mix failure retries at incoming position even near the end")
            } else {
                check(c.freshLoads.isEmpty && c.hasDeferredNetworkRecovery, "offline mix failure waits for network")
                NetworkQuality.shared.connected = true
                c.pollStreamRecovery()
                check(c.freshLoads == [198] && c.recoveringEntryID == "song", "network return reloads same mix position and session")
            }
        }
        let exhausted = PlaybackController()
        exhausted.streamRecovery.select("song", resetAttempts: true)
        for _ in 0..<2 { _ = exhausted.streamRecovery.claimRetry(position: 23, duration: 200) }
        NetworkQuality.shared.connected = false
        _ = exhausted.recoverInterruptedStream(source: exhausted.loadedSourcePath!, explanation: "offline")
        NetworkQuality.shared.connected = true
        exhausted.pollStreamRecovery()
        check(exhausted.freshLoads.isEmpty && exhausted.state == .paused && exhausted.restoredStart?.1 == 23,
              "reconnecting cannot refill an exhausted retry budget")
        for networkFirst in [true, false] {
            let c = offlineFailure()
            c.handleTrackEnded(.natural, source: c.loadedSourcePath!)
            check(c.acceptedEndEvents == 0, "outgoing EOF cannot finish a track awaiting recovery")
            c.togglePlayPause()
            c.seek(to: 47)
            check(c.engine.seeks.isEmpty, "paused seek does not touch the interrupted source")
            if networkFirst {
                NetworkQuality.shared.connected = true
                c.pollStreamRecovery()
                check(c.state == .paused && c.freshLoads.isEmpty && c.deferredNetworkRecovery != nil,
                      "network return preserves the paused recovery")
            }
            check(c.canResumePartyTrack, "a shared Play can resume a paused network wait")
            if c.canResumePartyTrack { c.togglePlayPause() }
            if !networkFirst {
                check(c.state == .buffering && c.freshLoads.isEmpty, "shared Play waits for connectivity")
                NetworkQuality.shared.connected = true
                c.pollStreamRecovery()
            }
            c.pollStreamRecovery()
            check(c.freshLoads == [47] && c.ordinaryPlayAttempts == 0,
                  "exactly one fresh load uses the last shared seek (network first: \(networkFirst))")
            c.handleTrackEnded(.natural, source: "")
            check(c.acceptedEndEvents == 0, "a late source-less EOF cannot finish the replacement being loaded")
            c.loadedSourcePath = "/cache/replacement"
            c.handleTrackEnded(.natural, source: "/cache/replacement")
            check(c.acceptedEndEvents == 1, "a known replacement voice passes the pending-load guard")
            c.loadingGeneration = nil
            c.state = .playing
            c.handleTrackEnded(.natural, source: "")
            check(c.acceptedEndEvents == 2, "legacy EOF is accepted once the replacement has loaded")
        }
        let c = offlineFailure()
        c.pausePlayback(releaseAudioSession: true)
        c.wasInterrupted = true
        NetworkQuality.shared.connected = true
        c.pollStreamRecovery()
        check(!c.canResumePartyTrack && c.freshLoads.isEmpty, "an audio interruption keeps the output silent")
        c.wasInterrupted = false
        c.togglePlayPause()
        check(c.freshLoads == [23], "explicit resume after interruption recovers at the original position")

        let left = offlineFailure()
        left.togglePlayPause()
        left.pausePlayback(releaseAudioSession: true, cancelPendingLoad: true)
        NetworkQuality.shared.connected = true
        left.pollStreamRecovery()
        check(left.deferredNetworkRecovery == nil && left.freshLoads.isEmpty && left.engineLoadedId == nil,
              "leaving the party while paused retires the failed source")

        let newer = offlineFailure()
        newer.playGeneration += 1
        NetworkQuality.shared.connected = true
        newer.pollStreamRecovery()
        check(newer.freshLoads.isEmpty && newer.deferredNetworkRecovery == nil, "a newer selection discards an old recovery")

        let uninterrupted = offlineFailure()
        NetworkQuality.shared.connected = true
        uninterrupted.pollStreamRecovery()
        check(uninterrupted.freshLoads == [23], "connectivity resumes an unpaused stream at its saved position")

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            defer { try? FileManager.default.removeItem(at: directory) }
            let file = directory.appendingPathComponent("partial").path
            try Data().write(to: URL(fileURLWithPath: file + ".grow"))
            let partial = PlaybackController()
            NetworkQuality.shared.connected = false
            partial.loadedSourcePath = file
            _ = partial.recoverInterruptedStream(source: file, explanation: "offline")
            check(FileManager.default.fileExists(atPath: file + ".playback-cancelled"),
                  "an interrupted growing reader releases the mixer before stop or reload")
        } catch {
            check(false, "could not prepare a growing reader fixture: \(error)")
        }
        if failures != 0 { exit(1) }
    }
}
