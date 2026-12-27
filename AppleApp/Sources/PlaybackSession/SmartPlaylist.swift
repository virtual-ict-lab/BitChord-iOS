import Foundation
import Observation

struct SmartPlaylist: Codable, Identifiable, Equatable {
    enum Source: String, Codable { case device, favorites, live }
    enum Recency: String, Codable { case any, within, outside }

    var id = UUID()
    var name = ""
    var source = Source.device
    var offlineOnly = false
    var recency = Recency.any
    var days = 30
    var minimumPlays = 0
    var preferredShows: [String: QueueEntry]?

    func matches(plays: Int, last: Double?, now: Date, calendar: Calendar = .current) -> Bool {
        guard plays >= minimumPlays else { return false }
        guard recency != .any else { return true }
        guard (1...365).contains(days) else { return false }
        let cutoff = calendar.date(byAdding: .day, value: -days, to: now) ?? now
        let recent = last.map { $0 >= cutoff.timeIntervalSince1970 * 1000 } ?? false
        return recency == .within ? recent : !recent
    }

    func entries(local: [QueueEntry], favorites: [QueueEntry], origins: [String: String],
                 history: [String: ListeningStore.Track], now: Date) -> [QueueEntry] {
        var offline: [String: QueueEntry] = [:]
        var aliases: [String: [String]] = [:]
        for entry in local {
            if let video = origins[entry.source] {
                aliases[video, default: []].append(entry.id)
                if offline[video] == nil { offline[video] = entry }
            }
        }
        let candidates = source == .favorites ? favorites : local

        var seen: Set<String> = []
        return candidates.compactMap { entry -> QueueEntry? in
            let key = entry.isLocal ? origins[entry.source] ?? entry.id : entry.id
            guard seen.insert(key).inserted else { return nil }
            let stats = Set([key] + (aliases[key] ?? [])).compactMap { history[$0] }
            guard matches(plays: stats.reduce(0) { $0 + $1.plays }, last: stats.compactMap(\.last).max(), now: now) else { return nil }
            if source == .favorites && offlineOnly { return offline[key] }
            return entry
        }.sorted {
            let order = $0.title.localizedStandardCompare($1.title)
            return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
        }
    }
}

@MainActor @Observable
final class SmartPlaylistStore {
    static let shared = SmartPlaylistStore()
    private let key = "deviceSmartPlaylists.v1"
    private(set) var lists: [SmartPlaylist]

    init() {
        lists = UserDefaults.standard.data(forKey: key).flatMap {
            try? JSONDecoder().decode([SmartPlaylist].self, from: $0)
        } ?? []
    }

    func save(_ list: SmartPlaylist) {
        if let index = lists.firstIndex(where: { $0.id == list.id }) {
            lists[index] = list
        } else {
            lists.append(list)
        }
        persist()
    }

    func remove(_ list: SmartPlaylist) {
        lists.removeAll { $0.id == list.id }
        persist()
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(lists) { UserDefaults.standard.set(data, forKey: key) }
    }
}
