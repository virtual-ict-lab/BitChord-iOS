import Foundation

// The command uses SwiftUI's remove-at-offsets collection extension on Apple.
extension Array {
    mutating func remove(atOffsets offsets: IndexSet) {
        for index in offsets.reversed() { remove(at: index) }
    }
}

enum QualityUpgrade { static func forget(_ id: String) {} }
struct InnertubeParser {
    static let shared = Self()
    func artistFromSubtitle(subtitle: String) -> String { subtitle }
}
enum PageSession { static func generation() -> Int64 { 1 } }
final class NetworkQuality {
    static let shared = NetworkQuality()
    var metered = false, connected = true, maxKbps: Int32 = 192
}
struct DownloadStore {
    static let shared = Self()
    func waitUntilReady() async {}
    func isDownloaded(_ entry: QueueEntry) -> Bool { entry.id == "saved" }
}
struct NowPlaying {
    func updateRate(_ rate: Double, position: Double) {}
    func stop() {}
}
enum PartyCommand { case select([QueueEntry], index: Int), enqueue([QueueEntry], playNext: Bool) }
typealias PlaybackState = PlaybackController.TestState
final class PlaybackController {
    var current: QueueEntry?, playGeneration: UInt64 = 0, allowsSpeculativePlaybackWork = true
    var failedSources = PlaybackFailureHistory()
    static var lookups: [String] = []
    static var onLookup: (() -> Void)?
    static func warmStreamURL(videoId: String, maxKbps: Int) async {
        precondition(maxKbps == 192)
        lookups.append(videoId)
        onLookup?()
    }
    enum TestState { case stopped, playing, paused, buffering }
    var state: TestState = .stopped { didSet { if state == .stopped { liveSearchQueue = nil } } }
    var liveSearchQueue: LiveSearchQueue?, playbackContextID: String?
    var autoplayRefresh = AutoplayRefreshState()
    var repeatAllStash = [QueueEntry](), repeatAllStashSeed: String?
    var playbackContextEntries = [QueueEntry](), contextWindowEntries = [QueueEntry]()
    var contextWindowCursor = 0, contextWindowBaseIndex = 0, contextWindowGeneration = 0, playbackContextRevision = 0
    var contextContinuationTask: Task<Void, Never>?, playbackContextContinuation: String?
    var queue: [QueueEntry] = [], playingIndex = 0, queueEditRevision = 0, radioRequests = 0
    var partyPlaybackActive = false, shuffleEnabled = false, playingFromPlaylistRow = false
    var engineLoadedId: String?
    var position = 0.0, nowPlaying = NowPlaying(), automaticLoads: [String] = []
    func routePartyCommand(_ command: PartyCommand) -> Bool { partyPlaybackActive }
    func persistSession() {}
    func syncEngineQueueNext() {}
    func maybeAutoplay(force: Bool) { radioRequests += 1 }
    func nextPlayableIndex(after index: Int, allowWrap: Bool) -> Int? { queue.indices.contains(index + 1) ? index + 1 : nil }
    var holdEngineLoad = false
    func deactivateAudioSessionIfIdle() {}
    func pausePlayback() { state = .paused }
}

var checks = 0
func check(_ condition: Bool, _ description: String) {
    precondition(condition, description)
    checks += 1
}
func song(_ id: String, radio: Bool = false) -> QueueEntry {
    .youtube(videoId: id, title: id, artist: "", fromAutoplay: radio)
}
let player = PlaybackController()
let duplicate = PlaybackController()
let repeated = [song("same"), song("same")]
duplicate.play(repeated, at: 0)
duplicate.current = duplicate.queue[0]
duplicate.play(repeated, at: 1)
check(duplicate.playingIndex == 1, "selecting a duplicate advances to its actual queue occurrence")
duplicate.current = duplicate.queue[1]
var live = repeated
live[1].requiresOriginalRecording = true
duplicate.state = .buffering
duplicate.play(live, at: 1)
check(duplicate.queue[1].requiresOriginalRecording == true,
      "a request for the original performance cannot reuse a different ongoing selection")
