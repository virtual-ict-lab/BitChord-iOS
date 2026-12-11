import SwiftUI
import BitChordShared
import UniformTypeIdentifiers
#if os(iOS)
import UIKit
#else
import AppKit
#endif

struct SettingsBackupFile: FileDocument {
    static var readableContentTypes: [UTType] { [.json] }
    var text: String
    init(text: String) { self.text = text }
    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents, let text = String(data: data, encoding: .utf8) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        self.text = text
    }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: Data(text.utf8))
    }
}

@MainActor
enum BitChordBackup {
    static func suggestedName() -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        return "bitchord-backup-\(formatter.string(from: Date()))"
    }

    static func exportText() -> String {
        let prefs = AppSettings.shared.exportPrefsJson()
        let listening = ListeningStore.shared.exportJSON().flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
        return "{\"app\":\"bitchord\",\"version\":1,\"prefs\":\(prefs),\"listening\":\(listening)}"
    }

    static func importText(_ raw: String) -> Bool {
        guard let object = try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any] else { return false }
        let wrapped = object["app"] != nil || object["prefs"] != nil || object["listening"] != nil
        if wrapped {
            if let app = object["app"], app as? String != "bitchord" { return false }
            if let version = object["version"], version as? Int != 1 { return false }
        }
        let preferences = wrapped ? object["prefs"] as? [String: Any] : object
        guard let preferences, preferences.values.allSatisfy({ $0 is String || $0 is NSNumber || $0 is NSNull }),
              let encoded = try? JSONSerialization.data(withJSONObject: preferences),
              let text = String(data: encoded, encoding: .utf8) else { return false }
        var history: ListeningStore.Backup?
        if let value = object["listening"] {
            // Older exports used an empty object when history was unavailable.
            if (value as? [String: Any])?.isEmpty != true {
                guard JSONSerialization.isValidJSONObject(value),
                      let payload = try? JSONSerialization.data(withJSONObject: value),
                      let decoded = ListeningStore.decodeBackup(payload) else { return false }
                history = decoded
            }
        }
        guard history != nil || !preferences.isEmpty else { return false }
        let webDAV = WebDavStore.shared
        let oldURL = webDAV.url
        let oldUsername = webDAV.username
        func applyPreferences() -> Bool {
            if preferences.isEmpty { return true }
            guard AppSettings.shared.importPrefsJson(raw: text) else { return false }
            if webDAV.url != oldURL || webDAV.username != oldUsername { webDAV.resetListing() }
            return true
        }
        if let history { return ListeningStore.shared.restore(history, applyingPreferences: applyPreferences) }
        return applyPreferences()
    }
}
