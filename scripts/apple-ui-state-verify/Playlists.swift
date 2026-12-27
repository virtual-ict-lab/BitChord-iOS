import Foundation

struct LocalTrack { let path: String }
struct LocalM3uPlaylist { let id: String; let name: String; let tracks: [LocalTrack]; let hasMore: Bool }
struct DetailPageModel {
    struct Song {
        let videoId: String
        let setVideoId: String?
        var playlistItemID: String { setVideoId ?? videoId }
    }
    var songs: [Song]
    var playlistOwned = true
    var continuation: String?
    var suggestedSongs: [Song] = []
    var libraryPlaylistId: String? = "playlist"
    var librarySaved: Bool?
    var subscription: ArtistSubscriptionPayload?
    static func downloadedCopy(browseId: String, from store: DownloadStore) -> DetailPageModel? { nil }
}

@MainActor final class DownloadStore {
    static let shared = DownloadStore()
    func syncIfOwned(browseId: String) async {}
}

struct ArtistSubscriptionPayload { let channelId: String; let subscribed: Bool }
struct ShelfCard { let browseId: String? }
@MainActor final class InnertubeDetail {
    static let shared = InnertubeDetail()
    var pages: [CheckedContinuation<DetailPageModel, Error>] = []
    func more(token: String) async throws -> DetailPageModel {
        try await withCheckedThrowingContinuation { pages.append($0) }
    }
    func browse(browseId: String, force: Bool) async throws -> DetailPageModel {
        try await withCheckedThrowingContinuation { pages.append($0) }
    }
    func browseArtist(browseId: String, force: Bool) async throws -> DetailPageModel {
        try await browse(browseId: browseId, force: force)
    }
}
enum PlaybackQueueWindow {
    static func nextContinuation(after: String, offered: String?, consumed: inout Set<String>) -> String? { offered }
}

@MainActor enum PageSession {
    static var current: Int64 = 1
    static func generation() -> Int64 { current }
}
enum PlaylistEdits { static func canonicalID(_ id: String) -> String { id } }
extension Notification.Name { static let libraryPlaylistsChanged = Self("fixture") }

extension LibraryActions {
    static var ratings: [CheckedContinuation<String?, Never>] = []
    static func ratePlaylist(playlistId: String, saved: Bool) async -> String? {
        await withCheckedContinuation { ratings.append($0) }
    }
    static func setSubscribed(channelId: String, subscribed: Bool) async -> String? {
        await withCheckedContinuation { ratings.append($0) }
    }
    static var failure: String?
    static var creations = 0
    static var moves = 0
    static var movedBefore: String?
    static func createPlaylist(title: String, privacy: String, videoId: String?) async -> String? {
        creations += 1
        return failure == nil ? "created" : nil
    }
    static func movePlaylistItem(playlistId: String, setVideoId: String, successorSetVideoId: String?) async -> String? {
        moves += 1
        movedBefore = successorSetVideoId
        return failure
    }
    static func renamePlaylist(playlistId: String, title: String) async -> String? { failure }
    static func setPlaylistPrivacy(playlistId: String, privacy: String) async -> String? { failure }
    static func removeDuplicates(playlistId: String, songs: [(setVideoId: String, videoId: String)]) async -> String? { failure }
}

