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
            wrapper("not history"), wrapper(["months": [month("2026-13")], "version": 2]),
            wrapper(["months": [month("2026-01"),month("2026-01")], "version": 2]),
            wrapper(["months": [month("2026-01", tracks:[t,t])], "version": 2])]
        for raw in invalid {
            check(!BitChordBackup.importText(raw), "malformed or unrecognized backup rejected")
        }
        check(settings.writes == 0 && (try? Data(contentsOf: old)) == original,
              "validation leaves preferences and monthly history intact")
        let good = wrapper(["months":[month("2026-08", tracks:[t])], "version":2])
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
        check(BitChordBackup.importText(#"{"theme_mode":"system"}"#) && files.fileExists(atPath: restored.path),
              "legacy preference-only imports preserve history")
        check(BitChordBackup.importText(wrapper([String: String]())) && files.fileExists(atPath: restored.path),
              "older empty-history placeholder preserves history")
        let exported = BitChordBackup.exportText()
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
