import Foundation

/// Write-ahead receipts survive sheet dismissal and process termination. A missing
/// song on an eventually consistent read does not clear an ambiguous write.
@MainActor
final class PlaylistAddReceipts {
    static let shared = PlaylistAddReceipts()
    private var writing = Set<String>()
    private var confirmed: [String: Date] = [:]
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    static func scope(playlistID: String) -> String {
        "playlist.add." + PageSession.capture().partition + "." + PlaylistEdits.canonicalID(playlistID)
    }

    func isWriting(_ key: String) -> Bool { writing.contains(key) }
    func pending(_ key: String) -> String? { defaults.string(forKey: key) }

    func begin(_ key: String) {
        writing.insert(key)
        defaults.set(UUID().uuidString, forKey: key)
    }
    func end(_ key: String, rejected: Bool = false) {
        writing.remove(key)
        if rejected { reconciled(key) }
    }
    func confirm(_ key: String) {
        // Keep the durable ticket until a membership read actually sees this song.
        // A restart may lose the in-memory hint before the server list catches up.
        confirmed[key] = Date().addingTimeInterval(60)
    }
    func reconciled(_ key: String) {
        guard !writing.contains(key) else { return }
        defaults.removeObject(forKey: key)
    }
    func forget(_ key: String) {
        confirmed[key] = nil
        reconciled(key)
    }
    func justAdded(_ key: String) -> Bool { (confirmed[key] ?? .distantPast) > Date() }

    func recentIDs(scope: String) -> Set<String> {
        let prefix = scope + "."
        confirmed = confirmed.filter { $0.value > Date() }
        return Set(confirmed.keys.filter { $0.hasPrefix(prefix) }.map { String($0.dropFirst(prefix.count)) })
    }

    func reconcile(scope: String, members: Set<String>) {
        for id in members {
            let key = scope + "." + id
            if pending(key) != nil { reconciled(key) }
        }
    }
}
