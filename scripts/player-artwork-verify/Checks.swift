import Foundation

enum PlaybackState { case playing, paused, stopped, buffering }
enum RepeatMode { case one, all, off }
struct TrackInfoRec {
    var source: String
    var durationSeconds = 100.0
    var title = "song"
    var artist = "artist"
    var codec = "Opus"
    var kbps = 128
}
struct Renderer { var nerd = 0 }
struct Engine { func nerdStats() -> Int { 0 } }
struct Refresh { func invalidate() {} }
struct Recovery { func select(_ id: String, resetAttempts: Bool) {} }
enum QualityUpgrade {
    static var refused: String?
    static func isRacing(_ id: String) -> Bool { false }
    static func forcedStream(_ id: String) -> String? { id }
    static func refuseUpgrades(_ id: String) { refused = id }
}
enum Origin { case substitute }
struct DebugLog { func record(_ message: String, about id: String) {} }
struct PlaybackTrackerBridge {
    static let shared = Self()
    func onTrackChanged(positionSeconds: Int64) {}
    func onPlaying(videoId: String) {}
}
struct QueueBuilderBridge {
    static let shared = Self()
    func rememberPlayed(videoId: String) {}
}
enum LocalArtwork {
    static func reference(path: String) -> String { "bitchord-local-artwork://" + path }
    static func isReference(_ url: String) -> Bool { url.hasPrefix("bitchord-local-artwork:") }
}
enum SharedArtwork {
    static let maximumPixels = 1200
    static func sized(_ url: String, _ size: Int) -> String? { url }
    static func pixelHint(_ url: String) -> Int? { url.hasSuffix("/preview") ? 88 : nil }
}
struct WebDavBridge {
    static let shared = Self()
    func playbackHeaders(fileUrl: String) -> [String: String] { [:] }
}
@MainActor final class NetworkQuality {
    static let shared = NetworkQuality()
    var pathChanges = 0
    var connected = true
}
struct ListeningStore {
    static let shared = Self()
    struct Track { var art: String? }
    func trackMetadata() -> [String: Track] {
        ["selected-video": Track(art: "https://example.test/unmei"),
         "local-row": Track(art: "https://example.test/other")]
    }
}
actor OfflineArtworkStore {
    static func pixels(_ data: Data) -> Int? { data == Data("preview".utf8) ? 88 : 1200 }
    static func pixels(_ data: Data, matchingCrop url: String?) -> Int? { pixels(data) }
    func satisfies(_ data: Data, url: String, headers: [String:String], minimumPixels: Int) -> Bool {
        (Self.pixels(data) ?? 0) >= minimumPixels
    }
    func cachedData(url: String, headers: [String:String]) -> Data? { nil }
    static let shared = OfflineArtworkStore()
    var waiting: Set<String> = []
    var blocked: Set<String> = []
    var continuations: [String: [CheckedContinuation<Void, Never>]] = [:]
    var reads: [String: Int] = [:]
    func block(_ path: String) { blocked.insert(path) }
    func release(_ path: String) {
        blocked.remove(path)
        for continuation in continuations.removeValue(forKey: path) ?? [] { continuation.resume() }
    }
    static func key(url: String, headers: [String: String]) -> String { "v2-" + url }
    static func legacyKey(url: String, headers: [String: String]) -> String { url }
    func data(audioPath: String, matchingKey: String? = nil) async -> Data? {
        reads[audioPath, default: 0] += 1
        if blocked.contains(audioPath) {
            waiting.insert(audioPath)
            await withCheckedContinuation { continuations[audioPath, default: []].append($0) }
        }
        if audioPath == "/cache/unmei" || audioPath == "/cache/offline" {
            return matchingKey == "https://example.test/" + URL(fileURLWithPath: audioPath).lastPathComponent ? Data("You & AI".utf8) : nil
        }
        if audioPath == "/cache/preview" { return Data("preview".utf8) }
        return audioPath.hasSuffix("missing") ? nil : Data(audioPath.utf8)
    }
}
actor ArtworkRequests {
    static let shared = ArtworkRequests()
    var count = 0
    func data(url: String, headers: [String: String], minimumPixels: Int = 0, retryAfterNetworkChange: Bool = false) async -> Data? {
        count += 1
        if url.hasSuffix("/legacy") { return await OfflineArtworkStore.shared.data(audioPath: "/cache/legacy") }
        if url.hasSuffix("/preview"), minimumPixels == 1200 { return Data("large preview".utf8) }
        return ["https://example.test/unmei","https://example.test/offline"].contains(url) ? Data("Unmei Sagashi".utf8) : nil
    }
}
// Only the MediaPlayer framework is substituted for the legacy lock screen.
let MPMediaItemPropertyTitle = "title", MPMediaItemPropertyArtist = "artist", MPMediaItemPropertyArtwork = "art"
let MPMediaItemPropertyPlaybackDuration = "duration", MPNowPlayingInfoPropertyPlaybackRate = "rate"
let MPNowPlayingInfoPropertyMediaType = "type", MPNowPlayingInfoPropertyElapsedPlaybackTime = "time"
enum MPNowPlayingInfoMediaType: Int { case audio }
func nowPlayingConfiguredSpeed() -> Float { 1 }
@MainActor final class MPNowPlayingInfoCenter {
    enum State { case paused, playing, stopped }
    var playbackState = State.stopped
    var nowPlayingInfo: [String: Any]?
    static let shared = MPNowPlayingInfoCenter()
    static func `default`() -> MPNowPlayingInfoCenter { shared }
}
@MainActor final class LegacyPlayer {
    var metadataKey: String?, artwork: Data?, artworkURL: String?
    var pendingArtwork: (url: String, task: Task<Void, Never>)?
    func artworkFromBytes(_ data: Data?) -> Data? {
        if let data { artwork = data }
        return data
    }
}
actor StreamFileCache {
    static let shared = StreamFileCache()
    var remembered: [String: QueueEntry] = [:]
    struct Manifest { let entry: QueueEntry? }
    func metadata(at path: String) -> Manifest? {
        guard path == "/cache/unmei" else { return nil }
        return Manifest(entry: .youtube(videoId: "unmei", title: "fixture", artist: "fixture",
            thumbnailUrl: "https://example.test/unmei"))
    }
    func remember(_ entry: QueueEntry, allowNetwork: Bool = true) { remembered[entry.id] = entry }
}
struct Asset { var managed = true; var path: String; var entry: QueueEntry }
struct DownloadStore {
    static let shared = Self()
    func selectedYouTubeVideoId(for path: String) -> String? {
        switch path {
        case "/downloads/selected": return "selected-video"
        case "/downloads/uncatalogued": return "video-without-metadata"
        default: return nil
        }
    }
    func asset(for entry: QueueEntry) -> Asset? {
        guard entry.id == "unmei" else { return nil }
        return Asset(path: "/cache/substitute", entry: .youtube(videoId: "foreign", title: "", artist: "",
            thumbnailUrl: "https://example.test/foreign"))
    }
}
enum OfflineArtwork { static func preserve(_ entry: QueueEntry, audioPath: String, allowNetwork: Bool = true) async {} }
@MainActor final class NowPlaying {
    var artwork: Data?
    var playing: Bool?
    func update(id: String, title: String, artist: String, duration: Double, artworkData: Data?,
                thumbnailUrl: String?, isPlaying: Bool, position: Double? = nil) { artwork = artworkData; playing = isPlaying }
    func stop() {}
}
final class WidgetPublisher {
    var playing: Bool?
    var title: String?
    var next: Bool?
    func publish(entry: QueueEntry?, isPlaying: Bool, canNext: Bool, canPrevious: Bool) {
        playing = isPlaying
        title = entry?.title
        next = canNext
    }
}
@MainActor final class PlaybackController {
    var queue: [QueueEntry] = []
    var playingIndex = 0
    var current: QueueEntry?
    var nextEntry: QueueEntry? { nextPlayableIndex(after: playingIndex).map { queue[$0] } }
    var repeatMode = RepeatMode.off
    var sourceEntryIDsByPath: [String: String] = [:]
    var sourceHeadersByPath: [String: [String: String]] = [:]
    var loadedSourcePath: String?
    var loadedSourceHeaders: [String: String] = [:]
    var engineLoadedId: String?
    var playGeneration: UInt64 = 1
    var pendingStartGeneration: UInt64?
    var loadingGeneration: UInt64?
    var deferredNetworkRecovery: (generation: UInt64, id: String)?
    var lyricsNeedsDurationRefresh = false
    var lastError: String?
    var resolvedOrigin: [String: Origin] = [:]
    var playbackContextEntries: [QueueEntry] = []
    var debugLog = DebugLog()
    func publishSmartWindow() {}
    var handoffGeneration: UInt64 = 0
    var artworkRefreshTask: Task<Void, Never>?
    var pendingArtworkRetry: (id: String, path: String, selection: UInt64, networkGeneration: Int)?
    var autoplayRefresh = Refresh()
    var streamRecovery = Recovery()
    var historyVideoID: String?
    var duration = 100.0
    var position = 90.0
    var dolbyRenderer: Renderer?
    var engine = Engine()
    var nerd: Int?
    func adoptSourceQuality(_ info: TrackInfoRec, for entryID: String) {}
    var racingLossless = false
    var scrobbleArmed = false
    var scrobbleSent = false
    var nowPlaying = NowPlaying()
    var widgetPublisher = WidgetPublisher()
    var state = PlaybackState.playing
    var isPlaying: Bool { state == .playing }
    var interruptedSource: String?
    var recoveryPosition: Double?
    func rememberFailedOutgoingSource() -> String? { interruptedSource }
    func recoverInterruptedStream(source: String, explanation: String, handoffPosition: Double) -> Bool {
        guard loadedSourcePath == source else { return false }
        recoveryPosition = handoffPosition
        return true
    }
    func stopAfterFailedRecovery(source: String, confirmedStreamFailure: Bool, at position: Double) -> Bool { false }
    var canPlayNext = true
    var canPlayPrevious = true
    var failedSources = PlaybackFailureHistory()
    func youtubeVideoID(for entry: QueueEntry) -> String? { entry.id }
    func fetchLyrics(for entry: QueueEntry) {}
    func fetchCanvas(for entry: QueueEntry) {}
    func publishPresence() {}
    func beginSmartMixIfNeeded() {}
    func lookForBetterCopy(_ entry: QueueEntry, codec: String, kbps: Int) {}
    func persistSession() {}
    func scheduleSequencing() {}
    func maybeAutoplay(lowWaterRefill: Bool) {}
}

