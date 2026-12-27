import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if os(Linux)
extension String { init(localized value: String) { self = value } }
#endif

enum Keychain {
    static func read(_ key: String) -> (value: String?, available: Bool) { (nil, true) }
    static func put(_ key: String, _ value: String?) -> Bool { true }
}
@MainActor final class NetworkQuality { static let shared = NetworkQuality(); var connected = true }
final class PlaybackController {
    var isPlaying = false
    var current: QueueEntry?
    var playGeneration: UInt64 = 1
    var pendingStartGeneration: UInt64?
}
@MainActor final class DownloadStore {
    struct Asset { var managed: Bool; var entry: QueueEntry }
    static let shared = DownloadStore()
    var byPath: [String: Asset] = [:]
    func selectedYouTubeVideoId(for path: String) -> String? { byPath[path]?.entry.id }
    func asset(for entry: QueueEntry) -> Asset? { byPath[entry.source] }
}
enum PartyStore { static func appInvite(in text: String) -> String? { text.hasPrefix("bitchord://party/") ? text : nil } }
enum ListeningPeriod { case thisMonth }
struct ListeningStore {
    static let shared = Self()
    struct Track { let id: String; let title: String; let artist: String; let art: String?; let plays: Int }
    struct Summary { let songs: [Track] }
    func summary(period: ListeningPeriod, includeGenres: Bool) -> Summary { .init(songs: []) }
}

