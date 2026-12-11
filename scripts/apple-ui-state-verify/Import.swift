import Foundation

@MainActor final class ImportProbe {
    var pendingList: CheckedContinuation<[SpotifyPlaylistsPayload.Item]?, Never>?
    var pendingPlaylist: [String: CheckedContinuation<(SpotifyPlaylistPayload?, String?), Never>] = [:]
    var pendingMatch: CheckedContinuation<SpotifyMatchResult, Never>?
    struct Account { var signedIn = true }
    var auth = Account()
    var hasCookie = true
    func fetchPlaylists() async -> [SpotifyPlaylistsPayload.Item]? {
        await withCheckedContinuation { pendingList = $0 }
    }
    func fetchPlaylist(_ key: String) async -> (SpotifyPlaylistPayload?, String?) {
        await withCheckedContinuation { pendingPlaylist[key] = $0 }
    }
    func fetchMatch(_ title: String, _ artists: String, _ durationMs: Int64) async -> SpotifyMatchResult {
        await withCheckedContinuation { pendingMatch = $0 }
    }
}