duplicate.current = duplicate.queue[1]
live[1].source = "/fixture/same"
check(!duplicate.matchesCurrentOccurrence(live[1], order: 1),
      "an identical row ID does not permit reuse after its source changed")
duplicate.play(live, at: 1)
check(duplicate.queue[1].source == "/fixture/same", "a new source replaces the previous queue entry")
let results = try JSONDecoder().decode([SearchHitDTO].self, from: Data("""
[{"kind":"browse","browseId":"artist","title":"Artist"},
 {"kind":"track","videoId":"saavn:other","title":"Other"},
 {"kind":"top","videoId":"A","title":"A"},
 {"kind":"track","videoId":"B","title":"B"},
 {"kind":"track","videoId":"C","title":"C"}]
""".utf8))
NetworkQuality.shared.metered = true
await player.warmSearchResults(results)
NetworkQuality.shared.metered = false
player.state = .buffering
await player.warmSearchResults(results)
check(PlaybackController.lookups.isEmpty, "metered connections and active loads suppress search lookups")
player.state = .stopped
await player.warmSearchResults(results)
check(PlaybackController.lookups == ["A", "B"] && player.queue.isEmpty, "only the top two catalogue tracks warm, without starting playback")
PlaybackController.lookups = []
PlaybackController.onLookup = { player.playGeneration += 1 }
await player.warmSearchResults(results)
check(PlaybackController.lookups == ["A"], "a new selection stops additional search lookups")
PlaybackController.onLookup = nil
PlaybackController.lookups = []
let offlineAndFailed = try JSONDecoder().decode([SearchHitDTO].self, from: Data("""
[{"kind":"track","videoId":"saved","title":"Saved"},
 {"kind":"track","videoId":"failed","title":"Retry"}]
""".utf8))
player.failedSources.record("failed", inQueue: ["failed"])
await player.warmSearchResults(offlineAndFailed)
check(PlaybackController.lookups.isEmpty, "downloads and failed rows do not start speculative lookups")
let a = song("A"), b = song("B"), c = song("C"), manual = song("manual")
let token = player.playLiveSearch([a, b], at: 1, title: "Live", contextID: "smart:1")!
check(player.playingIndex == 1 && player.queue[player.playingIndex].id == b.id, "selected performance starts first")
player.playNext(manual)
player.addToQueue(song("tail"))
player.queue.append(contentsOf: [song("C", radio: true), song("radio", radio: true)])
player.appendLiveSearch([a, b, c, c, manual], token: token)
check(player.queue.map(\.id) == ["A", "B", "manual", "tail", "C", "radio"], "preserve history, Play Next and Add to Queue, promote recommendation")
check(player.queue[4].contextOrder == 2 && !player.queue[4].fromAutoplay && player.queue[2].contextOrder == nil, "new result is a list row, manual row stays manual")
player.queue.removeAll { $0.id == c.id }
player.appendLiveSearch([c], token: token)
check(!player.queue.contains(where: { $0.id == c.id }), "repeated partial result cannot resurrect a removed track")
player.state = .paused
player.appendLiveSearch([song("D")], token: token)
check(player.state == .paused && player.playingIndex == 1 && player.queue.map(\.id).contains("D"), "a result while paused changes only the upcoming queue")
player.finishLiveSearch(token: token)
check(player.liveSearchQueue == nil && player.radioRequests == 0, "finishing while paused does not start anything")
let second = player.playLiveSearch([b], at: 0, title: "Live", contextID: "smart:1")!
player.appendLiveSearch([c], token: token); player.finishLiveSearch(token: token)
check(player.queue.map(\.id) == ["B"] && player.liveSearchQueue?.token == second, "old work cannot affect a new selection of the same playlist")
player.clearUpcoming()
player.appendLiveSearch([c], token: second)
check(player.queue.count == 1 && player.liveSearchQueue == nil, "Clear cancels ownership even with no visible upcoming rows yet")
let paged = PlaybackController()
paged.queue = [b, c, manual]
paged.playingIndex = 1
paged.playbackContextEntries = [a, b, c, song("upcoming")]
paged.contextWindowEntries = paged.playbackContextEntries
paged.contextWindowBaseIndex = 1
paged.contextWindowCursor = 3
paged.playbackContextContinuation = "next-page"
paged.repeatAllStash = [song("hidden-radio", radio: true)]
paged.repeatAllStashSeed = c.id
let context = AutoplayRefreshState.Context(source: "yt:C", index: 1, playbackGeneration: 2,
                                           queueEditRevision: 3, sessionGeneration: 4)
