// Offline bridge test. Run from the repository root with:
// swiftc -swift-version 5 -parse-as-library -module-name BitChordShared \
//   AppleApp/Sources/PlaybackSession/LyricsTranslator.swift \
//   scripts/lyrics-verify/TranslatorChecks.swift -o /tmp/lyrics-translator
// /tmp/lyrics-translator
import Foundation

// Model only the generated Kotlin interfaces used by LyricsTranslator.
enum LyricAlignment { case start, end }
struct KotlinLong {
    var value: Int64
    var int64Value: Int64 { value }
}
struct LyricWordDto {
    let startMs: Int64, endMs: Int64, text: String
}
final class LyricLineDto {
    let timeMs: Int64, text: String, words: [LyricWordDto]
    let sungUntilMs: KotlinLong?, background: LyricLineDto?, alignment: LyricAlignment

    init(timeMs: Int64, text: String, words: [LyricWordDto] = [], sungUntilMs: KotlinLong? = nil,
         background: LyricLineDto? = nil, alignment: LyricAlignment = .start) {
        self.timeMs = timeMs
        self.text = text
        self.words = words
        self.sungUntilMs = sungUntilMs
        self.background = background
        self.alignment = alignment
    }
}

protocol TranslationCallback {
    func onResult(status: String, document: String, sourceLanguage: String, fromCache: Bool)
}

@MainActor final class LyricsBridge {
    static let shared = LyricsBridge()
    var callbacks: [TranslationCallback] = []
    func languagesJson() -> String { "{}" }
    func translate(trackId: String, linesJson: String, targetLanguageTag: String, callback: TranslationCallback) {
        precondition(linesJson.contains(#""alignment":"End""#))
        callbacks.append(callback)
    }
    func romanize(trackId: String, linesJson: String, targetLanguageTag: String, callback: TranslationCallback) {
        callbacks.append(callback)
    }
}

@main enum TranslatorChecks {
    @MainActor static func main() async {
        var calls = 0
        let translator = LyricsTranslator()
        let target = LyricsTranslator.Language(code: "ja", name: "a", romanizable: false)
        let inputs = [LyricLineDto(timeMs: 12, text: "a", alignment: .end), LyricLineDto(timeMs: 24, text: "b")]
        let document = """
        {"lines":[{"timeMs":12,"text":"x","alignment":"End","background":{"timeMs":13,"text":"w"}},
                  {"timeMs":24,"text":"y","words":[{"startMs":25,"endMs":100,"text":"z"}]}]}
        """
        func begin() {
            translator.run(mode: .translate, target: target, trackId: "k", lines: inputs) { _ in calls += 1 }
        }
        func finish(_ index: Int, _ body: String) {
            LyricsBridge.shared.callbacks[index].onResult(
                status: "translated", document: body, sourceLanguage: "en", fromCache: false
            )
        }
        func settle() async {
            let deadline = ContinuousClock.now + .seconds(5)
            while translator.outcome == .working && ContinuousClock.now < deadline {
                await Task.yield()
            }
            precondition(translator.outcome != .working)
        }
        // Only a new request may write state after a track change.
        begin()
        translator.reset()
        finish(0, document)
        await Task.yield()
        precondition(translator.outcome == .idle && translator.translatedLines == nil && calls == 0)

        begin()
        begin()
        finish(2, document)
        finish(1, "{}")
        await settle()
        precondition(calls == 1 && translator.outcome == .done(language: "en", fromCache: false))
        precondition(translator.translatedLines?.count == 2 && translator.translatedLines?[0].alignment == .end)
        precondition(translator.translatedLines?[0].background?.text == "w")
        precondition(translator.translatedLines?[1].words.first?.endMs == 100)
        begin()
        finish(3, #"{"lines":[]}"#)
        await settle()
        precondition(translator.outcome == .unavailable && calls == 2 && translator.translatedLines == nil)
        print("PASS: stale translation, Kotlin defaults, duet alignment, background and malformed response")
    }
}
