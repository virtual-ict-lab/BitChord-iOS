import Foundation
import BitChordShared

/// Swift wrappers over `LibraryActionsBridge` (likes, playlists, library save).
@MainActor
enum LibraryActions {
    static let favoritesChanged = Notification.Name("BitChordFavoritesChanged")

    static func rate(videoId: String, status: String) async -> String? {
        await LikeStore.shared.rate(videoId, status: status)
    }

    static func toggleLike(videoId: String) async -> String? {
        await LikeStore.shared.toggle(videoId)
    }

    static func refreshLike(videoId: String, force: Bool = false) async {
        guard NetworkQuality.shared.connected else { return }
        await LikeStore.shared.refresh(videoId, force: force)
    }

    fileprivate static func sendRating(_ videoId: String, _ status: String) async -> String? {
        guard NetworkQuality.shared.connected else { return String(localized: "No internet connection") }
        return await withCheckedContinuation { cont in
            LibraryActionsBridge.shared.rate(videoId: videoId, status: status, callback: DoneCB { ok, msg in
                if ok { NotificationCenter.default.post(name: favoritesChanged, object: nil) }
                cont.resume(returning: ok ? nil : (msg ?? String(localized: "Couldn't update rating")))
            })
        }
    }

    static func ratePlaylist(playlistId: String, saved: Bool) async -> String? {
        await withCheckedContinuation { cont in
            LibraryActionsBridge.shared.ratePlaylist(playlistId: playlistId, saved: saved, callback: DoneCB { ok, msg in
                cont.resume(returning: ok ? nil : msg)
            })
        }
    }

    static func setSubscribed(channelId: String, subscribed: Bool) async -> String? {
        await withCheckedContinuation { cont in
            LibraryActionsBridge.shared.setSubscribed(
                channelId: channelId,
                subscribed: subscribed,
                callback: DoneCB { ok, msg in cont.resume(returning: ok ? nil : msg) }
            )
        }
    }

    @MainActor
    static func createPlaylist(title: String, privacy: String, videoId: String?) async -> String? {
        let json = await withCheckedContinuation { cont in
            LibraryActionsBridge.shared.createPlaylist(title: title, privacy: privacy, videoId: videoId, callback: JsonCB(invalidateOnSuccess: true) { json, _ in
                cont.resume(returning: json)
            })
        }
        if json != nil { NotificationCenter.default.post(name: .libraryPlaylistsChanged, object: nil) }
        return json
    }

    static func deletePlaylist(playlistId: String) async -> String? {
        await withCheckedContinuation { cont in
            LibraryActionsBridge.shared.deletePlaylist(playlistId: playlistId, callback: DoneCB { ok, msg in
                cont.resume(returning: ok ? nil : msg)
            })
        }
    }