let staleRadio = paged.autoplayRefresh.begin(context)!
check(paged.autoplayRefresh.shouldRetry(staleRadio), "a radio retry can already be scheduled when Clear is tapped")
paged.clearUpcoming()
check(paged.queue == [b, c] && paged.contextWindowEntries == [a] && paged.contextWindowCursor == 1,
      "Clear preserves the playing row and previous history without an unread context tail")
check(paged.playbackContextEntries.isEmpty && paged.playbackContextContinuation == nil && paged.contextWindowGeneration == 1,
      "a pending continuation cannot repopulate the cleared queue")
check(paged.repeatAllStash.isEmpty && paged.repeatAllStashSeed == nil && !paged.autoplayRefresh.isLatest(staleRadio),
      "turning off repeat or waking a delayed retry cannot restore cleared radio rows")
let third = player.playLiveSearch([a], at: 0, title: "Live", contextID: "smart:1")!
player.play([manual], at: 0, contextID: "other")
player.appendLiveSearch([c], token: third)
check(player.queue.map(\.id) == ["manual"] && player.playbackContextID == "other", "ordinary playback rejects late search results")
let fourth = player.playLiveSearch([a], at: 0, title: "Live", contextID: "smart:1")!
player.state = .stopped
player.appendLiveSearch([c], token: fourth)
check(player.queue.map(\.id) == ["A"] && player.state == .stopped, "a stopped queue cannot be restarted by a late result")
player.partyPlaybackActive = true; player.state = .playing
player.appendLiveSearch([c], token: fourth)
check(player.queue.map(\.id) == ["A"], "never append through shared-party playback")
check(player.playLiveSearch([b], at: 0, title: "Party", contextID: "smart:1") == nil, "party-routed selection does not grant local ownership")
player.partyPlaybackActive = false
let fifth = player.playLiveSearch([a], at: 0, title: "Live", contextID: "smart:1")!
player.shuffleEnabled = true; player.playNext(manual)
player.appendLiveSearch([b, c], token: fifth)
check(player.queue.prefix(2).map(\.id) == ["A", "manual"] && Set(player.queue.dropFirst(2).map(\.id)) == ["B", "C"], "shuffle keeps current/manual rows ahead of the new performances")
player.finishLiveSearch(token: fifth); player.finishLiveSearch(token: fifth)
check(player.liveSearchQueue == nil && player.radioRequests == 1, "search completion hands radio back once")

let eos = player.playLiveSearch([a], at: 0, title: "Live", contextID: "smart:1")!
if PlaybackEngineEventPolicy.acceptsState(.stopped, current: player.state, awaitingSelection: false,
                                          protectTransportIntent: true, liveSearchOwnsLoadedVoice: true) { player.state = .stopped }
