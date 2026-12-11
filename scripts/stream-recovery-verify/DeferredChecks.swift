import Foundation

enum State { case playing, paused, buffering, stopped }
enum TrackEndReason { case natural, error }
enum RepeatMode { case off, one }
enum Command { case toggle, seek(Double) }
struct Entry { let id = "song", source = "yt:song" }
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
    var sourceErrors: [Failure] = []
    func drainSourceErrors() -> [Failure] { defer { sourceErrors.removeAll() }; return sourceErrors }
    struct Output { let bufferedFrames: UInt64 = 0 }
    func outputHealth() -> Output { Output() }
}
struct OutputStubs {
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
struct PlaybackTrackerBridge {
    static let shared = Self()
    func onTrackChanged(positionSeconds: Int64) {}
    func onPlaying(videoId: String) {}
}
enum HeadphoneRouting { static let shared = OutputStubs() }
extension OutputStubs { func releaseWhenIdle() async {} }

final class PlaybackController {
    struct SearchFixture { var waitingAtNaturalEnd: Bool }
    var liveSearchQueue: SearchFixture?
    func toggleWaitingLiveSearch() -> Bool { false }
    static let backRestartsAfter = 3.0
    let engine = Engine(), nowPlaying = OutputStubs(), debugLog = OutputStubs()
    let loadBackgroundTime = OutputStubs(), loadSubmissionGate = OutputStubs()
    var dolbyRenderer: OutputStubs?
    var state: State = .playing, repeatMode: RepeatMode = .off
    var isPlaying: Bool { state == .playing }
    var current: Entry? = Entry(), queue = [Entry()], playingIndex = 0
    var engineLoadedId: String? = "song", loadedSourcePath: String? = "https://example.invalid/song"
    var historyVideoID: String?, lastError: String?, recoveringEntryID: String?
    var playGeneration: UInt64 = 2, resumeGeneration: UInt64 = 0, loadingGeneration: UInt64?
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
                check(c.freshLoads == [198], "network return reloads same mix position")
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