    static func addToPlaylist(playlistId: String, videoId: String,
                              onAdded: ((String) -> Void)? = nil) async -> PlaylistAddError? {
        guard NetworkQuality.shared.connected else {
            return PlaylistAddError(String(localized: "No internet connection"), rejected: true)
        }
        let context = PageSession.capture()
        let reply: (ok: Bool, message: String?, rejected: Bool) = await withCheckedContinuation { cont in
            LibraryActionsBridge.shared.addToPlaylist(playlistId: playlistId, videoId: videoId,
                callback: PlaylistAddCB { ok, message, rejected in
                    cont.resume(returning: (ok, message, rejected))
                })
        }
        if reply.ok, context.generation == PageSession.generation() {
            await PageRequestCoordinator.shared.invalidate(partition: context.partition)
        }
        guard context.generation == PageSession.generation() else {
            return PlaylistAddError(String(localized: "Couldn't add song"))
        }
        guard reply.ok else {
            return PlaylistAddError(reply.message ?? String(localized: "Couldn't add song"), rejected: reply.rejected)
        }
        guard let setID = reply.message, !setID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return PlaylistAddError(String(localized: "Couldn't confirm the addition. Try again to check the playlist."))
        }
        onAdded?(setID)
        return nil
    }

    /// A negative membership read cannot distinguish a failed write from a
    /// committed write whose response was lost and whose read replica is lagging.
    static func addToPlaylists(_ destinations: [UserPlaylistDTO], videoId: String, generation: Int64) async -> Set<String> {
        let receipts = PlaylistAddReceipts.shared
        var confirmed = Set<String>()
        for list in destinations {
            guard generation == PageSession.generation() else { break }
            let id = list.playlistId
            let key = PlaylistAddReceipts.scope(playlistID: id) + "." + videoId
            guard !receipts.isWriting(key) else { continue }
            if receipts.justAdded(key) {
                confirmed.insert(id)
                continue
            }
            if let ticket = receipts.pending(key) {
                let members = try? await InnertubeDetail.shared.playlistMembers(browseId: list.browseId)
                guard generation == PageSession.generation() else { break }
                guard !receipts.isWriting(key), receipts.pending(key) == ticket,
                      members?.contains(videoId) == true else { continue }
                receipts.reconciled(key)
                confirmed.insert(id)
                continue
            }
            receipts.begin(key)
            var rejected = false
            defer { receipts.end(key, rejected: rejected) }
            let failure = await addToPlaylist(playlistId: id, videoId: videoId)
            rejected = failure?.rejected == true
            guard generation == PageSession.generation() else { break }
            if failure != nil {
                guard NetworkQuality.shared.connected else { continue }
                let members = try? await InnertubeDetail.shared.playlistMembers(browseId: list.browseId)
                guard generation == PageSession.generation() else { break }
                guard members?.contains(videoId) == true else { continue }
            }
            receipts.confirm(key)
            confirmed.insert(id)
        }
        return confirmed
    }

    static func removeFromPlaylist(playlistId: String, setVideoId: String, videoId: String) async -> String? {
        await withCheckedContinuation { cont in
            LibraryActionsBridge.shared.removeFromPlaylist(playlistId: playlistId, setVideoId: setVideoId, videoId: videoId, callback: DoneCB { ok, msg in
                if ok {
                    PlaylistAddReceipts.shared.forget(PlaylistAddReceipts.scope(playlistID: playlistId) + "." + videoId)
                    PlaylistEdits.shared.recordRemoval(playlistID: playlistId, setVideoID: setVideoId)
                    NotificationCenter.default.post(name: .libraryPlaylistsChanged, object: nil)
                }
                cont.resume(returning: ok ? nil : (msg ?? "YouTube could not remove this song."))
            })
        }
    }

    static func renamePlaylist(playlistId: String, title: String) async -> String? {
        await withCheckedContinuation { cont in
            LibraryActionsBridge.shared.renamePlaylist(playlistId: playlistId, title: title, callback: DoneCB { ok, msg in
                cont.resume(returning: ok ? nil : msg)
            })
        }
    }

    static func setPlaylistPrivacy(playlistId: String, privacy: String) async -> String? {
        await withCheckedContinuation { cont in
            LibraryActionsBridge.shared.setPlaylistPrivacy(playlistId: playlistId, privacy: privacy, callback: DoneCB { ok, msg in
                cont.resume(returning: ok ? nil : msg)
            })
        }
    }

    static func movePlaylistItem(playlistId: String, setVideoId: String, successorSetVideoId: String?) async -> String? {
        await withCheckedContinuation { cont in
            LibraryActionsBridge.shared.movePlaylistItem(
                playlistId: playlistId,
                setVideoId: setVideoId,
                successorSetVideoId: successorSetVideoId,
                callback: DoneCB { ok, msg in
                    cont.resume(returning: ok ? nil : msg)
                }
            )
        }
    }

    /// Drops later copies of the same video, keeping the first occurrence.
    static func removeDuplicates(
        playlistId: String,
        songs: [(setVideoId: String, videoId: String)]
    ) async -> String? {
        let generation = PageSession.generation()
        var seen = Set<String>()
        var extras: [(String, String)] = []
        for song in songs {
            if seen.contains(song.videoId) {
                extras.append((song.setVideoId, song.videoId))
            } else {
                seen.insert(song.videoId)
            }
        }
        for extra in extras {
            guard generation == PageSession.generation() else { return "Account changed; reload before trying again" }
            if let err = await removeFromPlaylist(playlistId: playlistId, setVideoId: extra.0, videoId: extra.1) {
                return err
            }
        }
        guard generation == PageSession.generation() else { return "Account changed; reload before trying again" }
        return extras.isEmpty ? "No duplicates" : nil
    }

    static func userPlaylists() async -> [UserPlaylistDTO] {
        await withCheckedContinuation { cont in
            LibraryActionsBridge.shared.userPlaylists(callback: JsonCB { json, _ in
                guard let json, let data = json.data(using: .utf8),
                      let list = try? JSONDecoder().decode([UserPlaylistDTO].self, from: data) else {
                    cont.resume(returning: [])
                    return
                }
                cont.resume(returning: list)
            })
        }
    }

    static func songMenu(videoId: String) async -> SongMenuDTO? {
        await withCheckedContinuation { cont in
            LibraryActionsBridge.shared.songMenu(videoId: videoId, callback: JsonCB { json, _ in
                guard let json, let data = json.data(using: .utf8) else {
                    cont.resume(returning: nil)
                    return
                }
                cont.resume(returning: try? JSONDecoder().decode(SongMenuDTO.self, from: data))
            })
        }
    }

    static func cachedLike(_ videoId: String) -> String {
        LikeStore.shared.status(videoId)
    }
}

