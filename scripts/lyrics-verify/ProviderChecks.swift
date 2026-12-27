// Offline test of the production PlaybackController extension. Run separately:
// swiftc -swift-version 5 -parse-as-library -module-name BitChordShared \
//   AppleApp/Sources/PlaybackSession/PlaybackController+Lyrics.swift \
//   scripts/lyrics-verify/ProviderChecks.swift -o /tmp/lyrics-providers
// /tmp/lyrics-providers
import Foundation

struct LyricLineDto {
    let text: String
    var isGap = false
    var words: [String] = []
}
struct QueueEntry {
    var id = "q", title = "t", artist = "a", albumName = "c", videoId = "d", source = ""
    var isLocal = true
    var durationSeconds = Double.infinity
}
struct PlatformSettings {
    static let shared = PlatformSettings()
    func getBoolean(key: String, default value: Bool) -> Bool { true }
}
struct LyricsSourceOption {
    let name: String, label: String
    static let all = [Self(name: "AA", label: "a"), Self(name: "BB", label: "b")]
}
enum LyricsSourceState {
    case fetching, found, notFetched
    init(_ state: Self) { self = state }
}
struct AttributedLyricsAdapter {
    let handler: (String, String, [LyricLineDto]) -> Void
}
struct SourceStateAdapter {
    let handler: (String, String, LyricsSourceState, [LyricLineDto]?) -> Void
}
@MainActor final class LyricsBridge {
    static let shared = LyricsBridge()
    var durationMs: Int64 = -1
    var winner: AttributedLyricsAdapter!
    var state: SourceStateAdapter!
    func fetchWithSourceStates(title: String, artist: String, durationMs: Int64, album: String?, videoId: String?,
                               localPath: String?, callback: AttributedLyricsAdapter, onSourceState: SourceStateAdapter) {
        self.durationMs = durationMs
        winner = callback
        state = onSourceState
    }
}
protocol LyricsChoiceStore {
    func remember(_ source: String, for id: String)
    func choice(for id: String) -> String?
}
struct UbiquitousLyricsChoiceStore: LyricsChoiceStore {
    func remember(_ source: String, for id: String) {}
    func choice(for id: String) -> String? { nil }
}
final class LyricsTranslator {
    var resets = 0
    func reset() { resets += 1 }
}
struct Engine {
    func decodeRegionWithHeaders(source: String, startSeconds: Double, durationSeconds: Double, mono: Bool,
                                 headers: [String: String]) -> LyricsAudioAligner.Region? { nil }
}
@MainActor enum LyricsAudioAligner {
    struct Region { let samples: [Float], sampleRate: Double, startSeconds: Double }
    typealias Decode = @Sendable (Double, Double) -> Region?
    static var pending: [String: CheckedContinuation<Void, Never>] = [:]
    static var finished = Set<String>()
    static func align(lines: [LyricLineDto], durationSeconds: Double, decode: Decode,
                      onUpdate: ([LyricLineDto]) -> Void) async -> Bool {
        let key = lines[0].text
        precondition(pending[key] == nil, "alignment restarted for an already selected lyric")
        await withCheckedContinuation { pending[key] = $0 }
        // Simulate non-interruptible work that still responds after cancellation.
        onUpdate([LyricLineDto(text: key + "+")])
        finished.insert(key)
        return true
    }
}
@MainActor final class PlaybackController {
    var current: QueueEntry? = QueueEntry()
    var lyricsAlignmentTask: Task<Void, Never>?
    var lyricsAligning = false, lyricsAlignedLocally = false, lyricsNeedsDurationRefresh = false
    var attemptedLyrics = false, lyricsLoading = false
    let lyricsTranslator = LyricsTranslator()
    var lyricsRequestGeneration: UInt64 = 0
    var lyrics: [LyricLineDto] = []
    var lyricsSourceLabel: String?
    var lyricsProviderStates: [String: LyricsSourceState] = [:]
    var lyricsProviderResults: [String: [LyricLineDto]] = [:]
    var lyricsProviderChoice: String?
    var duration = 0.0
    var loadedSourcePath: String? = "/fixture"
    let engine = Engine()
    let loadedSourceHeaders = [String: String]()
}

@main @MainActor enum ProviderChecks {
    static func waitUntil(_ ready: () -> Bool) async {
        let deadline = ContinuousClock.now + .seconds(5)
        while !ready() && ContinuousClock.now < deadline { await Task.yield() }
        precondition(ready())
    }

    static func main() async {
        let controller = PlaybackController()
        let bridge = LyricsBridge.shared
        controller.fetchLyrics(for: controller.current!)
        precondition(bridge.durationMs == 0 && controller.lyricsNeedsDurationRefresh)
        let first = [LyricLineDto(text: "x")]
        let second = [LyricLineDto(text: "y")]
        let states = bridge.state!
        let winner = bridge.winner!
        states.handler("AA", "a", .found, first)
        states.handler("BB", "b", .fetching, nil)
        await waitUntil { controller.lyricsProviderStates.count == 2 }
        controller.duration = 2.5009
        controller.selectLyricsProvider(named: "AA")
        await waitUntil { LyricsAudioAligner.pending["x"] != nil }
        precondition(controller.lyricsProviderStates["BB"] == .fetching)

        winner.handler("BB", "b", second)
        states.handler("BB", "b", .found, second)
        await waitUntil { controller.lyricsProviderStates["BB"] == .found }
        precondition(controller.lyricsSourceLabel == "a" && controller.lyrics.first?.text == "x")
        precondition(controller.lyricsTranslator.resets == 2)
        controller.selectLyricsProvider(named: "BB")
        await waitUntil { LyricsAudioAligner.pending["y"] != nil }
        LyricsAudioAligner.pending.removeValue(forKey: "x")!.resume()
        await waitUntil { LyricsAudioAligner.finished.contains("x") }
        precondition(controller.lyricsSourceLabel == "b" && controller.lyrics.first?.text == "y")
        precondition(controller.lyricsAligning && !controller.lyricsAlignedLocally)
        LyricsAudioAligner.pending.removeValue(forKey: "y")!.resume()
        await waitUntil { !controller.lyricsAligning }
        precondition(controller.lyrics.first?.text == "y+" && controller.lyricsAlignedLocally)

        // A new lookup for the same ID still invalidates all older callbacks.
        controller.fetchLyrics(for: controller.current!)
        precondition(bridge.durationMs == 2500)
        states.handler("AA", "a", .found, first)
        winner.handler("AA", "a", first)
        bridge.state.handler("BB", "b", .fetching, nil)
        await waitUntil { controller.lyricsProviderStates["BB"] == .fetching }
        precondition(controller.lyricsProviderResults.isEmpty && controller.lyrics.isEmpty)
        print("PASS: late provider choices, cancelled alignment, stale lookup and duration")
    }
}