// Test-only adapter: route approved fixture HTTPS origins to the real loopback
// service while preserving the response's public URL. No app TLS policy changes.
private struct ProtocolDelivery: @unchecked Sendable { let loader: FixtureProtocol }
final class FixtureProtocol: URLProtocol {
    static var port = 0
    static let lock = NSLock()
    static var counts: [String: Int] = [:]
    static var failMixOnce = false
    static var loseDeleteResponseOnce = false
    static var deleteRefusal: (Int, String)?
    static var meRefusal: (Int, String)?
    static var delayNextTaste = false
    private var loading: URLSessionDataTask?
    static func count(_ path: String) -> Int { lock.withLock { counts[path, default: 0] } }
    override class func canInit(with request: URLRequest) -> Bool { request.url?.scheme == "https" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let original = request.url!
        var target = URLComponents(url: original, resolvingAgainstBaseURL: false)!
        target.scheme = "http"; target.host = "127.0.0.1"; target.port = Self.port
        let path = target.path
        let (delay, loseResponse, refusal) = Self.lock.withLock {
            Self.counts[path, default: 0] += 1
            let delay = path == "/v1/taste" && Self.delayNextTaste
            let mixLoss = path.hasSuffix("/mix") && Self.failMixOnce
            let deleting = request.httpMethod == "DELETE" && path == "/v1/account"
            let deleteLoss = deleting && Self.loseDeleteResponseOnce
            let reading = request.httpMethod == "GET" && path == "/v1/me"
            let refusal = deleting ? Self.deleteRefusal : (reading ? Self.meRefusal : nil)
            if delay { Self.delayNextTaste = false }
            if mixLoss { Self.failMixOnce = false }
            if deleting { Self.loseDeleteResponseOnce = false; Self.deleteRefusal = nil }
            if reading { Self.meRefusal = nil }
            return (delay, mixLoss || deleteLoss, refusal)
        }
        if let (status, code) = refusal {
            let reply = HTTPURLResponse(url: original, statusCode: status, httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: reply, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: try! JSONEncoder().encode(["error": code]))
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        var forwarding = request; forwarding.url = target.url!
        let forwarded = forwarding, delivery = ProtocolDelivery(loader: self)
        // corelibs runs startLoading on URLSession's coordination queue; a new
        // dataTask must be created off that queue to avoid a synchronous re-entry.
        DispatchQueue.global().asyncAfter(deadline: .now() + (delay ? 0.25 : 0)) { delivery.loader.forward(forwarded, original, loseResponse) }
    }
    private func forward(_ forwarded: URLRequest, _ original: URL, _ loseResponse: Bool) {
        let handle = ProtocolDelivery(loader: self)
        loading = URLSession.shared.dataTask(with: forwarded) { data, response, error in
            let deliver: @Sendable () -> Void = {
                let loader = handle.loader
                if let error { loader.client?.urlProtocol(loader, didFailWithError: error); return }
                if loseResponse { loader.client?.urlProtocol(loader, didFailWithError: URLError(.networkConnectionLost)); return }
                guard let http = response as? HTTPURLResponse else { return }
                let reply = HTTPURLResponse(url: original, statusCode: http.statusCode, httpVersion: "HTTP/1.1",
                                            headerFields: ["Content-Type": "application/json"])!
                loader.client?.urlProtocol(loader, didReceive: reply, cacheStoragePolicy: .notAllowed)
                if let data { loader.client?.urlProtocol(loader, didLoad: data) }
                loader.client?.urlProtocolDidFinishLoading(loader)
            }
            DispatchQueue.global().async(execute: deliver)
        }
        loading?.resume()
    }
    override func stopLoading() { loading?.cancel() }
}

@main struct Checks {
    @MainActor static func main() async throws {
        FixtureProtocol.port = Int(CommandLine.arguments[1])!
        func check(_ condition: Bool, _ label: String) { precondition(condition, label); print("PASS", label) }
        let base = "https://friends.fixture"
        let combined = "e\u{301}"
        check(FriendsAPI.validLabel(String(repeating: combined, count: 24), limit: 48) &&
              !FriendsAPI.validLabel(String(repeating: combined, count: 25), limit: 48),
              "profile limits count Unicode scalars like the server")
        check(!FriendsAPI.validLabel("\u{200D}", limit: 48) &&
              !FriendsAPI.validLabel("a\nb", limit: 48) &&
              FriendsAPI.validLabel("家族 👨‍👧", limit: 48), "profile controls and visible labels agree with the server")
        for bad in ["http://friends.fixture", "https://bob:pw@friends.fixture", "https://friends.fixture/a/../x",
                    "https://friends.fixture/a%2fb", "https://friends.fixture/?token=x", "https://friends.fixture/#x",
                    "https://friends.fixture:", "https://friends.fixture:9999999999999999999999", "https://friends.fixture:0"] {
            check((try? FriendsAPI.endpoint(bad)) == nil, "reject unsafe endpoint")
        }
        let prefix = try FriendsAPI.endpoint("https://FRIENDS.fixture:443/bit/chord/")
        check(prefix.absoluteString == base + "/bit/chord", "canonical separate deployment prefix")
        let x = FriendTrack(id: "abcdEFGhi_1", title: "X", artist: "A", thumbnailURL: "https://private.example/a?secret=x")!
        let y = FriendTrack(id: "abcdEFGhi_2", title: "Y", artist: "B", thumbnailURL: "https://i.ytimg.com/vi/id/default.jpg")!
        let z = FriendTrack(id: "abcdEFGhi_3", title: "Z", artist: "C", thumbnailURL: nil)!
        check(x.thumbnailURL == nil && y.thumbnailURL != nil, "only public catalogue artwork is shared")
        var privateEntry = x.queueEntry(); privateEntry.isLocal = true
        check(FriendTrack(privateEntry) == nil, "saved private tracks are omitted even if their ID looks public")
        var catalogueRow = y.queueEntry(); catalogueRow.source = ""
        check(FriendTrack(catalogueRow)?.id == y.id, "remote Song rows with empty source share their video ID")
        let config = URLSessionConfiguration.ephemeral; config.protocolClasses = [FixtureProtocol.self]
        let client = URLSession(configuration: config)
        let target = URL(string: "https://unrelated.fixture/stolen")!
        var followed = true
        FriendsTransport().urlSession(client, task: client.dataTask(with: URL(string: base)!),
            willPerformHTTPRedirection: HTTPURLResponse(url: URL(string: base)!, statusCode: 307, httpVersion: nil,
                headerFields: ["Location": target.absoluteString])!, newRequest: URLRequest(url: target)) { followed = $0 != nil }
        check(!followed, "credential-bearing requests never follow an external redirect")
        let suite = "FriendsTest-" + UUID().uuidString, suite2 = suite + "B"
        let prefs = UserDefaults(suiteName: suite)!, prefs2 = UserDefaults(suiteName: suite2)!
        defer { prefs.removePersistentDomain(forName: suite); prefs2.removePersistentDomain(forName: suite2) }
        var keyA: [String: String] = [:], keyB: [String: String] = [:], online = true
        var tasteA = [x,y]
        let a = FriendsStore(defaults: prefs, session: client, readSecret: { (keyA[$0], true) }, writeSecret: { keyA[$0] = $1; return true },
                             online: { online }, rankedTaste: { tasteA })
        let b = FriendsStore(defaults: prefs2, session: client, readSecret: { (keyB[$0], true) }, writeSecret: { keyB[$0] = $1; return true },
                             online: { online }, rankedTaste: { [y, x] })
        check(a.configuredEndpoint.isEmpty && b.configuredEndpoint.isEmpty, "fresh installs have no Friends server")
        let player = PlaybackController()
        let filePath = "/private/library/filename.m4a"
        let savedRow = QueueEntry(id: filePath, title: "private filename", artist: "", source: filePath, isLocal: true)
        DownloadStore.shared.byPath[savedRow.source] = .init(managed: true, entry: x.queueEntry())
        player.current = savedRow; player.isPlaying = true
        player.pendingStartGeneration = player.playGeneration
        a.start(controller: player, foreground: true); a.playbackChanged()
        b.start(controller: PlaybackController(), foreground: true)
        check(FixtureProtocol.count("/v1/presence") == 0 && FixtureProtocol.count("/v1/accounts") == 0, "opening the app never opts into a service")
        do {
            try await a.connect(endpoint: base, nickname: String(repeating: combined, count: 25))
            fatalError("overlong nickname accepted")
        } catch FriendsError.input {
            check(FixtureProtocol.count("/v1/accounts") == 0, "invalid nickname rejected before account creation")
        }
        try await a.connect(endpoint: base, nickname: "A"); try await b.connect(endpoint: base, nickname: "B")
        check(a.sharingPresence && a.sharingTaste && b.sharingPresence && b.sharingTaste, "both listening settings default to on")
        let aID = a.account!.id, bID = b.account!.id
        try await a.request(code: b.account!.code); try await b.refresh()
        check(b.requests.map(\.id) == [aID], "code request is visible to its recipient")
        FixtureProtocol.lock.withLock { FixtureProtocol.meRefusal = (503, "database_unavailable") }
        try await b.accept(requesterID: aID)
        check(b.requests.isEmpty && b.errorMessage != nil, "confirmed acceptance clears the request even when the next read fails")
        try await b.refresh(); try await a.refresh()
        check(a.friends.map(\.id) == [bID] && b.friends.map(\.id) == [aID], "accept produces mutual friendship")
        try await a.setSharingPresence(true)
        check(FixtureProtocol.count("/v1/presence") == 0, "a pending start cannot publish a track")
        player.isPlaying = false
        a.playbackChanged()
        check(FixtureProtocol.count("/v1/presence") == 0, "an unsuccessful start leaves presence empty")
        player.isPlaying = true
        player.pendingStartGeneration = nil
        a.playbackChanged()
        try await a.setSharingPresence(true); try await b.refresh()
        check(b.friends.first?.nowPlaying == x, "managed downloaded audio publishes only the matching original catalogue metadata")
        let reads = FixtureProtocol.count("/v1/me")
        online = false; b.networkChanged()
        try await Task.sleep(for: .milliseconds(1_200))
        check(b.friends.first?.id == aID && b.friends.first?.nowPlaying == nil,
              "unconfirmed listening expires offline without removing the friend")
        check(FixtureProtocol.count("/v1/me") == reads, "presence expiry does not issue an HTTP request")
        online = true; b.networkChanged()
        for _ in 0..<100 where b.friends.first?.nowPlaying == nil { try await Task.sleep(for: .milliseconds(10)) }
        check(b.friends.first?.nowPlaying == x, "a successful reconnect refresh restores a friend's current track")
        let sends = FixtureProtocol.count("/v1/presence")
        for _ in 0..<8 { player.current = y.queueEntry(); a.playbackChanged(); player.current = x.queueEntry(); a.playbackChanged() }
        player.isPlaying = false; a.playbackChanged()
        try await Task.sleep(for: .milliseconds(200))
        try await b.refresh()
        check(FixtureProtocol.count("/v1/presence") == sends + 1 && b.friends.first?.nowPlaying == nil,
              "rapid skips collapse and pause clears the last publication immediately")
        for _ in 0..<8 {
            player.isPlaying = true; a.playbackChanged()
            try await Task.sleep(for: .milliseconds(8))
            player.isPlaying = false; a.playbackChanged()
            try await Task.sleep(for: .milliseconds(8))
        }
        check(FixtureProtocol.count("/v1/presence") == sends + 1, "rapid pause and resume never repeat empty presence")
        try await a.setSharingTaste(true); try await b.setSharingTaste(true)
        FixtureProtocol.lock.withLock { FixtureProtocol.failMixOnce = true }
        do { _ = try await a.makeMix(friendID: bID); fatalError("lost response should fail") } catch {}
        let retried = try await a.makeMix(friendID: bID)
        try await b.refresh()
        check(b.mixes.count == 1 && b.mixes.first?.id == retried.id && retried.tracks.count == 2, "ambiguous mix creation retries without duplicates")
        try await a.invite(friendID: bID, link: "bitchord://party/ABC123"); try await b.refresh()
        check(b.invites.first?.fromID == aID, "a private invitation reaches its recipient")
        let beforeExpiry = FixtureProtocol.count("/v1/me")
        online = false; b.networkChanged()
        try await Task.sleep(for: .milliseconds(1_200))
        check(b.invites.isEmpty && FixtureProtocol.count("/v1/me") == beforeExpiry,
              "an offline invitation expires at the server's remaining lifetime without a read")
        online = true; try await b.refresh()
        try await b.dismiss(inviteID: b.invites.first!.id)
        check(b.invites.isEmpty, "dismissal clears the invitation")
        online = false
        let writes = FixtureProtocol.count("/v1/taste")
        do { try await a.setSharingTaste(false); fatalError("expected offline") } catch {}
        check(!a.sharingTaste && FixtureProtocol.count("/v1/taste") == writes, "offline withdrawal disables sharing without sending")
        online = true; a.networkChanged()
        try await Task.sleep(for: .milliseconds(150))
        check(FixtureProtocol.count("/v1/taste") == writes + 1, "withdrawal sends the pending removal when connectivity returns")
        try await a.setSharingTaste(true)
        a.disconnect()
        check(a.account == nil && a.friends.isEmpty && !a.sharingPresence, "disconnect clears displayed state and consent")
        try await Task.sleep(for: .milliseconds(120))
        do { _ = try await b.makeMix(friendID: aID); fatalError("withdrawn taste should be unavailable") }
        catch FriendsError.server(409, "taste_required") { print("PASS online disconnect withdraws the taste used by other friends") }
        try await a.connect(endpoint: base, nickname: "Ignored")
        check(a.account?.id == aID && !a.sharingPresence && !a.sharingTaste, "reconnecting restores the identity and preserves both saved off settings")
        let before = FixtureProtocol.count("/v1/taste")
        FixtureProtocol.lock.withLock { FixtureProtocol.delayNextTaste = true }
        let old = Task { try? await a.setSharingTaste(true) }
        for _ in 0..<60 {
            if FixtureProtocol.count("/v1/taste") > before { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        check(FixtureProtocol.count("/v1/taste") == before + 1, "prior account write is on the wire")
        a.disconnect(); try await a.connect(endpoint: base, nickname: "Ignored")
        tasteA = [z]
        try await a.setSharingTaste(true)
        await old.value
        let fresh = try await b.makeMix(friendID: aID, title: "fresh")
        check(fresh.tracks.contains(z), "previous generation's withdrawal finishes before a new opt-in publication")
        for i in 0..<8 { _ = try await b.makeMix(friendID: aID, title: "Page " + String(i)) }
        try await a.refresh()
        check(a.mixes.count == 8 && a.hasMoreMixes, "inbox offers the next page of shared mixes")
        try await a.loadMoreMixes(); try await a.refresh()
        check(a.mixes.count == 10 && Set(a.mixes.map(\.id)).count == 10 && !a.hasMoreMixes, "older mix page remains readable after a refresh")
        FixtureProtocol.lock.withLock { FixtureProtocol.failMixOnce = true }
        do { _ = try await a.makeMix(friendID: bID, title: "Pending"); fatalError("lost response should fail") } catch {}
        let retry = "friends.\(aID).\(base).mix.\(bID).Pending"
        let separateRetry = "friends.\(aID).https://other.fixture.mix.\(bID).Pending"
        prefs.set("other", forKey: separateRetry)
        check(prefs.string(forKey: retry) != nil, "an unconfirmed named mix remains retryable")
        a.disconnect(); try await a.connect(endpoint: base, nickname: "Ignored")
        check(a.hasMoreMixes, "reconnect starts at the first shared page")
        try await b.remove(friendID: aID)
        try await a.loadMoreMixes()
        check(a.friends.isEmpty && a.mixes.isEmpty && !a.hasMoreMixes,
              "a page fetched after peer removal cannot keep showing previously shared mixes")
        check(a.friends.isEmpty && b.friends.isEmpty && b.mixes.isEmpty, "unfriending removes the relationship and shared mixes")
        for (status, code) in [(403, "unauthorized"), (401, "gateway_denied")] {
            FixtureProtocol.lock.withLock { FixtureProtocol.deleteRefusal = (status, code) }
            do { try await a.deleteAccount(); fatalError("unexpected deletion") }
            catch FriendsError.server(let actual, let reason) { check(actual == status && reason == code, "unconfirmed deletion refusal propagates") }
            check(a.account?.id == aID && !keyA.isEmpty, "a different refusal preserves the device credential")
        }
        FixtureProtocol.lock.withLock { FixtureProtocol.deleteRefusal = (200, "gateway_placeholder") }
        var invalidConfirmation = false
        do { try await a.deleteAccount() } catch FriendsError.invalidResponse { invalidConfirmation = true }
        check(invalidConfirmation && a.account?.id == aID && !keyA.isEmpty,
              "a 200 response without the deletion acknowledgement retains the device credential")
        FixtureProtocol.lock.withLock { FixtureProtocol.loseDeleteResponseOnce = true }
        do { try await a.deleteAccount(); fatalError("deletion response should be lost") } catch {}
        check(a.account?.id == aID && !keyA.isEmpty, "interrupted deletion leaves the device identity available to retry")
        check(prefs.string(forKey: retry) != nil, "interrupted deletion retains the retry record")
        try await a.deleteAccount()
        check(a.account == nil && keyA.isEmpty, "explicit retry after a committed deletion clears the invalid credential")
        check(prefs.string(forKey: retry) == nil && prefs.string(forKey: separateRetry) == "other",
              "deletion clears pending mix titles only for the affected identity and deployment")
        b.disconnect()
        try await b.connect(endpoint: "https://other.fixture", nickname: "Other")
        check(b.account?.id != bID && keyB.count == 2, "another HTTPS deployment receives a separate credential")
        b.disconnect()
        try await b.connect(endpoint: base, nickname: "Ignored")
        check(b.account?.id == bID, "switching back always restores the original deployment identity")
        FixtureProtocol.lock.withLock { FixtureProtocol.meRefusal = (401, "unauthorized") }
        do { try await b.refresh(); fatalError("expected rejected read") } catch FriendsError.server(401, "unauthorized") {}
        check(b.account?.id == bID && keyB.count == 2, "an ordinary failed read never deletes the saved identity")
        b.disconnect()
        for (status, code) in [(403, "unauthorized"), (401, "gateway_denied")] {
            FixtureProtocol.lock.withLock { FixtureProtocol.meRefusal = (status, code) }
            do { try await b.connect(endpoint: base, nickname: "Ignored"); fatalError("expected rejected reconnect") }
            catch FriendsError.server(let actual, let reason) {
                check(actual == status && reason == code, "reconnect reports a gateway refusal")
            }
            check(b.account == nil && keyB.count == 2, "an ambiguous reconnect refusal retains both stored identities")
        }
        let baseKey = "friends.identity." + base
        let previouslySaved = try JSONDecoder().decode(FriendsCredential.self, from: Data(keyB[baseKey]!.utf8))
        try await FriendsAPI(base: URL(string: base)!, token: previouslySaved.token, session: client).write("DELETE", ["account"])
        do { try await b.connect(endpoint: base, nickname: "Ignored"); fatalError("expected expired token") }
        catch FriendsError.server(401, "unauthorized") {}
        check(b.account == nil && keyB[baseKey] == nil && keyB.count == 1,
              "confirmed invalid credentials on explicit reconnect clear only the affected deployment")
    }
}
