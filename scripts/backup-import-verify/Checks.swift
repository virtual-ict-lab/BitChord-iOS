import Foundation

enum ArtistFacts { static let genresEnabled = false }

@MainActor final class WebDavStore {
    static let shared = WebDavStore()
    var url = "old"
    var username = "listener"
    var changes = 0
    func resetListing() { changes += 1 }
}

@MainActor final class AppSettings {
    static let shared = AppSettings()
    var writes = 0
    var accept = true
    func exportPrefsJson() -> String { #"{"replay_genres":"true","webdav_url":"old"}"# }
    func importPrefsJson(raw: String) -> Bool {
        guard accept else { return false }
        let fields = try! JSONSerialization.jsonObject(with: Data(raw.utf8)) as! [String: Any]
        if let url = fields["webdav_url"] as? String { WebDavStore.shared.url = url }
        writes += 1
        return true
    }
}

@main struct BackupChecks {
    @MainActor static func main() async throws {
        let files = FileManager.default
        let sandbox = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let folder = sandbox.appendingPathComponent("listening", isDirectory: true)
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: sandbox) }
        ListeningStore.persistenceDisabled = true
        ListeningStore.folderOverride = folder
        let settings = AppSettings.shared
        let old = folder.appendingPathComponent("2025-04.json")
        let keep = folder.appendingPathComponent("note.txt")
        let original = try JSONEncoder().encode(ListeningStore.StoredBucket(month: "2025-04"))
        try original.write(to: old)
        try Data("test".utf8).write(to: keep)
        func check(_ condition: Bool, _ message: String) {
            precondition(condition, message)
            print("PASS " + message)
        }
        func wrapper(_ listening: Any) -> String {
            let object: [String: Any] = ["version": 1, "app": "bitchord", "prefs": ["webdav_url": "new"], "listening": listening]
            return String(data: try! JSONSerialization.data(withJSONObject: object), encoding: .utf8)!
        }
        func month(_ value: String, tracks: [ListeningStore.Track] = []) -> Any {
            try! JSONSerialization.jsonObject(with: JSONEncoder().encode(ListeningStore.StoredBucket(month:value, tracks:tracks)))
        }
        let t = ListeningStore.Track(id: "track", title:"Title", artist:"Artist", ms:1, plays:0)
        let invalid = ["", "{", "null", "[]", "{}", #"{"prefs":1}"#, #"{"app":"other","prefs":{"a":"b"}}"#,
            #"{"version":true,"prefs":{"theme_mode":"light"}}"#,
            wrapper(["version":3, "months":[], "tracks":[:], "days":[:]]),
            wrapper(["version":2, "months":[]]),
            wrapper(["months":"damaged", "tracks":[:], "days":[:]]),
            wrapper("not history"), wrapper(["months": [month("2026-13")], "version": 2]),
            wrapper(["months": [month("2026-01"),month("2026-01")], "version": 2]),
            wrapper(["months": [month("2026-01", tracks:[t,t])], "version": 2])]
        for raw in invalid {
            check(!BitChordBackup.importText(raw), "malformed or unrecognized backup rejected")
        }
        let hugeSetting = String(repeating: "x", count: 1_048_576)
        check(!BitChordBackup.importText("{\"theme_mode\":\"\(hugeSetting)\"}"),
              "over-limit preferences do not cross the settings bridge")
        let file = sandbox.appendingPathComponent("settings.json")
        try Data(#"{"theme_mode":"light"}"#.utf8).write(to: file)
        let selectedLink = sandbox.appendingPathComponent("settings-link.json")
        try files.createSymbolicLink(at: selectedLink, withDestinationURL: file)
        check(!BitChordBackup.importFile(selectedLink), "settings importer refuses a link to a valid backup")
        let oversized = try FileHandle(forWritingTo: file)
        try oversized.truncate(atOffset: UInt64(BitChordBackup.maximumBytes + 1))
        try oversized.close()
        check(!BitChordBackup.importFile(file) && !BitChordBackup.importFile(folder),
              "over-limit files and directories are refused before restore")
        check(settings.writes == 0 && (try? Data(contentsOf: old)) == original,
              "validation leaves preferences and monthly history intact")
        let good = wrapper(["months":[month("2026-08", tracks:[t])], "version":2])
        let previous = folder.appendingPathExtension("previous")
        try files.createDirectory(at: previous, withIntermediateDirectories: false)
        let priorNote = previous.appendingPathComponent("prior.json")
        try original.write(to: priorNote)
        check(!BitChordBackup.importText(good) && settings.writes == 0 && (try? Data(contentsOf: priorNote)) == original,
              "an existing rollback directory cannot be deleted to make room for another restore")
        try files.removeItem(at: previous)
        let savedFolder = sandbox.appendingPathComponent("saved", isDirectory: true)
        try files.moveItem(at: folder, to: savedFolder)
        try files.createSymbolicLink(at: folder, withDestinationURL: savedFolder)
        check(!BitChordBackup.importText(good) && settings.writes == 0 && (try? Data(contentsOf: old)) == original,
              "restore cannot replace a linked history directory")
        try files.removeItem(at: folder)
        try files.moveItem(at: savedFolder, to: folder)
        let linkedMonth = folder.appendingPathComponent("2025-03.json")
        try files.createSymbolicLink(at: linkedMonth, withDestinationURL: old)
        check(!BitChordBackup.importText(good) && settings.writes == 0 && (try? Data(contentsOf: old)) == original,
              "a linked month cannot be followed or removed by restore")
        try files.removeItem(at: linkedMonth)
        let damaged = folder.appendingPathComponent("2025-05.json")
        try Data("truncated".utf8).write(to: damaged)
        check(BitChordBackup.exportText() == nil, "a corrupted month prevents silent export of partial history")
        settings.accept = false
        check(!BitChordBackup.importText(good), "a refused settings import is reported")
        let restored = folder.appendingPathComponent("2026-08.json")
        check((try? Data(contentsOf: old)) == original && !files.fileExists(atPath: restored.path),
              "history rolls back when the credential store refuses the settings")
        settings.accept = true
        check(BitChordBackup.importText(good) && files.fileExists(atPath: restored.path) && !files.fileExists(atPath: old.path),
              "valid history and preferences are restored together")
        check(WebDavStore.shared.changes == 1 && (try? String(contentsOf: keep, encoding: .utf8)) == "test",
              "an imported share invalidates the old listing and preserves unrelated files")
        let preserved = try files.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        check(preserved.contains { $0.lastPathComponent.hasPrefix("damaged-2025-05-") && (try? Data(contentsOf: $0)) == Data("truncated".utf8) },
              "a damaged month survives a successful restore as a separate file")
        try Data(#"{"theme_mode":"system"}"#.utf8).write(to: file)
        check(BitChordBackup.importFile(file) && files.fileExists(atPath: restored.path),
              "legacy preference-only imports preserve history")
        check(BitChordBackup.importText(wrapper([String: String]())) && files.fileExists(atPath: restored.path),
              "older empty-history placeholder preserves history")
        guard let exported = BitChordBackup.exportText() else { fatalError("cannot export valid history") }
        check(exported.components(separatedBy: "replay_genres").count == 2,
              "backup exports the Replay setting once")
        let blocked = sandbox.appendingPathComponent("blocked")
        try Data("cannot be replaced".utf8).write(to: blocked)
        ListeningStore.folderOverride = blocked
        let writes = settings.writes
        check(!BitChordBackup.importText(good) && writes == settings.writes
              && (try? String(contentsOf: blocked, encoding: .utf8)) == "cannot be replaced",
              "unwritable destination leaves both settings and existing data untouched")
        ListeningStore.folderOverride = folder
        try files.moveItem(at: folder, to: folder.appendingPathExtension("previous"))
        _ = ListeningStore()
        check(files.fileExists(atPath: restored.path), "interrupted directory exchange recovers the previous history on launch")

        // Let one persist finish so that its successor is held by the two-second debounce.
        let listening = ListeningStore.shared
        ListeningStore.persistenceDisabled = false
        let timestamp = Date()
        let key = ListeningStore.monthKey(timestamp)
        let liveMonth = folder.appendingPathComponent(key + ".json")
        func sample(_ offset: Double) {
            listening.onSample(id:"old-play",title:"Old",artist:"Artist",album:nil,albumId:nil,artistId:nil,art:nil,
                               duration:100,at:timestamp.addingTimeInterval(offset))
        }
        sample(0); sample(4)
        for _ in 0..<100 {
            if (try? String(contentsOf: liveMonth, encoding:.utf8))?.contains("old-play") == true { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        check((try? String(contentsOf: liveMonth, encoding:.utf8))?.contains("old-play") == true, "fixture recorded a real listening snapshot")
        await Task.yield()
        sample(8)
        let oldMirror = UserDefaults.standard.data(forKey: "listening_stats_v1")
        check(BitChordBackup.importText(wrapper(["months":[month(key, tracks:[t])], "version":2])),
              "a backup can replace the open month while a save is scheduled")
        sample(12)
        check(listening.smartPlaylistHistory()["old-play"] == nil,
              "a first post-restore sample does not count pre-restore listening time")
        let reopened = ListeningStore().smartPlaylistHistory()
        check(reopened["track"] != nil && reopened["old-play"] == nil,
              "an immediate relaunch uses the restored all-time history before the debounced save")
        UserDefaults.standard.set(oldMirror, forKey: "listening_stats_v1")
        let staleDefaults = ListeningStore().smartPlaylistHistory()
        check(staleDefaults["track"] != nil && staleDefaults["old-play"] == nil,
              "cold start uses the restored disk history when the previous preferences survived a process kill")
        try await Task.sleep(for: .seconds(2.4))
        let contents = try String(contentsOf: liveMonth, encoding:.utf8)
        check(!contents.contains("old-play") && contents.contains("\"id\":\"track\""), "delayed pre-import saves cannot restore the old song")
    }
}
