import Foundation
import Observation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

struct Song: Equatable {
    let videoId: String
    var title: String { videoId }
    var albumName: String? { nil }
    var thumbnailUrl: String? { nil }
}

final class WebDavBridge {
    static let shared = WebDavBridge()
    var address = ""
    var account = ""
    var acceptsCredentialChanges = true
    typealias Listing = ([Song]?, Error?) -> Void
    @MainActor var replies: [Listing] = []
    var immediateEmptyReplies = 0
    var replyWithEmptyListing = false
    func library(completion: @escaping Listing) {
        if replyWithEmptyListing {
            immediateEmptyReplies += 1
            completion([], nil)
            return
        }
        Task { @MainActor in self.replies.append(completion) }
    }
    func url() -> String { address }
    func username() -> String { account }
    func hasPassword() -> Bool { false }
    func isConfigured() -> Bool { !address.isEmpty }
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
        store.save(url: "https://a.invalid", username: "one", password: nil)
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
        if !failures.isEmpty { exit(1) }
    }
}