extension LikeStore {
    static let shared = LikeStore(
        defaults: .standard,
        partition: {
            let context = PageSession.capture()
            switch context.identity {
            case "guest", "locked": return nil
            default: return context.partition
            }
        },
        load: { await LibraryActions.songMenu(videoId: $0)?.likeStatus },
        save: { await LibraryActions.sendRating($0, $1) }
    )
}

struct UserPlaylistDTO: Codable, Identifiable, Hashable {
    let playlistId: String
    let title: String
    let subtitle: String
    let thumbnailUrl: String?
    var id: String { playlistId }
    var browseId: String { playlistId.hasPrefix("VL") ? playlistId : "VL\(playlistId)" }
}

struct SongMenuDTO: Codable {
    let likeStatus: String?
    let inLibrary: Bool?
    let addToLibraryToken: String?
    let removeFromLibraryToken: String?
}

private final class PlaylistAddCB: LibraryActionsBridgePlaylistAddCallback {
    let handler: (Bool, String?, Bool) -> Void

    init(_ handler: @escaping (Bool, String?, Bool) -> Void) { self.handler = handler }

    func onResult(ok: Bool, message: String?, rejected: Bool) { handler(ok, message, rejected) }
}

private final class DoneCB: LibraryActionsBridgeDoneCallback {
    let handler: (Bool, String?) -> Void
    let context: PageContext
    @MainActor init(_ handler: @escaping (Bool, String?) -> Void) {
        self.handler = handler; context = PageSession.capture()
    }
    func onResult(ok: Bool, message: String?) {
        Task { @MainActor in
            guard context.generation == PageSession.generation() else {
                handler(false, "Account changed; reload before trying again"); return
            }
            if ok {
                await PageRequestCoordinator.shared.invalidate(partition: context.partition)
            }
            guard context.generation == PageSession.generation() else {
                handler(false, "Account changed; reload before trying again"); return
            }
            handler(ok, message)
        }
    }
}

private final class JsonCB: LibraryActionsBridgeJsonCallback {
    let handler: (String?, String?) -> Void
    let context: PageContext
    let invalidateOnSuccess: Bool
    @MainActor init(invalidateOnSuccess: Bool = false, _ handler: @escaping (String?, String?) -> Void) {
        self.handler = handler; self.invalidateOnSuccess = invalidateOnSuccess
        context = PageSession.capture()
    }
    func onResult(json: String?, message: String?) {
        Task { @MainActor in
            guard context.generation == PageSession.generation() else {
                handler(nil, "Account changed; reload before trying again"); return
            }
            if invalidateOnSuccess, json != nil {
                await PageRequestCoordinator.shared.invalidate(partition: context.partition)
            }
            guard context.generation == PageSession.generation() else {
                handler(nil, "Account changed; reload before trying again"); return
            }
            handler(json, message)
        }
    }
}