@MainActor final class PlaylistProbe {
    final class Toast {
        enum Kind { case failure }
        var failed = false
        func show(_ message: String, kind: Kind) { failed = true }
        func show(_ message: String) {}
    }
    let toast = Toast()
    let browseId = "playlist"
    var auth = SidebarProbe.Auth()
    var editingPlaylist = false
    var playlistGeneration: Int64? = 1
    var page: DetailPageModel?
    var pageRequestID = UUID()
    var pageAccount: DetailAccount?
    var headerArt: String?
    var loading = false
    var error: String?
    var playbackOwnsPaging = false
    var loadMoreTask: Task<Void, Never>?
    var saved = false
    var saving = false
    var libraryActionRevision = UUID()
    var latestReleaseRevision = UUID()
    var subscribing = false
    var subscriptionOverride: Bool?
    var savingLatestRelease = false
    var latestReleaseSaved = false
    var latestReleaseLibraryId: String?
    var latestReleaseBrowseId: String?
    var consumedTokens: Set<String> = []
    var suggested: [DetailPageModel.Song] = []
    var continuation: String?
    var title = "Title"
    var listGeneration: Int64? = 1
    var adding = false
    var creationFailed = false
    var creation: Task<Void, Never>?
    let privacy = "PRIVATE"
    let request = (videoId: "track", title: "Title")
    var dismissed = false
    func dismiss() { dismissed = true }
    func mirrorPlaybackContext() {}
    func applyingPlaylistEdits(_ page: DetailPageModel) -> DetailPageModel { page }
}

extension StateChecks {
    @MainActor static func checkPlaylists() async {
        await checkDetailRequests()
        let probe = PlaylistProbe()
        LibraryActions.failure = "offline"
        probe.createPlaylist()
        probe.createPlaylist()
        await probe.creation?.value
        check(probe.creationFailed && !probe.dismissed && !probe.adding && LibraryActions.creations == 1,
              "a failed playlist creation keeps the form open and suppresses repeat submissions")
        let original = DetailPageModel(songs: ["a", "b", "c"].map { .init(videoId: $0, setVideoId: $0) })
        probe.page = original
        await probe.updatePlaylist(.privacy("PRIVATE"))
        check(probe.toast.failed && !probe.editingPlaylist, "the listener is notified when a privacy change fails")
        await probe.reorder(from: IndexSet(integer: 9), to: 0, displayed: original)
        await probe.reorder(from: IndexSet(integer: 0), to: 4, displayed: original)
        probe.page?.songs.removeLast()
        await probe.reorder(from: IndexSet(integer: 0), to: 2, displayed: original)
        check(LibraryActions.moves == 0, "outdated playlist indices never move a different occurrence")
        probe.page = original
        await probe.reorder(from: IndexSet(integer: 0), to: 2, displayed: original)
        check(LibraryActions.movedBefore == "c" && probe.page?.songs.map(\.videoId) == ["a", "b", "c"],
              "failed reordering restores the previous display order")
        LibraryActions.failure = nil
        await probe.reorder(from: IndexSet(integer: 2), to: 0, displayed: original)
        check(LibraryActions.movedBefore == "a" && probe.page?.songs.map(\.videoId) == ["c", "a", "b"],
              "a successful move uses the next playlist occurrence")
        PageSession.current += 1
        await probe.reorder(from: IndexSet(integer: 0), to: 2, displayed: probe.page!)
        check(LibraryActions.moves == 2, "a playlist from the prior session cannot be edited")
    }

