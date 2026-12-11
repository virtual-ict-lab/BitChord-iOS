import Foundation

enum PartyConnection { case connecting, live }
final class PartyMembership {}
struct PartyTrack {
    var videoId: String
    var durationMs: NSNumber? = 10_000
}
struct PartyMember { var memberId = "host" }
struct PartyPlayback {
    var track: PartyTrack? = PartyTrack(videoId: "first")
    var seq: Int64 = 1
    var queueSeq: Int64 = 0
    var queueIndex: Int32 = 0
    var queueLength: Int32 = 2
    var isPlaying = true
    var positionMs: Int64 = 0
    var effectivePositionMs: Int64 = 0
    var updatedBy: String? = "host"
}
struct PartyQueue {
    var seq: Int64 = 0
    var items: [PartyTrack] = []
}
struct PartyState {
    var inParty = true
    var connection = PartyConnection.live
    var isHost = true
    var you: PartyMember? = PartyMember()
    var canControl = true
    var clockSynced = true
    var playback = PartyPlayback()
    var queue = PartyQueue()
    var pauseHadQueuedSuccessor = false
}
@MainActor final class PartySession {
    var current = PartyState()
    func correctedPosition(playback: PartyPlayback, localNowMs: Int64) -> Int64 { playback.effectivePositionMs }
}
@MainActor final class PartyCoordinator {
    static let shared = PartyCoordinator()
    var membership: PartyMembership? = PartyMembership()
    var switchingRooms = false
    let session = PartySession()
    var outbox: [String] = []
    @discardableResult func next() -> Bool { outbox.append("next"); return true }
    @discardableResult func pause() -> Bool { outbox.append("pause"); return true }
    func restartTrack() -> Bool { outbox.append("restart"); return true }
    func pauseAt(positionMs: Int64) -> Bool { outbox.append("pause:\(positionMs)"); return true }
    @discardableResult func play() -> Bool { outbox.append("play"); return true }
    func previous() -> Bool { outbox.append("previous"); return true }
    func seek(positionMs: Int64) -> Bool { outbox.append("seek:\(positionMs)"); return true }
    @discardableResult
    func queueAdd(tracks: [PartyTrack], playNext: Bool) -> Bool {
        outbox.append("add:" + tracks.map(\.videoId).joined(separator: ","))
        return true
    }
    @discardableResult
    func setTrack(track: PartyTrack, positionMs: Int64, queueIndex: Int32) -> Bool {
        outbox.append("start:\(queueIndex):\(track.videoId)")
        return true
    }

    func report(positionMs: Int64, isPlaying: Bool) {}
}
final class PartyOutgoingJson {
    static let shared = PartyOutgoingJson()
    func setTrack(track: PartyTrack, positionMs: Int64, queueIndex: Int32) -> String { "track:\(queueIndex):\(track.videoId)" }
    func setQueue(items: [PartyTrack], queueIndex: Int32) -> String { "queue" }
}
@MainActor enum PartySocket {
    static var readyConnection: UUID? = UUID()
    static var nowMs: Int64 = 0
    static func localNowMs() -> Int64 { nowMs }
    static func reconnectIfCurrent(_ connection: UUID) {
        if readyConnection == connection { readyConnection = nil }
    }
    static func sendSelection(_ frames: [String], connection: UUID) async -> Bool {
        PartyCoordinator.shared.outbox += frames
        return true
    }
}

