import Foundation

let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
defer { try? FileManager.default.removeItem(at: directory) }
let files = FileManager.default
try files.createDirectory(at: directory, withIntermediateDirectories: true)
func run(_ number: Int) -> URL {
    directory.appendingPathComponent("160000000\(number).000000-\(UUID().uuidString).log")
}
let saved = (0..<6).map(run)
for (index, file) in saved.enumerated() {
    try Data("RUN START earlier-\(index)\n2025-02-01T12:00:00Z media=oldSongPrivateID was here\n".utf8).write(to: file)
}
let unrelated = directory.appendingPathComponent("keep.log")
try Data("unrelated-content".utf8).write(to: unrelated)
let linked = run(7)
try files.createSymbolicLink(at: linked, withDestinationURL: unrelated)
let folder = run(8)
try files.createDirectory(at: folder, withIntermediateDirectories: false)
let log = PlaybackDebugLog(capacity: 2, directory: directory)
let firstID = "song-private-101"
log.record("prepared", about: firstID)
log.record("next", about: firstID + "-another")
let firstReport = try log.saveReport(snapshot: "X-Goog-Api-Key: testPrivateKey\nX-Tidal-Token: testPrivateKey")
defer { try? files.removeItem(at: firstReport) }
let initialText = try String(contentsOf: firstReport, encoding: .utf8)
let initialFiles = try files.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
let currentLog = initialFiles.first { !saved.contains($0) && $0 != folder && $0 != linked && $0 != unrelated }!
let persisted = try String(contentsOf: currentLog, encoding: .utf8)
precondition(!persisted.contains(firstID) && !log.dump().contains(firstID))
let matches = log.messages(about: [firstID, ""])
precondition(matches.count == 1 && matches[0].contains("prepared") && !matches[0].contains(firstID))
precondition(!initialText.contains(firstID) && !initialText.contains("oldSongPrivateID") && !initialText.contains("testPrivateKey"))
let permissions = try files.attributesOfItem(atPath: firstReport.path)[.posixPermissions] as? NSNumber
precondition(permissions.map { $0.intValue & 0o077 == 0 } == true)
print("PASS diagnostic storage, copy and legacy exports omit private media IDs and API keys")
log.record("stage one\nstage two")
precondition(log.dump().contains("stage one stage two"))
log.record("HTTPs://fixture.invalid/path?value=sampleValue wss://fixture.invalid/sampleValue")
log.record(#"{"password":"private sampleValue","apiKey":"sampleValue"}"#)
let exported = try log.saveReport(snapshot: "sp_dc=sampleValue /Users/sampleValue/Music")
defer { try? FileManager.default.removeItem(at: exported) }
let text = try String(contentsOf: exported, encoding: .utf8)
precondition(!text.contains("sampleValue") && !text.contains("fixture.invalid"))
precondition(text.contains("stage one stage two") && !log.dump().contains("stage one"))
print("PASS diagnostic events and exported snapshot redact private fields and keep bounded single-line history")
precondition(!text.contains("unrelated-content") && !text.contains("earlier-1") && text.contains("earlier-2"))
precondition(text.components(separatedBy: "interrupted; no clean-exit marker").count == 5)
print("PASS retain only four previous regular runs and never export unrelated content")
let oversized = run(9)
try Data(repeating: 65, count: 2 * 1024 * 1024 + 1).write(to: oversized)
for _ in 0..<70 { log.record(String(repeating: "音", count: 11_000)) }
log.record("最終レコード")
let compacted = try log.saveReport(snapshot: "")
defer { try? files.removeItem(at: compacted) }
let compactText = try String(contentsOf: compacted, encoding: .utf8)
precondition(compactText.contains("EVENT HISTORY COMPACTED") && compactText.contains("最終レコード"))
precondition(!compactText.contains("AAAAA") && compactText.utf8.count < 2 * 1024 * 1024)
print("PASS compaction keeps complete UTF-8 events and omits oversized reports")
log.clearHistory()
precondition(log.messages(about: [firstID]).isEmpty && log.dump().isEmpty)
for url in [folder, unrelated, linked] { precondition(files.fileExists(atPath: url.path)) }
precondition(!files.fileExists(atPath: saved[4].path))
print("PASS clear leaves directories, symbolic links and unrelated files untouched")