    @MainActor static func checkDetailRequests() async {
        let probe = PlaylistProbe()
        let service = InnertubeDetail.shared
        let original = DetailPageModel(songs: [])
        probe.resetAccountIfNeeded()
        probe.page = original
        probe.continuation = "next"
        probe.requestMoreIfNeeded()
        let old = probe.loadMoreTask!
        await until { service.pages.count == 1 }
        _ = probe.handoffContinuation(original)
        probe.requestMoreIfNeeded()
        let next = probe.loadMoreTask!
        await until { service.pages.count == 2 }
        service.pages.removeFirst().resume(returning: .init(songs: [.init(videoId: "old", setVideoId: nil)]))
        await old.value
        check(probe.loadMoreTask == next && probe.page?.songs.isEmpty == true,
              "a cancelled handoff cannot append rows or release the new pagination task")
        service.pages.removeFirst().resume(returning: .init(songs: [.init(videoId: "new", setVideoId: nil)]))
        await next.value
        check(probe.loadMoreTask == nil && probe.page?.songs.first?.videoId == "new",
              "the replacement request still advances its page")

        let priorAccount = probe.pageAccount
        let first = Task { await probe.toggleSave(original, account: priorAccount) }
        await until { LibraryActions.ratings.count == 1 }
        probe.latestReleaseLibraryId = "prior"
        probe.auth.sessionEpoch += 1
        probe.resetAccountIfNeeded()
        check(!probe.saved && !probe.saving && probe.latestReleaseLibraryId == nil && probe.page == nil,
              "an account change drops the prior save targets")
        probe.page = original
        await probe.toggleSave(original, account: priorAccount)
        check(!probe.saving, "a delayed tap from an old account cannot edit the same playlist on the new one")
        let pageRefresh = Task { await probe.load(force: true) }
        await until { service.pages.count == 1 }
        let second = Task { await probe.toggleSave(original, account: probe.pageAccount) }
        await until { LibraryActions.ratings.count == 2 }
        LibraryActions.ratings.removeFirst().resume(returning: "offline")
        await first.value
        check(probe.saving && probe.saved && !probe.toast.failed,
              "a late rejection cannot undo or unlock the new account's save")
        LibraryActions.ratings.removeFirst().resume(returning: nil)
        await second.value
        check(!probe.saving && probe.saved, "the current save completes normally")
        service.pages.removeFirst().resume(returning: .init(songs: [], librarySaved: false))
        await pageRefresh.value
        check(probe.saved && !probe.loading, "a page refresh cannot roll back a completed save")

        probe.latestReleaseBrowseId = "prior"
        probe.latestReleaseLibraryId = "prior"
        let changed = Task { await probe.loadLatestReleaseLibrary(.init(browseId: "new")) }
        await until { service.pages.count == 1 }
        service.pages.removeFirst().resume(throwing: URLError(.notConnectedToInternet))
        await changed.value
        check(probe.latestReleaseLibraryId == nil, "a failed release lookup cannot retain another album's save target")
        probe.latestReleaseLibraryId = "new"
        let refresh = Task { await probe.loadLatestReleaseLibrary(.init(browseId: "new")) }
        await until { service.pages.count == 1 }
        let save = Task { await probe.toggleLatestReleaseSave(pid: "new", account: probe.pageAccount) }
        await until { LibraryActions.ratings.count == 1 }
        LibraryActions.ratings.removeFirst().resume(returning: nil)
        await save.value
        service.pages.removeFirst().resume(returning: .init(songs: [], libraryPlaylistId: "new", librarySaved: false))
        await refresh.value
        check(probe.latestReleaseSaved && !probe.savingLatestRelease,
              "a lookup started before a successful save cannot undo its result")
    }

    static func checkPlaylistFiles() throws {
        let folder = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let file = folder.appendingPathComponent("List.m3u")
        let data = Data("#EXTM3U\r\nrow.mp3\r\nignored.mp3\nrow.mp3\n".utf8)
        try data.write(to: file)
        let link = folder.appendingPathComponent("Link.m3u")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        let bytes = try PlaylistFileReader.read(file)
        check(bytes == data && (try? PlaylistFileReader.read(link)) == nil && (try? PlaylistFileReader.read(folder)) == nil,
              "playlist reads accept regular files and skip links and folders")
        let track = LocalTrack(path: folder.appendingPathComponent("row.mp3").path)
        let lists = PlaylistProbe.m3uPlaylists(in: folder, tracks: [track])
        check(lists.count == 1 && lists.first?.tracks.map(\.path) == [track.path, track.path] && lists.first?.hasMore == false,
              "M3U scanning preserves repeated entries and ignores missing tracks")
        let writer = try FileHandle(forWritingTo: file)
        try writer.truncate(atOffset: UInt64(PlaylistFileReader.maximumBytes + 1))
        try writer.close()
        check((try? PlaylistFileReader.read(file)) == nil, "oversized playlist files are refused before reading")
    }
}
