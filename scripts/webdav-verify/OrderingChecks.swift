import Foundation
import Observation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

struct Song: Equatable {
    let videoId: String
    var title: String { displayTitle ?? videoId }
    var albumName: String? = nil
    var artist = ""
    var displayTitle: String? = nil
    var thumbnailUrl: String? { nil }
}

struct DownloadedTrack {
    let path: String
    let title: String
    let artist: String
    var album = ""
}

final class WebDavBridge {
    static let shared = WebDavBridge()
    var address = ""
    var account = ""
    var acceptsCredentialChanges = true
    var canReadCredential = true
    typealias Listing = ([Song]?, Error?) -> Void
    @MainActor var replies: [Listing] = []
    @MainActor var nextListing: ((Listing) -> Void)?
    var immediateEmptyReplies = 0
    var replyWithEmptyListing = false
    func library(completion: @escaping Listing) {
        if replyWithEmptyListing {
            immediateEmptyReplies += 1
            completion([], nil)
            return
        }
        Task { @MainActor in
            if let reply = self.nextListing {
                self.nextListing = nil
                reply(completion)
            } else {
                self.replies.append(completion)
            }
        }
    }
    func url() -> String { address }
    func username() -> String { account }
    func hasPassword() -> Bool { false }
    func credentialsAvailable() -> Bool { canReadCredential }
    func isConfigured() -> Bool { !address.isEmpty }
    func canSendCredentials(url: String) -> Bool {
        url.hasPrefix("https://") || url.hasPrefix("http://127.0.0.1:")
    }
    func canReusePassword(url: String, username: String) -> Bool { false }
    func save(url: String, username: String, password: String?) -> Bool {
        guard acceptsCredentialChanges else { return false }
        address = url; account = username
        return true
    }
    func forget() -> Bool {
        guard acceptsCredentialChanges else { return false }
        address = ""; account = ""
        return true
    }
    func supportsUploadExtension(fileExtension: String) -> Bool { true }
    func uploadFileName(title: String, artist: String, fileExtension: String) -> String { title + "." + fileExtension }
    func uploadFileUrl(fileName: String) -> String { address + "/" + fileName }
    func uploadAuthorizationHeader(fileUrl: String) -> String? { nil }
    func isRemoteId(videoId: String) -> Bool { false }
    func test(url: String, username: String, password: String?, completion: (String?, Error?) -> Void) { completion("", nil) }
}