class PartyDriftJudgeDecision {}
final class PartyDriftJudgeDecisionSeek: PartyDriftJudgeDecision { var seekToMs: Int64 = 0 }
final class PartyDriftJudge {
    static var ticks = 0
    func reset() {}
    func onTick(partyPositionMs: Int64, localPositionMs: Int64, localIsPlaying: Bool,
                partyIsPlaying: Bool, nowMs: Int64) -> PartyDriftJudgeDecision {
        Self.ticks += 1
        return PartyDriftJudgeDecision()
    }
}
struct QueueEntry {
    var videoId: String?
    static func asPartyTrack(_ track: PartyTrack) -> QueueEntry { QueueEntry(videoId: track.videoId) }
    func asPartyTrack(videoId: String) -> PartyTrack { PartyTrack(videoId: videoId) }
}
@MainActor final class PlatformSettings {
    static let shared = PlatformSettings()
    var speed: Float = 1.5
    var skipSilence = true
    func getFloat(key: String, default fallback: Float) -> Float { speed }
    func getBoolean(key: String, default fallback: Bool) -> Bool { skipSilence }
}
struct PlaybackRegions {
    let audibleStartSeconds: Double
    let audibleEndSeconds: Double?
    let excluded: [Double]
}
final class TestEngine {
    var speed: Float = 1.5
    var skipsSilence = true
    var regions: [String: PlaybackRegions] = [:]
    func setPlaybackSpeed(speed: Float) throws { self.speed = speed }
    func setSkipSilence(enabled: Bool) throws { skipsSilence = enabled }
    func setPlaybackRegions(source: String, regions: PlaybackRegions) throws { self.regions[source] = regions }
}
final class TestNowPlaying {
    func updateRate(_ rate: Double, position: Double) {}
}
final class TestDolbyRenderer {
    var rate: Float = 1
    func play() {}
}
@MainActor final class PlaybackController {
    func discardLiveSearch() {}
    static let backRestartsAfter = 10.0
    var isPlaying = false
    var isBuffering = false
    var canResumePartyTrack = false
    var partyLoadFailed = false
    var partyOutputResumeFailed = false
    var wasInterrupted = false
    var partyLoadTarget: ((QueueEntry) -> PartySync.LoadTarget?)?
    var current: QueueEntry?
    var queue: [QueueEntry] = []
    var playingIndex = 0
    var partyLoadMembership: PartyMembership?
    var playGeneration: UInt64 = 0
    var loadingGeneration: UInt64?
    var deferredNetworkRecovery: Int?
    var cancelledPartyLoads = 0
    var position = 0.0
    var duration = 10.0
    let engine = TestEngine()
    let nowPlaying = TestNowPlaying()
    var dolbyRenderer: TestDolbyRenderer?
    var playbackRate = 1.5
    var playbackPosition: Double { position }
    var positionSampledAt = Date()
    var partyPlaybackActive: Bool { PartyCoordinator.shared.membership != nil }
    var regionTasks: [String: Task<Void, Never>] = [:]
    var preparedRegionSources = Set<String>()
    var regionEdgesBySource: [String: (start: Double, end: Double?)] = [:]
    var regionRefreshes = 0
    func refreshPlaybackRegions() { regionRefreshes += 1 }
    var loads: [String] = []
    var warmedPartyTracks: [String] = []
    var holdPartyWarmup = false
    var cancelledWarmups: [String] = []
    func warmPartyTrackURL(_ videoID: String) async {
        warmedPartyTracks.append(videoID)
        guard holdPartyWarmup else { return }
        do { try await Task.sleep(for: .seconds(60)) }
        catch { cancelledWarmups.append(videoID) }
    }
    var seeks: [Double] = []
    var outputFailuresToSimulate = 0
    var outputResumeAttempts = 0
    func play(_ entries: [QueueEntry], at index: Int, startAt: Double) {
        queue = entries
        current = entries[index]
        playGeneration += 1
        loadingGeneration = playGeneration
        partyLoadMembership = PartyCoordinator.shared.membership
        position = startAt
        loads.append(current?.videoId ?? "")
    }
    func loadCurrent(_ index: Int, startAt: Double, refreshAutoplay: Bool, freshResolution: Bool) {
        loads.append("retry")
    }
    func togglePlayPause() {
        if partyOutputResumeFailed {
            outputResumeAttempts += 1
            if outputFailuresToSimulate > 0 {
                outputFailuresToSimulate -= 1
                return
            }
        }
        partyOutputResumeFailed = false
        isPlaying.toggle()
    }
    func seek(to time: Double) { position = time; seeks.append(time) }
    func youtubeVideoID(for entry: QueueEntry) -> String? { entry.videoId }
    func withLocalIntentSuppressed(_ body: () -> Void) { body() }
    func pauseForBackground() { isPlaying = false }
    func pausePlayback(releaseAudioSession: Bool, cancelPendingLoad: Bool) {
        if cancelPendingLoad { cancelledPartyLoads += 1 }
        loadingGeneration = nil
        deferredNetworkRecovery = nil
        isBuffering = false
        isPlaying = false
    }
    func publishPresence() {}
}
@MainActor final class NetworkQuality {
    static let shared = NetworkQuality()
    var connected = true
    var pathChanges = 0
}
final class ToastCenter {
    enum Kind { case info, failure }
    private(set) var messages: [String] = []
    func show(_ text: String, kind: Kind) { messages.append(text) }
}