check(player.liveSearchQueue?.token == eos && player.state == .playing, "native mixer Stopped before source-tagged EOF preserves search ownership")
check(player.waitForLiveSearchAtNaturalEnd() && player.state == .buffering, "a genuine EOS can wait for the next live discovery")
player.appendLiveSearch([b], token: eos)
check(player.automaticLoads == ["B"] && player.playingIndex == 1 && player.state == .playing, "first late hit after EOS actually starts playing")
player.appendLiveSearch([b], token: eos)
check(player.automaticLoads == ["B"], "duplicate hit after EOS never restarts a song")
check(player.waitForLiveSearchAtNaturalEnd(), "second natural end can wait")
check(player.toggleWaitingLiveSearch() && player.state == .paused, "user can pause while waiting for audio")
player.appendLiveSearch([c], token: eos); player.finishLiveSearch(token: eos)
check(player.automaticLoads == ["B"] && player.state == .paused, "arrival and search completion preserve explicit pause")
player.appendLiveSearch([song("too-late")], token: eos)
check(!player.queue.contains(where: { $0.id == "too-late" }), "finished paused search refuses additional stale results")
check(player.toggleWaitingLiveSearch() && player.automaticLoads == ["B", "C"] && player.liveSearchQueue == nil, "explicit resume advances to the queued result after the search closes")
let empty = player.playLiveSearch([a], at: 0, title: "Live", contextID: "smart:1")!
_ = player.waitForLiveSearchAtNaturalEnd(); player.finishLiveSearch(token: empty)
check(player.state == .stopped && player.liveSearchQueue == nil, "no hit on completion performs normal end-of-run cleanup")
let clear = player.playLiveSearch([a], at: 0, title: "Live", contextID: "smart:1")!
_ = player.waitForLiveSearchAtNaturalEnd(); player.clearUpcoming(); player.appendLiveSearch([b], token: clear)
check(player.state == .stopped && player.queue.map(\.id) == ["A"], "clear while waiting prevents a late restart")
let fresh = player.playLiveSearch([a], at: 0, title: "Live", contextID: "smart:1")!
_ = player.waitForLiveSearchAtNaturalEnd(); player.play([manual], at: 0, contextID: "other"); player.appendLiveSearch([b], token: fresh)
check(player.state == .playing && player.queue.map(\.id) == ["manual"] && player.automaticLoads == ["B", "C"], "switching during EOS wait cannot resume the old queue")
let emptyAfterPause = player.playLiveSearch([a], at: 0, title: "Live", contextID: "smart:1")!
_ = player.waitForLiveSearchAtNaturalEnd(); _ = player.toggleWaitingLiveSearch(); player.appendLiveSearch([b], token: emptyAfterPause)
player.finishLiveSearch(token: emptyAfterPause); player.queue.removeLast(); _ = player.toggleWaitingLiveSearch()
check(player.state == .stopped, "removing the only successor after completion cannot leave the player buffering")
let manualNext = player.playLiveSearch([a], at: 0, title: "Live", contextID: "smart:1")!
_ = player.waitForLiveSearchAtNaturalEnd(); player.playNext(manual); player.appendLiveSearch([b], token: manualNext)
check(player.automaticLoads.last == "manual" && player.queue[player.playingIndex].id == "manual", "manual play-next while waiting takes precedence over search results")

let original = [a, b, c, song("D"), song("E")].enumerated().map { i, item in var row = item; row.contextOrder = i; return row }
let finishing = PlaybackController()
let finalToken = finishing.playLiveSearch([a], at: 0, title: "Live", contextID: "smart:1")!
_ = finishing.waitForLiveSearchAtNaturalEnd()
finishing.holdEngineLoad = true
finishing.appendLiveSearch([b], token: finalToken)
finishing.finishLiveSearch(token: finalToken)
check(finishing.state == .buffering && finishing.queue[finishing.playingIndex].id == "B"
      && finishing.automaticLoads == ["B"] && finishing.liveSearchQueue == nil,
      "finishing the search immediately after its final hit keeps the successor's pending engine load")
var mixing = LiveSearchQueue(token: UUID(), contextID: "smart:1", initial: original)
let mixed = mixing.appending([song("NEW")], to: original, after: 0, beforeRadioAt: original.count, shuffle: true, draw: { _ in 0 })!
check(mixed.map(\.id) == ["A", "B", "C", "NEW", "D", "E"], "single discoveries can mix into future playlist slots without moving committed tracks")
print("PASS \(checks) live search playback and manual queue checks")