@main
struct WebDavListingChecks {
    static func verifyConflicts(_ check: (Bool, String) -> Void) {
        typealias Detector = WebDavConflictDetector
        let root = "https://dav.invalid/Music"
        func remote(_ id: String, title: String = "01", artist: String = "Air", album: String? = "Studio") -> Song {
            Song(videoId: "webdav:\(root)/\(id)", albumName: album, artist: artist, displayTitle: title)
        }
        func local(_ path: String, title: String = "01", artist: String = "Air", album: String = "Studio") -> DownloadedTrack {
            DownloadedTrack(path: path, title: title, artist: artist, album: album)
        }
        func matches(_ songs: [Song], _ items: [DownloadedTrack], _ bytes: Int = 3, fileNumber: Int = 1) -> [WebDavConflict] {
            Detector.conflicts(remote: songs, local: items, shareRoot: root) { _ in
                [.size: NSNumber(value: bytes), .modificationDate: Date(timeIntervalSince1970: 10),
                 .systemFileNumber: NSNumber(value: fileNumber)]
            }
        }
        let studio = remote("Studio/01.flac")
        let first = local("download-one")
        let second = local("download-two", title: "02")
        let other = remote("Studio/02.flac", title: "02")
        let missing = ["", "Unknown artist", "Unknown Artist", "不明なアーティスト", "アーティスト不明"]
        check(missing.allSatisfy { name in
            matches([remote("Studio/01.flac", artist: name)], [local("legacy", artist: name)]).isEmpty
        }, "empty and placeholder artist credits never identify a track")
        check(matches([remote("Studio/01.flac", artist: "Unknown Artist")],
                      [local("legacy", artist: "Unknown artist")]).isEmpty,
              "legacy and remote defaults cannot make untagged 01.flac a conflict")
        check(matches([remote("Studio/01.flac", title: "Unknown Title")],
                      [local("legacy", title: "Unknown title")]).isEmpty,
              "a placeholder title cannot authorize deletion even with artist and album tags")
        check(matches([remote("Studio/01.flac", artist: "Queen Latifah")], [local("a", artist: "Queen")]).isEmpty,
              "a whole-word artist prefix does not identify a different artist")
        check(matches([remote("Live/01.flac", album: "Live")], [first]).isEmpty,
              "same title and artist on different albums stay separate")
        check(matches([studio, remote("Studio/copy.flac")], [first]).isEmpty,
              "ambiguous remote duplicates do not pick a recording by array order")
        let exact = matches([studio, other], [first, second])
        check(exact.count == 2 && Detector.canDeleteTogether(exact), "two complete unique matches allow batch review")
        guard exact.count == 2 else { return }
        let a = exact[0], b = exact[1]
        check(Detector.deletionTargets(a, rest: [b], current: exact, batch: true) == exact,
              "a confirmed exact batch retains both selected downloads")
        let duplicate = matches([studio, other], [first, second, local("another-copy")])
        check(!Detector.canDeleteTogether(duplicate) &&
              Detector.deletionTargets(a, rest: [b], current: duplicate, batch: true).isEmpty,
              "a second local copy for one remote recording stops the batch")
        check(Detector.deletionTargets(a, rest: [b], current: matches([studio, other], [first, second], 4),
                                       batch: true).isEmpty, "revalidation stops a batch if the local file changes")
        let replaced = matches([studio, other], [first, second], fileNumber: 2)
        check(Detector.deletionTargets(a, rest: [b], current: replaced, batch: true).isEmpty &&
              Detector.deletionTargets(a, rest: [], current: replaced, batch: false).isEmpty,
              "a replacement file with the same size and modification date needs a new review")
        check(Detector.conflicts(remote: [studio], local: [first]) { _ in [.type: FileAttributeType.typeSymbolicLink] }.isEmpty,
              "a symbolic link cannot substitute for a reviewed local recording")
        for marker in ["feat.", "ft.", "featuring"] {
            let guest = remote("Studio/01.flac", artist: "Air \(marker) Guest")
            let manual = matches([guest], [first])
            guard let match = manual.first else { check(false, "guest credit kept for review"); continue }
            let pair = [match, b]
            check(!Detector.canDeleteTogether(pair) &&
                  Detector.deletionTargets(match, rest: [b], current: pair, batch: true).isEmpty &&
                  Detector.deletionTargets(match, rest: [b], current: pair, batch: false) == [match],
                  "\(marker) credit allows individual review and deletion of only that one download")
        }
        let unknownAlbum = matches([studio], [local("legacy", album: "Unknown Album")])
        let rootOnly = matches([remote("01.flac", album: "Music")], [first])
        check(unknownAlbum.count == 1 && rootOnly.count == 1 &&
              !Detector.canDeleteTogether(unknownAlbum) && !Detector.canDeleteTogether(rootOnly),
              "a placeholder album or the share root cannot authorize batch deletion")
        let alias = matches([remote("Studio/Cafe.flac", title: "Cafe")], [local("accent", title: "Café")])
        check(alias.count == 1 && !Detector.canDeleteTogether(alias),
              "folded spellings remain reviewable without authorizing batch deletion")
    }