@main struct Checks {
    @MainActor static func main() async {
        var failures = 0
        func check(_ name: String, _ ok: Bool) {
            print("\(ok ? "PASS" : "FAIL"): \(name)")
            if !ok { failures += 1 }
        }
        func settle(_ condition: () -> Bool) async {
            for _ in 0..<200 where !condition() { try? await Task.sleep(nanoseconds: 1_000_000) }
        }
        let c = PlaybackController()
        c.queue = ["a", "b", "c", "d", "e", "missing"].map {
            QueueEntry.youtube(videoId: $0, title: $0, artist: "artist", thumbnailUrl: "https://example.test/\($0)")
        }
        c.current = c.queue[0]
        c.current?.artworkData = Data("/cache/a".utf8)
        c.loadedSourcePath = "/cache/a"
        c.engineLoadedId = "a"
        c.handleState(.stopped)
        c.handleState(.paused)
        check("unidentified stop and pause callbacks cannot stop a new selection", c.isPlaying)
        c.state = .paused
        c.handleState(.playing)
        check("a delayed play callback cannot undo a pause", c.state == .paused)
        c.state = .stopped
        c.engineLoadedId = nil
        c.handleDuration(150)
        c.handleState(.playing)
        check("a retired voice cannot revive a stopped session or replace its duration",
              c.state == .stopped && c.duration == 100)
        c.engineLoadedId = "a"
        c.state = .playing
        c.handleDuration(150)
        check("duration updates still reach the active voice", c.duration == 150)
        c.resolvedOrigin["a"] = .substitute
        c.handleError("next voice failed")
        c.recordSourceFailure("a", reason: .preparation)
        check("unrelated engine and preparation errors leave the playing upgrade eligible",
              QualityUpgrade.refused == nil)
        c.recordSourceFailure("a")
        check("a confirmed failure of the upgraded voice refuses further swaps", QualityUpgrade.refused == "a")
        c.interruptedSource = c.loadedSourcePath
        c.sourceEntryIDsByPath["/cache/b"] = "b"
        c.handleHandoff(TrackInfoRec(source: "/cache/b"))
        check("a failed outgoing stream keeps its artwork and recovery position",
              c.playingIndex == 0 && c.recoveryPosition == 90 && c.current?.artworkData == Data("/cache/a".utf8)
              && c.sourceEntryIDsByPath["/cache/b"] == nil)
        c.interruptedSource = nil
        for id in ["b", "c", "d", "e", "missing"] { c.sourceEntryIDsByPath["/cache/" + id] = id }
        c.handleHandoff(TrackInfoRec(source: "/cache/b"))
        check("the widget moves to B before any artwork arrives",
              c.widgetPublisher.title == "b" && c.widgetPublisher.playing == true)
        c.canPlayNext = false
        c.syncEngineQueueNext()
        check("a queue edit updates widget controls without changing transport state", c.widgetPublisher.next == false)
        c.canPlayNext = true
        await settle { c.current?.artworkData != nil }
        check("handoff adopts B's cover instead of A's saved cover", c.current?.artworkData == Data("/cache/b".utf8))
        check("lock-screen metadata receives the same incoming cover", c.nowPlaying.artwork == Data("/cache/b".utf8))
        check("audible playback is reflected in the widget and lock screen",
              c.nowPlaying.playing == true && c.widgetPublisher.playing == true)
        let rememberedB = await StreamFileCache.shared.remembered["b"]
        check("cache cannot associate A's image with B", rememberedB?.id == "b" && rememberedB?.thumbnailUrl == "https://example.test/b" && rememberedB?.artworkData == nil)
        c.pendingStartGeneration = c.playGeneration
        c.handleHandoff(TrackInfoRec(source: "/cache/c"))
        check("a delayed handoff cannot replace the track during activation",
              c.current?.id == "b" && c.sourceEntryIDsByPath["/cache/c"] == "c")
        c.pendingStartGeneration = nil
        c.handleHandoff(TrackInfoRec(source: "/cache/c"))
        c.pendingStartGeneration = c.playGeneration
        await settle { c.current?.artworkData != nil }
        check("a second automatic advance also uses its own cover", c.current?.artworkData == Data("/cache/c".utf8))
        check("artwork during tentative resume cannot advertise playback",
              c.nowPlaying.playing == false && c.widgetPublisher.playing == false)
        c.pendingStartGeneration = nil
        await OfflineArtworkStore.shared.block("/cache/d")
        c.handleHandoff(TrackInfoRec(source: "/cache/d"))
        for _ in 0..<200 {
            if await OfflineArtworkStore.shared.waiting.contains("/cache/d") { break }
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
        c.handleHandoff(TrackInfoRec(source: "/cache/e"))
        await settle { c.current?.artworkData != nil }
        await OfflineArtworkStore.shared.release("/cache/d")
        try? await Task.sleep(nanoseconds: 5_000_000)
        check("a late earlier artwork result cannot replace E", c.current?.artworkData == Data("/cache/e".utf8))
        c.handleHandoff(TrackInfoRec(source: "/cache/missing"))
        await settle { c.loadedSourcePath == "/cache/missing" }
        try? await Task.sleep(nanoseconds: 5_000_000)
        check("a missing cover leaves no previous-track bytes", c.current?.artworkData == nil && c.nowPlaying.artwork == nil)
        let fetches = await ArtworkRequests.shared.count
        check("cached track transitions do not request network artwork", fetches == 1)
        c.current = c.queue[0]
        c.current?.artworkData = nil
        c.loadedSourcePath = "/cache/old-copy"
        await OfflineArtworkStore.shared.block("/cache/old-copy")
        c.refreshArtwork(c.current!, sourcePath: "/cache/old-copy")
        for _ in 0..<200 {
            if await OfflineArtworkStore.shared.waiting.contains("/cache/old-copy") { break }
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
        c.playGeneration += 1
        c.loadedSourcePath = "/cache/new-copy"
        c.refreshArtwork(c.current!, sourcePath: "/cache/new-copy")
        await settle { c.current?.artworkData != nil }
        await OfflineArtworkStore.shared.release("/cache/old-copy")
        try? await Task.sleep(nanoseconds: 5_000_000)
        check("reselecting the same track cannot revive an older artwork request",
              c.current?.artworkData == Data("/cache/new-copy".utf8))

        // A repeat lap invalidates the handoff generation while a cover is still loading.
        // The replacement must complete, and another lap must not discard a ready local cover.
        let repeated = PlaybackController()
        repeated.queue = [QueueEntry.youtube(videoId: "loop", title: "loop", artist: "artist",
            thumbnailUrl: LocalArtwork.reference(path: "/cache/loop"))]
        repeated.current = repeated.queue[0]
        repeated.engineLoadedId = "loop"
        repeated.loadedSourcePath = "/cache/loop"
        repeated.repeatMode = .one
        await OfflineArtworkStore.shared.block("/cache/loop")
        repeated.refreshArtwork(repeated.current!, sourcePath: "/cache/loop")
        for _ in 0..<200 {
            if await OfflineArtworkStore.shared.waiting.contains("/cache/loop") { break }
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
        check("repeat test reaches a blocked cover read", await OfflineArtworkStore.shared.waiting.contains("/cache/loop"))
        let oldRepeatTask = repeated.artworkRefreshTask
        repeated.sourceEntryIDsByPath["/cache/loop"] = "loop"
        repeated.handleHandoff(TrackInfoRec(source: "/cache/loop"))
        let middleRepeatTask = repeated.artworkRefreshTask
        repeated.sourceEntryIDsByPath["/cache/loop"] = "loop"
        repeated.handleHandoff(TrackInfoRec(source: "/cache/loop"))
        await OfflineArtworkStore.shared.release("/cache/loop")
        await oldRepeatTask?.value
        await middleRepeatTask?.value
        await repeated.artworkRefreshTask?.value
        check("delayed cover survives consecutive repeat-one handoffs",
              repeated.current?.artworkData == Data("/cache/loop".utf8))
        check("repeat-one publishes the recovered cover to metadata",
              repeated.nowPlaying.artwork == Data("/cache/loop".utf8))
        let readsBefore = await OfflineArtworkStore.shared.reads["/cache/loop", default: 0]
        let fetchesBefore = await ArtworkRequests.shared.count
        repeated.sourceEntryIDsByPath["/cache/loop"] = "loop"
        repeated.handleHandoff(TrackInfoRec(source: "/cache/loop"))
        await repeated.artworkRefreshTask?.value
        check("ready local cover survives another repeat without a queue copy",
              repeated.current?.artworkData == Data("/cache/loop".utf8)
              && repeated.nowPlaying.artwork == Data("/cache/loop".utf8))
        let readsAfter = await OfflineArtworkStore.shared.reads["/cache/loop", default: 0]
        let fetchesAfter = await ArtworkRequests.shared.count
        check("ready repeat cover does not start another disk or network read",
              readsBefore == readsAfter && fetchesBefore == fetchesAfter)

        // Consecutive duplicate IDs may still resolve to different files.
        let duplicate = PlaybackController()
        let item = QueueEntry.youtube(videoId: "duplicate", title: "duplicate", artist: "artist",
            thumbnailUrl: "https://example.test/duplicate")
        duplicate.queue = [item, item]
        duplicate.queue[0].artworkData = Data("/cache/duplicate-old".utf8)
        duplicate.current = item
        duplicate.current?.artworkData = Data("/cache/duplicate-old".utf8)
        duplicate.engineLoadedId = item.id
        duplicate.loadedSourcePath = "/cache/duplicate-old"
        duplicate.sourceEntryIDsByPath["/cache/duplicate-new"] = item.id
        duplicate.handleHandoff(TrackInfoRec(source: "/cache/duplicate-new"))
        await duplicate.artworkRefreshTask?.value
        check("same-ID handoff to another source loads that source's cover",
              duplicate.playingIndex == 1 && duplicate.current?.artworkData == Data("/cache/duplicate-new".utf8))
        check("duplicate-ID artwork updates the active queue occurrence",
              duplicate.queue[1].artworkData == Data("/cache/duplicate-new".utf8))
        check("duplicate-ID artwork leaves the earlier queue occurrence untouched",
              duplicate.queue[0].artworkData == Data("/cache/duplicate-old".utf8))
        // Old builds saved foreign pixels under the correct catalogue URL.
        let repair = PlaybackController()
        var unmei = QueueEntry.youtube(videoId: "unmei", title: "Unmei Sagashi", artist: "artist",
            thumbnailUrl: LocalArtwork.reference(path: "/cache/unmei"))
        // Legacy queue with a local reference only: recover the manifest URL at playback.
        unmei.publicArtworkURL = unmei.thumbnailUrl // Older saved row copied the local URL into both fields.
        unmei.artworkData = Data("You & AI".utf8)
        repair.queue = [unmei]
        repair.current = unmei
        repair.loadedSourcePath = "/cache/unmei"
        repair.refreshArtwork(unmei, sourcePath: "/cache/unmei")
        await repair.artworkRefreshTask?.value
        check("legacy cover with the right URL is replaced from the catalogue",
              repair.current?.artworkData == Data("Unmei Sagashi".utf8)
              && repair.queue[0].artworkData == repair.current?.artworkData
              && repair.nowPlaying.artwork == repair.current?.artworkData)
        check("legacy restore rehydrates both active and queued catalogue URL",
              repair.current?.publicArtworkURL == "https://example.test/unmei" && repair.queue[0].publicArtworkURL == repair.current?.publicArtworkURL)
        NetworkQuality.shared.connected = false
        let offline = QueueEntry.youtube(videoId: "offline", title: "Offline", artist: "artist",
            thumbnailUrl: "https://example.test/offline")
        repair.queue = [offline]
        repair.current = offline
        repair.loadedSourcePath = "/cache/offline"
        repair.refreshArtwork(offline, sourcePath: "/cache/offline")
        await repair.artworkRefreshTask?.value
        let written = await StreamFileCache.shared.remembered["offline"]
        check("an offline legacy cover remains display-only until it can be repaired",
              repair.current?.artworkData == Data("You & AI".utf8) && written == nil
              && repair.queue[0].artworkData == nil)
        repair.repeatMode = .one
        repair.engineLoadedId = offline.id
        repair.sourceEntryIDsByPath["/cache/offline"] = offline.id
        repair.handleHandoff(TrackInfoRec(source: "/cache/offline"))
        let beforeRecovery = await ArtworkRequests.shared.count
        repair.retryArtworkAfterNetworkChange()
        check("offline repeat does not request artwork", await ArtworkRequests.shared.count == beforeRecovery)
        NetworkQuality.shared.connected = true
        NetworkQuality.shared.pathChanges += 1
        repair.retryArtworkAfterNetworkChange()
        repair.retryArtworkAfterNetworkChange()
        await repair.artworkRefreshTask?.value
        check("connection recovery on repeat replaces the provisional image",
              repair.current?.artworkData == Data("Unmei Sagashi".utf8) && repair.nowPlaying.artwork == repair.current?.artworkData)
        NetworkQuality.shared.pathChanges += 1
        repair.retryArtworkAfterNetworkChange()
        check("verified artwork incurs only one recovery lookup", await ArtworkRequests.shared.count == beforeRecovery + 1)

        let preview = QueueEntry.youtube(videoId: "preview", title: "Preview", artist: "artist",
            thumbnailUrl: "https://example.test/preview")
        NetworkQuality.shared.connected = false
        let beforePreview = await ArtworkRequests.shared.count
        repair.queue = [preview]
        repair.current = preview
        repair.loadedSourcePath = "/cache/preview"
        repair.refreshArtwork(preview, sourcePath: "/cache/preview")
        await repair.artworkRefreshTask?.value
        check("saved low-resolution preview stays available offline", repair.current?.artworkData == Data("preview".utf8))
        check("offline preview needs no network fetch", await ArtworkRequests.shared.count == beforePreview)
        NetworkQuality.shared.connected = true
        NetworkQuality.shared.pathChanges += 1
        repair.retryArtworkAfterNetworkChange()
        await repair.artworkRefreshTask?.value
        check("reconnect upgrades a verified small cover on the current track",
              repair.current?.artworkData == Data("large preview".utf8) && repair.queue[0].artworkData == repair.current?.artworkData)
        NetworkQuality.shared.pathChanges += 1
        repair.retryArtworkAfterNetworkChange()
        check("recovered full-size artwork does not trigger another request", await ArtworkRequests.shared.count == beforePreview + 1)

        for path in ["/downloads/selected", "/downloads/unmatched", "/downloads/uncatalogued"] {
            let local = QueueEntry(id: "local-row", title: "Saved song", artist: "", source: path,
                                   thumbnailUrl: LocalArtwork.reference(path: path), isLocal: true)
            repair.queue = [local]
            repair.current = local
            repair.loadedSourcePath = path
            repair.refreshArtwork(local, sourcePath: path)
            await repair.artworkRefreshTask?.value
            let expectedURL = path == "/downloads/selected" ? "https://example.test/unmei" : nil
            check("saved cover uses only the matched video's metadata for \(path)",
                  repair.current?.publicArtworkURL == expectedURL && repair.queue[0].publicArtworkURL == expectedURL)
        }
        let legacy = LegacyPlayer()
        let embedded = Data("embedded".utf8)
        for stop in [false, true] {
            legacy.stop()
            await OfflineArtworkStore.shared.block("/cache/legacy")
            legacy.update(id: "same", title: "Song", artist: "Fixture", duration: 120,
                          artworkData: nil, thumbnailUrl: "https://example.test/legacy", isPlaying: true)
            let pending = legacy.pendingArtwork?.task
            if stop {
                legacy.stop()
            } else {
                legacy.update(id: "same", title: "Song", artist: "Fixture", duration: 120,
                              artworkData: embedded, thumbnailUrl: "https://example.test/legacy", isPlaying: true)
            }
            await OfflineArtworkStore.shared.release("/cache/legacy")
            await pending?.value
            let result = MPNowPlayingInfoCenter.default().nowPlayingInfo
            check(stop ? "stopped lock screen ignores late artwork" : "delayed thumbnail cannot replace the embedded cover",
                  pending?.isCancelled == true && (stop ? result == nil : (result?["art"] as? Data) == embedded))
        }
        if failures > 0 { exit(1) }
    }
}
