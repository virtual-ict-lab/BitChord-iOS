import Foundation

struct TrackInfoRec {
    var source: String, codec: String
    var sampleRate: UInt32, bitDepth: UInt32, kbps: UInt32
}
struct Row { var id: String }
enum State { case stopped, buffering, playing, paused }
final class Player {
    var current: Row?, playingSourceQuality: PlayingSourceQuality?
    var engineLoadedId: String?, loadedSourcePath: String?, playbackSourceName: String?
    var state = State.stopped, racingLossless = false
}
struct Layout {
    var controller: Player, locale: Locale, hideSongStatus = false
}
extension Locale {
    func appCatalogString(_ key: String) -> String {
        ["Lossless": "ロスレス", "Cached audio": "キャッシュ音源", "Audio quality unavailable": "音質情報なし"][key] ?? key
    }
}

var passes = 0
func check(_ condition: Bool, _ message: String) {
    precondition(condition, message)
    passes += 1
}
let p = Player()
var layout = Layout(controller: p, locale: Locale(identifier: "ja_JP"))
let a = TrackInfoRec(source: "/one", codec: "Opus", sampleRate: 48000, bitDepth: 32, kbps: 129)
p.state = .playing; p.current = Row(id: "a"); p.engineLoadedId = "a"; p.loadedSourcePath = a.source
p.playbackSourceName = "Cached audio"; p.adoptSourceQuality(a, for: "a")
check(layout.songStatusLine == "Opus · ≈129 kbps · 48 kHz · キャッシュ音源", "lossy source omits decoded PCM depth and shows source rate")
p.state = .paused
check(p.currentSourceQuality != nil, "a paused loaded song retains its confirmed quality")
p.current = Row(id: "b"); p.state = .buffering
check(layout.songStatusLine == "キャッシュ音源", "new queue selection cannot inherit previous codec")
p.engineLoadedId = "b"; p.loadedSourcePath = "/two"; p.state = .playing
let b = TrackInfoRec(source: "/two", codec: "FLAC", sampleRate: 44100, bitDepth: 24, kbps: 0)
p.adoptSourceQuality(b, for: "b")
check(layout.songStatusLine == "FLAC (ロスレス) · 24-bit · 44.1 kHz · キャッシュ音源", "accepted lossless file, native precision and fractional rate")
p.adoptSourceQuality(TrackInfoRec(source: "/two", codec: "FLAC", sampleRate: 44100, bitDepth: 24, kbps: 921), for: "b")
check(layout.songStatusLine?.contains("24-bit · 44.1 kHz · ≈921 kbps") == true, "lossless source bitrate appears when known")
p.loadedSourcePath = "/next-version"
check(p.currentSourceQuality == nil, "a changed version of the same song must be confirmed separately")
p.adoptSourceQuality(TrackInfoRec(source: "/next-version", codec: "EAC3-JOC", sampleRate: 48000, bitDepth: 0, kbps: 768), for: "b")
check(layout.songStatusLine?.hasPrefix("E-AC-3 · ≈768 kbps · 48 kHz") == true, "Apple renderer identifies the accepted codec without inferring Atmos")
p.adoptSourceQuality(TrackInfoRec(source: "/next-version", codec: "Unknown", sampleRate: 0, bitDepth: 0, kbps: 0), for: "b")
check(layout.songStatusLine == "音質情報なし · キャッシュ音源", "absent metadata does not become a quality tier")
layout.hideSongStatus = true
check(layout.songStatusLine == nil, "existing hide status preference")
p.state = .stopped
check(p.currentSourceQuality == nil, "stopped engine exposes no prior source quality")
for value: Double in [.infinity, -.infinity, .nan, -1, 1e30] {
    check(PlayingSourceQuality.wholeMeasurement(value) == 0, "unusable AV metadata must not trap")
}
check(PlayingSourceQuality.wholeMeasurement(44100) == 44100, "valid AV sample rate")
for value in [-1, Int.max] { check(PlayingSourceQuality.advertisedBitrate(value) == 0, "invalid provider bitrate is unknown") }
check(PlayingSourceQuality.advertisedBitrate(256) == 256, "valid provider bitrate")
print("PASS \(passes) playback quality, provenance and metadata conversion checks")