    @MainActor static func main() async {
        let store = WebDavStore.shared
        let bridge = WebDavBridge.shared
        func begin(_ force: Bool = true) async -> (Task<Void, Never>, WebDavBridge.Listing) {
            let task = Task { await store.load(force: force) }
            for _ in 0..<3000 {
                if !bridge.replies.isEmpty { return (task, bridge.replies.removeFirst()) }
                await Task.yield()
            }
            fatalError("The store refused a new listing")
        }
        var failures: [String] = []
        func check(_ condition: Bool, _ description: String) {
            print((condition ? "PASS " : "FAIL ") + description)
            if !condition { failures.append(description) }
        }
        verifyConflicts(check)
        let alternate = "http://127.0.0.1:8081/Music/Bj%C3%B6rk.flac"
        let refused = "GET /Music/Bj%C3%B6rk.flac 401 alternate anonymous\n"
        check(WebDavRequestEvidence.sawAnonymousRefusal(of: alternate, in: refused),
              "anonymous request is identified by resource and host")
        check(!WebDavRequestEvidence.sawAnonymousRefusal(of: alternate, in:
              "PROPFIND /Music 401 primary provided\nGET /Music/different.jpg 401 alternate anonymous\n"),
              "unrelated refusals cannot satisfy the alternate-host check")
        check(!WebDavRequestEvidence.sawAnonymousRefusal(of: alternate, in:
              refused + "GET /Music/Bj%C3%B6rk.flac 401 alternate provided\n"),
              "one anonymous refusal cannot hide a request with a credential")
        if CommandLine.arguments.dropFirst().first == "--conflicts-only" {
            if !failures.isEmpty { exit(1) }
            return
        }
        store.save(url: "https://a.invalid", username: "one", password: nil)
        let albums = WebDavStore.group([
            Song(videoId: "webdav:https://a.invalid/a/Live/01.mp3", albumName: "Live"),
            Song(videoId: "webdav:https://a.invalid/b/Live/01.mp3", albumName: "Live"),
            Song(videoId: "webdav:https://a.invalid/a/Live/02.mp3?key=x/y", albumName: "Live")
        ])
        check(albums.map(\.songs.count).sorted() == [1, 2], "same-named folders remain separate albums")
        check(!store.canUpload(path: "https://a.invalid/file.mp3", id: "file") &&
              !store.canUpload(path: "file.mp3", id: "file"), "uploads require a local absolute path")
        bridge.canReadCredential = false
        check(!store.canUpload(path: "/clip.mp3", id: "file"), "a locked Keychain cannot enable anonymous uploads")
        bridge.canReadCredential = true
        check(store.canUpload(path: "/clip.mp3", id: "file"), "unlocking restores uploads without a settings edit")
        let (beforeForget, forgottenReply) = await begin()
        store.forget()
        forgottenReply([Song(videoId: "old")], nil)
        await beforeForget.value
        check(store.state == .notConfigured && store.trackCount == 0, "disconnect rejects an outstanding successful listing")
        store.save(url: "https://a.invalid", username: "one", password: nil)
        let (beforeSave, previousAccountReply) = await begin()
        store.save(url: "https://a.invalid", username: "two", password: nil)
        let (afterSave, currentAccountReply) = await begin()
        currentAccountReply([Song(videoId:"current")], nil)
        await afterSave.value
        previousAccountReply(nil, URLError(.timedOut))
        await beforeSave.value
        check(store.albums.first?.songs.first?.videoId == "current" && store.state == .loaded,
              "changing account on the same URL ignores the previous account's late error")
        let (older, olderReply) = await begin()
        let (newer, newerReply) = await begin()
        newerReply([], nil)
        await newer.value
        olderReply([Song(videoId:"old")], nil)
        await older.value
        check(store.state == .empty && store.albums.isEmpty, "pull-to-refresh wins over an older successful listing")
        bridge.replyWithEmptyListing = true
        await store.load()
        check(bridge.immediateEmptyReplies == 0 && store.state == .empty,
              "passive Replay loads reuse a successful empty listing")
        await store.load(force: true)
        check(bridge.immediateEmptyReplies == 1, "manual refresh rereads a successful empty listing")
        bridge.replyWithEmptyListing = false
        let (leaving, leavingReply) = await begin()
        leaving.cancel()
        leavingReply([Song(videoId:"current")], nil)
        await leaving.value
        check(store.state != .loading, "a completed listing cannot leave a cancelled view spinning")
        let revision = store.configurationRevision
        let (changes, emitter) = AsyncStream<Void>.makeStream()
        withObservationTracking {
            _ = store.subtitle
            _ = store.isConfigured
        } onChange: { emitter.yield(()) }
        bridge.acceptsCredentialChanges = false
        check(!store.forget() && !store.save(url:"https://b.invalid",username:"three",password:nil)
              && store.configurationRevision == revision && store.state == .loaded,
              "failed credential updates preserve the current share and listing")
        bridge.acceptsCredentialChanges = true
        store.save(url: "https://b.invalid", username: "three", password: nil)
        emitter.finish()
        var observedChange = false
        for await _ in changes { observedChange = true }
        check(observedChange, "connection subtitles and upload controls observe changes saved through the bridge")
        do {
            _ = try await store.upload(path: "/unused", title: "clip", artist: "", expectedConfiguration: revision)
            check(false, "old batch must stop before starting any request")
        } catch {
            check(error.localizedDescription.contains("share changed"), "old batch stops before starting any request")
        }
        let server = URL(string: CommandLine.arguments[1])!
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mp3")
        try! Data([0, 1, 2]).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let local = DownloadedTrack(path: file.path, title: "Café", artist: "Air")
        let matches = WebDavConflictDetector.conflicts(
            remote: [Song(videoId: "Cafe", artist: "Air feat. Guest")], local: [local]
        )
        check(matches.count == 1 && matches.first?.localSize == 3, "conflict detection recognizes an artist with a guest")
        check(WebDavConflictDetector.conflicts(
            remote: [Song(videoId: "Cafe", artist: "Claire"), Song(videoId: "Cafe")], local: [local]
        ).isEmpty, "partial and missing artist names cannot select a download for deletion")
        store.save(url: server.appendingPathComponent("old").absoluteString, username: "", password: nil)
        let conflict = Task {
            try await store.upload(path: file.path, title: "clip", artist: "", refreshAfterUpload: false)
        }
        _ = try! await URLSession.shared.data(from: server.appendingPathComponent("received"))
        store.save(url: server.appendingPathComponent("new").absoluteString, username: "", password: nil)
        _ = try! await URLSession.shared.data(from: server.appendingPathComponent("release"))
        do {
            _ = try await conflict.value
            check(false, "conflict retries must keep their original target")
        } catch {
            check(error.localizedDescription.contains("share changed"), "delayed collision cannot send the file to a different share")
        }
        store.save(url: server.appendingPathComponent("redirect").absoluteString, username: "", password: nil)
        do {
            _ = try await store.upload(path: file.path, title: "clip", artist: "", refreshAfterUpload: false)
            check(false, "a redirected PUT must not report success")
        } catch {
            check(error.localizedDescription.contains("307"), "a redirected PUT fails at the original target")
        }
        store.save(url: server.appendingPathComponent("private").absoluteString, username: "one", password: nil)
        do {
            _ = try await store.upload(path: file.path, title: "clip", artist: "", refreshAfterUpload: false)
            check(false, "a private share cannot upload without a header")
        } catch {
            check(error.localizedDescription.contains("cannot be uploaded"), "missing authorization stops a private upload")
        }
        store.save(url: server.appendingPathComponent("retry").absoluteString, username: "", password: nil)
        do {
            let name = try await store.upload(path: file.path, title: "clip", artist: "", refreshAfterUpload: false)
            _ = try await URLSession.shared.data(from: server.appendingPathComponent("status-read"))
            check(name == "clip (1).mp3", "a conflict on the same share retries a numbered name")
        } catch {
            check(false, "a retry on the original share must finish")
        }
        store.save(url: server.appendingPathComponent("refresh").absoluteString, username: "", password: nil)
        bridge.nextListing = { reply in
            store.save(url: server.appendingPathComponent("new").absoluteString, username: "", password: nil)
            reply([Song(videoId: "old")], nil)
        }
        do {
            _ = try await store.upload(path: file.path, title: "clip", artist: "")
            check(false, "the previous upload must not report success after a switch during refresh")
        } catch {
            check(error.localizedDescription.contains("share changed") && store.trackCount == 0,
                  "a switch during post-upload refresh suppresses the stale result")
        }
        if let conflict = matches.first {
            check(!WebDavConflictDetector.removalCompleted(conflict),
                  "a retained or busy download cannot be reported as deleted")
            try! FileManager.default.removeItem(at: file)
            check(WebDavConflictDetector.removalCompleted(conflict),
                  "a confirmed missing local copy is reported as deleted")
        }
        if !failures.isEmpty { exit(1) }
    }
}
