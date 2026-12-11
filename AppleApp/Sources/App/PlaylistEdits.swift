import Foundation
import Observation

/// Playlist membership is distinct from the current playback queue. Keep
/// confirmed removals per account so late browse responses and a restored
/// playback snapshot cannot put a removed occurrence back on screen.
@MainActor @Observable
final class PlaylistEdits {
    static let shared = PlaylistEdits()
    private(set) var revision: UInt64 = 0
    private var generation: Int64?
    private var storageKey = ""
    private var removed: [String: Set<String>] = [:]

    private func syncAccount() {
        let current = PageSession.generation()
        if generation != current {
            storageKey = "playlist_removed_occurrences." + PageSession.capture().partition
            removed = UserDefaults.standard.data(forKey: storageKey)
                .flatMap { try? JSONDecoder().decode([String: Set<String>].self, from: $0) } ?? [:]
            generation = current
        }
    }

    nonisolated static func canonicalID(_ id: String) -> String {
        id.hasPrefix("VL") ? String(id.dropFirst(2)) : id
    }

    /// A repeated video can be two different saved occurrences.
    nonisolated static func itemID(videoID: String, setVideoID: String?) -> String {
        if let setVideoID, !setVideoID.isEmpty { return "set:\(setVideoID)" }
        return "video:\(videoID)"
    }

    func recordRemoval(playlistID: String, setVideoID: String) {
        syncAccount()
        guard removed[Self.canonicalID(playlistID), default: []].insert(setVideoID).inserted else { return }
        if let data = try? JSONEncoder().encode(removed) {
            UserDefaults.standard.set(data, forKey: storageKey)
        }
        revision &+= 1
    }

    func retainingMembers<T>(_ entries: [T], playlistID: String, setVideoID: (T) -> String?) -> [T] {
        syncAccount()
        let excluded = removed[Self.canonicalID(playlistID)] ?? []
        return entries.filter { entry in
            guard let id = setVideoID(entry) else { return true }
            return !excluded.contains(id)
        }
    }
}
