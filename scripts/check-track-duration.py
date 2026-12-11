#!/usr/bin/env python3
"""Verify catalogue, saved row and playlist import durations with no network or Apple SDK."""
from pathlib import Path
import subprocess
import tempfile

source = Path(__file__).resolve().parents[1] / "AppleApp/Sources/PlaybackSession"
with tempfile.TemporaryDirectory(prefix="bitchord-durations-") as temp:
    scratch = Path(temp)
    importer = (source / "PlaylistFileImport.swift").read_text(encoding="utf-8")
    # The asynchronous catalogue search is independent of file parsing.
    importer = importer[:importer.index("    /// Match a small")] + importer[importer.index("    private static func durationText"):]
    store = (source / "ImportedPlaylistStore.swift").read_text(encoding="utf-8")
    model = store[store.index("struct ImportedPlaylistTrack:"):store.index("struct ImportedPlaylist:")]
    (scratch / "Import.swift").write_text(importer + "\n" + model, encoding="utf-8")
    (scratch / "main.swift").write_text(r'''
import Foundation

var count = 0
func check(_ ok: Bool, _ label: String) {
    guard ok else { print("FAIL \(label)"); exit(1) }
    count += 1
}
for invalid in ["3::12", "bogus:3:12", "1:99:02", "1:60", "2:-1", "1e1:10", "2:NaN", "2:inf",
                "9:1:2:3", ":12", "2:", "1.1:00", "9999999999999999999999:59"] {
    check(QueueEntry.seconds(fromDurationText: invalid) == nil, "reject malformed catalogue duration \(invalid)")
    check(TrackMatch.seconds(of: invalid) == nil, "matcher ignores invalid duration \(invalid)")
}
check(QueueEntry.seconds(fromDurationText: "1:03:05.125") == 3785.125, "fractional seconds survive hours")
check(QueueEntry.seconds(fromDurationText: "75:01") == 4501, "long minute-only representation")
check(QueueEntry.seconds(fromDurationText: " 3 : 12 ") == 192, "spaced catalogue time")
check(TrackMatch.seconds(of: "1:03:05.750") == 3786, "matching uses rounded whole seconds")
check(TrackMatch.seconds(of: "0:00") == nil, "zero remains unknown for matching")
let limit = Double(Int32.max)
check(QueueEntry.seconds(fromDurationText: QueueEntry.formatDuration(limit)) == limit, "largest bridge-safe duration")
check(QueueEntry.seconds(fromDurationText: "596523:14:08") == nil, "reject overflow of signed bridge seconds")
check(QueueEntry.formatDuration(3599.6) == "1:00:00", "round across the hour")
for invalid in [Double.infinity, -Double.infinity, Double.nan, -1, limit + 1] {
    check(QueueEntry.formatDuration(invalid) == "—", "unknown display for invalid seconds")
    check(QueueEntry.playbackSeconds(invalid) == 0, "unusable decoder clock is unknown")
}
for valid: Double in [0, 0.125, 3601.5, limit] {
    check(QueueEntry.playbackSeconds(valid) == valid, "preserve supported decoder clock")
}
let csv = "Title,Artist,Duration\r\nA,B,180550\r\nC,D,1:03:05.125\r\nE,F,inf\r\nG,H,2::30\r\nI,J,1e20\r\n"
let draft = try PlaylistFileImport.parse(data: Data(csv.utf8), filename: "list.csv")
check(draft.rows.map(\.durationText) == ["3:01", "1:03:05.125", nil, nil, nil],
      "CSV rows survive missing or malformed lengths and valid milliseconds are rounded for display")
for (index, expected) in [181.0, 3785.125, 0.0, 0.0, 0.0].enumerated() {
    var row = draft.rows[index]
    row.matchedVideoId = "song"
    let entry = try JSONDecoder().decode(QueueEntry.self, from: JSONEncoder().encode(row.importedTrack.queueEntry!))
    check(entry.durationSeconds == expected && (entry.durationMilliseconds ?? 0) == Int64(expected * 1000),
          "restored imported row is safe for party and download millisecond conversion")
}
let old = QueueEntry.youtube(videoId: "legacy", title: "A", artist: "B", durationText: "9:inf")
check(old.durationMilliseconds == nil, "older saved rows with invalid metadata remain usable")
let precise = QueueEntry.youtube(videoId: "fraction", title: "A", artist: "B", durationText: "1:04.002")
check(precise.durationMilliseconds == 64002, "millisecond conversion rounds floating-point clock fractions")
let tsv = "Title\tArtist\tDuration\r\n\"First\r\nSecond\"\tArtist\t2:12\r\n"
let tabbed = try PlaylistFileImport.parse(data: Data(tsv.utf8), filename: "tracks.txt")
check(tabbed.rows.count == 1 && tabbed.rows[0].title == "First\r\nSecond" && tabbed.rows[0].durationText == "2:12",
      "Windows TSV detection and newlines inside a quoted title")
let legacy = "Title,Artist,Duration\rFirst\u{2028}Second,B,1:00\rThird,D,3:00\nFourth,F,4:00"
let lines = try PlaylistFileImport.parse(data: Data(legacy.utf8), filename: "list.csv")
check(lines.rows.map(\.title) == ["First\u{2028}Second", "Third", "Fourth"],
      "CR and LF rows remain distinct and Unicode separators inside fields survive")
print("PASS \(count) catalogue, import, matching and restored-duration checks")
''', encoding="utf-8")
    binary = scratch / "checks"
    subprocess.run(["swiftc", str(source / "QueueEntry.swift"), str(source / "TrackMatch.swift"),
                    str(scratch / "Import.swift"), str(scratch / "main.swift"), "-o", str(binary)], check=True)
    subprocess.run([str(binary)], check=True)
