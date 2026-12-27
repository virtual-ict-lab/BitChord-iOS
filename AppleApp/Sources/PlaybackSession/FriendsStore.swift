import Foundation
import Observation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

@MainActor @Observable
final class FriendsStore {
    static let shared = FriendsStore()
    private(set) var account: FriendsAccount?
    private(set) var friends: [FriendProfile] = []
    private(set) var requests: [FriendRequest] = []
    private(set) var invites: [FriendPartyInvite] = []
    private(set) var mixes: [FriendMix] = []
    private(set) var sharingPresence = false
    private(set) var sharingTaste = false
    private(set) var isBusy = false
    private(set) var errorMessage: String?
    private(set) var configuredEndpoint: String
    private var nextMix: Int64?
    var hasMoreMixes: Bool { nextMix != nil }

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let session: URLSession
    @ObservationIgnored private let readSecret: (String) -> (value: String?, available: Bool)
    @ObservationIgnored private let writeSecret: (String, String?) -> Bool
    @ObservationIgnored private let online: () -> Bool
    @ObservationIgnored private let rankedTaste: () -> [FriendTrack]
    @ObservationIgnored private weak var player: PlaybackController?
    @ObservationIgnored private var foreground = false
    @ObservationIgnored private var base: URL?
    @ObservationIgnored private var credential: FriendsCredential?
    @ObservationIgnored private var generation = UUID()
    @ObservationIgnored private var activeAction: UUID?
    private typealias Refresh = (id: UUID, started: ContinuousClock.Instant, task: Task<FriendsSnapshot, Error>)
    @ObservationIgnored private var refreshFlight: Refresh?
    @ObservationIgnored private var heartbeat: Task<Void, Never>?
    @ObservationIgnored private var publication: Task<Void, Never>?
    @ObservationIgnored private var retiringPublication: Task<Void, Never>?
    @ObservationIgnored private var wake: Task<Void, Never>?
    @ObservationIgnored private var presenceDue: Date?
    @ObservationIgnored private var tasteDue: Date?
    @ObservationIgnored private var lastPresenceAttempt = Date.distantPast
    @ObservationIgnored private var lastWanted: FriendTrack?
    @ObservationIgnored private var sentTaste: [FriendTrack]?
    @ObservationIgnored private var nextTasteCheck = Date.distantPast
    @ObservationIgnored private var lastAutoRefresh = Date.distantPast
    @ObservationIgnored private let rosterFreshness: Duration
    @ObservationIgnored private var rosterDeadline: (started: ContinuousClock.Instant, due: ContinuousClock.Instant)?
    @ObservationIgnored private var rosterExpiry: Task<Void, Never>?
    @ObservationIgnored private var presenceError: Error?
    @ObservationIgnored private var tasteError: Error?
    private static let selectedKey = "friends.activeEndpoint"

    init(defaults: UserDefaults = .standard, session: URLSession = FriendsTransport.session,
         readSecret: @escaping (String) -> (value: String?, available: Bool) = Keychain.read,
         writeSecret: @escaping (String, String?) -> Bool = Keychain.put,
         rosterFreshness: Duration = .seconds(100),
         online: @escaping @MainActor () -> Bool = { NetworkQuality.shared.connected },
         rankedTaste: @escaping @MainActor () -> [FriendTrack] = {
             ListeningStore.shared.summary(period: .thisMonth, includeGenres: false).songs.compactMap { track in
                 guard track.plays > 0 else { return nil }
                 return FriendTrack(id: track.id, title: track.title, artist: track.artist, thumbnailURL: track.art)
             }
         }) {
        self.defaults = defaults; self.session = session; self.readSecret = readSecret; self.writeSecret = writeSecret
        self.online = online; self.rankedTaste = rankedTaste
        self.rosterFreshness = rosterFreshness
        configuredEndpoint = defaults.string(forKey: Self.selectedKey) ?? defaults.string(forKey: "friends.lastEndpoint") ?? ""
    }

    private static func key(_ url: URL) -> String { "friends.identity." + url.absoluteString }
    private func pref(_ name: String) -> String { "friends." + (account?.id ?? "") + "." + (base?.absoluteString ?? "") + "." + name }
    private func discardMixRetries(for id: String, at url: URL) {
        // Retry keys include the recipient and optional mix title. Retain
        // them through a disconnect, but not after the identity is gone.
        let prefix = "friends.\(id).\(url.absoluteString).mix."
        for key in defaults.dictionaryRepresentation().keys where key.hasPrefix(prefix) {
            defaults.removeObject(forKey: key)
        }
    }
    private func mayHave(_ name: String) -> Bool { defaults.bool(forKey: pref(name + ".published")) }
    private func mark(_ name: String, _ value: Bool) { defaults.set(value, forKey: pref(name + ".published")) }
    private func saved(_ url: URL) throws -> FriendsCredential? {
        let item = readSecret(Self.key(url))
        guard item.available else { throw FriendsError.keychain }
        guard let text = item.value else { return nil }
        guard let value = try? JSONDecoder().decode(FriendsCredential.self, from: Data(text.utf8)),
              Self.valid(value) else { throw FriendsError.keychain }
        return value
    }
    private static func valid(_ value: FriendsCredential) -> Bool {
        value.token.utf8.count == 43 && FriendsAPI.safeSegment(value.token) &&
            value.id.utf8.count == 32 && value.id.allSatisfy { $0.isASCII && $0.isHexDigit } &&
            value.code.utf8.count == 10 && FriendsAPI.safeSegment(value.code)
    }
    private func check(_ stamp: UUID) throws { if generation != stamp || Task.isCancelled { throw CancellationError() } }
    private func api() throws -> FriendsAPI {
        guard let base, let credential else { throw FriendsError.disconnected }
        guard online() else { throw FriendsError.offline }
        return .init(base: base, token: credential.token, session: session)
    }
    private func beginAction() throws -> UUID {
        guard activeAction == nil else { throw FriendsError.busy }
        let id = UUID(); activeAction = id; isBusy = true; errorMessage = nil
        return id
    }
    private func finish(_ id: UUID) {
        if activeAction == id { activeAction = nil; isBusy = false }
    }
    private func activate(_ identity: FriendsCredential, at url: URL) {
        base = url; credential = identity; account = identity.account; configuredEndpoint = url.absoluteString
        defaults.set(configuredEndpoint, forKey: Self.selectedKey)
        defaults.set(configuredEndpoint, forKey: "friends.lastEndpoint")
        sharingPresence = defaults.object(forKey: pref("sharePresence")) as? Bool ?? true
        sharingTaste = defaults.object(forKey: pref("shareTaste")) as? Bool ?? true
        lastWanted = currentTrack
        if lastWanted != nil || mayHave("presence") { presenceDue = Date() }
        if sharingTaste || mayHave("taste") { tasteDue = Date() }
        startHeartbeat(); schedulePublication()
    }
    private func restore() {
        guard credential == nil, activeAction == nil, let address = defaults.string(forKey: Self.selectedKey),
              let url = try? FriendsAPI.endpoint(address) else { return }
        do {
            if let identity = try saved(url) { activate(identity, at: url) }
        } catch { errorMessage = error.localizedDescription }
    }
    func start(controller: PlaybackController, foreground: Bool) {
        player = controller
        self.foreground = foreground
        restore()
        startHeartbeat()
        if foreground { autoRefresh() }
    }
    func setForeground(_ active: Bool) {
        let changed = active != foreground
        foreground = active
        if active { expireStaleEntries(); restore() }
        if changed { startHeartbeat(); if active { autoRefresh() } }
    }
    private func autoRefresh() {
        guard credential != nil, online(), Date().timeIntervalSince(lastAutoRefresh) >= 10 else { return }
        lastAutoRefresh = Date()
        Task { try? await refresh() }
    }
    func networkChanged() {
        guard credential != nil else { return }
        expireStaleEntries()
        if online() {
            if sharingPresence && currentTrack != nil || mayHave("presence") { presenceDue = Date() }
            if sharingTaste && sentTaste == nil || !sharingTaste && mayHave("taste") { tasteDue = Date() }
            schedulePublication()
            if foreground { autoRefresh() }
        }
        startHeartbeat()
    }
    func connect(endpoint: String, nickname: String) async throws {
        let url = try FriendsAPI.endpoint(endpoint)
        guard account == nil else {
            guard base == url else { throw FriendsError.busy }
            try await refresh(); return
        }
        let action = try beginAction(), stamp = generation
        defer { finish(action) }
        guard online() else { throw FriendsError.offline }
        let identity: FriendsCredential
        if let previous = try saved(url) {
            let client = FriendsAPI(base: url, token: previous.token, session: session)
            do {
                let started = ContinuousClock.now
                let snapshot: FriendsSnapshot = try await client.read("GET", ["me"])
                try check(stamp)
                guard snapshot.id == previous.id else { throw FriendsError.invalidResponse }
                activate(previous, at: url); apply(snapshot, started: started)
            } catch let error as FriendsError {
                try check(stamp)
                if case .server(401, "unauthorized") = error {
                    guard writeSecret(Self.key(url), nil) else { throw FriendsError.keychain }
                    discardMixRetries(for: previous.id, at: url)
                }
                throw error
            }
            return
        }
        let name = nickname.trimmingCharacters(in: .whitespacesAndNewlines)
        guard FriendsAPI.validLabel(name, limit: 48) else { throw FriendsError.input }
        let client = FriendsAPI(base: url, token: nil, session: session)
        identity = try await client.read("POST", ["accounts"], body: JSONEncoder().encode(["nickname": name]))
        try check(stamp)
        guard Self.valid(identity) else { throw FriendsError.invalidResponse }
        let secret = try JSONEncoder().encode(identity)
        guard writeSecret(Self.key(url), String(decoding: secret, as: UTF8.self)) else {
            if online() { try? await FriendsAPI(base: url, token: identity.token, session: session).write("DELETE", ["account"]) }
            throw FriendsError.keychain
        }
        activate(identity, at: url)
        try await refresh()
    }

    /// A local disconnect keeps the account's device-only credential for reconnect.
    func disconnect() { detach(withdraw: true) }
    private func detach(withdraw: Bool) {
        let prior = publication ?? retiringPublication
        let removeTrack = mayHave("presence"), removeTaste = mayHave("taste")
        if withdraw, let client = try? api(), removeTrack || removeTaste {
            let trackKey = pref("presence.published"), tasteKey = pref("taste.published")
            // Only these final removals are authorized after a local disconnect.
            // Wait for any previous write, and make future publishing wait for us.
            retiringPublication = Task { [defaults, online] in
                await prior?.value
                guard online() else { return }
                if removeTrack, (try? await client.write("PUT", ["presence"], body: Data(#"{"track":null}"#.utf8))) != nil {
                    defaults.set(false, forKey: trackKey)
                }
                if removeTaste, online(), (try? await client.write("PUT", ["taste"], body: Data(#"{"tracks":[]}"#.utf8))) != nil {
                    defaults.set(false, forKey: tasteKey)
                }
            }
        } else { retiringPublication = prior }
        if account != nil {
            defaults.set(false, forKey: pref("sharePresence")); defaults.set(false, forKey: pref("shareTaste"))
        }
        generation = UUID(); activeAction = nil; isBusy = false
        defaults.removeObject(forKey: Self.selectedKey)
        refreshFlight?.task.cancel(); refreshFlight = nil
        heartbeat?.cancel(); heartbeat = nil; wake?.cancel(); wake = nil
        rosterExpiry?.cancel(); rosterExpiry = nil; rosterDeadline = nil
        publication = nil
        presenceDue = nil; tasteDue = nil; sentTaste = nil; lastWanted = nil
        lastPresenceAttempt = .distantPast; nextTasteCheck = .distantPast; lastAutoRefresh = .distantPast
        presenceError = nil; tasteError = nil
        base = nil; credential = nil; account = nil; errorMessage = nil
        friends = []; requests = []; invites = []; mixes = []; nextMix = nil; loadedExtra = false
        sharingPresence = false; sharingTaste = false
    }
    func deleteAccount() async throws {
        let action = try beginAction(), stamp = generation
        defer { finish(action) }
        let client = try api()
        do { try await client.write("DELETE", ["account"]) }
        catch FriendsError.server(401, "unauthorized") {
            // The first DELETE may have committed before its connection dropped.
            // A gateway-generated 401 or any other refusal still propagates.
        }
        try check(stamp)
        let cleared = writeSecret(Self.key(client.base), nil)
        if let credential { discardMixRetries(for: credential.id, at: client.base) }
        mark("presence", false); mark("taste", false)
        detach(withdraw: false)
        if !cleared { throw FriendsError.keychain }
    }

    private func applyRoster(_ snapshot: FriendsSnapshot, started: ContinuousClock.Instant) {
        account = snapshot.account; friends = snapshot.friends; requests = snapshot.requests
        invites = snapshot.invites
        scheduleRosterExpiry(from: started)
    }
    private func apply(_ snapshot: FriendsSnapshot, started: ContinuousClock.Instant) {
        let sameFriends = Set(friends.map(\.id)) == Set(snapshot.friends.map(\.id))
        applyRoster(snapshot, started: started)
        // Preserve the user's place through heartbeat refreshes unless a relationship
        // changed. Unfriending also removes the server's previously shared mixes.
        let previousFirst = mixes.first?.id
        let boundary = snapshot.mixes.last?.id
        if sameFriends, loadedExtra, snapshot.nextMixesBefore != nil,
           let boundary, let index = mixes.firstIndex(where: { $0.id == boundary }),
           previousFirst == snapshot.mixes.first?.id {
            mixes = snapshot.mixes + mixes.dropFirst(index + 1)
        } else {
            mixes = snapshot.mixes; nextMix = snapshot.nextMixesBefore; loadedExtra = false
        }
    }
    @ObservationIgnored private var loadedExtra = false

    /// Use the server's remaining lifetimes, capped at the v1 limits for
    /// older servers. A slow response must not buy additional visibility.
    private func scheduleRosterExpiry(from started: ContinuousClock.Instant) {
        rosterExpiry?.cancel(); rosterExpiry = nil; rosterDeadline = nil
        let now = ContinuousClock.now
        var next: ContinuousClock.Instant?
        func expired(after lifetime: Duration) -> Bool {
            let deadline = started.advanced(by: lifetime)
            guard deadline > now else { return true }
            next = min(next ?? deadline, deadline)
            return false
        }
        for i in friends.indices where friends[i].nowPlaying != nil {
            let friend = friends[i]
            let seconds = min(100, max(0, friend.presenceExpiresIn ?? 100))
            if expired(after: min(.seconds(seconds), rosterFreshness)) {
                friends[i] = .init(id: friend.id, nickname: friend.nickname, nowPlaying: nil, presenceExpiresIn: nil)
                lastAutoRefresh = .distantPast
            }
        }
        let count = invites.count
        invites.removeAll { expired(after: .seconds(min(600, max(0, $0.expiresIn ?? 600)))) }
        if invites.count != count { lastAutoRefresh = .distantPast }
        guard let deadline = next else { return }
        let stamp = generation
        rosterDeadline = (started, deadline)
        rosterExpiry = Task { [weak self] in
            do { try await ContinuousClock().sleep(until: deadline) } catch { return }
            guard let self, self.generation == stamp else { return }
            self.expireStaleEntries()
        }
    }
    private func expireStaleEntries() {
        guard let deadline = rosterDeadline, ContinuousClock.now >= deadline.due else { return }
        scheduleRosterExpiry(from: deadline.started)
    }
    func refresh() async throws {
        let stamp = generation, client = try api()
        let flight: Refresh
        if let pending = refreshFlight { flight = pending }
        else {
            flight = (UUID(), ContinuousClock.now, Task { try await client.read("GET", ["me"]) })
            refreshFlight = flight
        }
        defer { if refreshFlight?.id == flight.id { refreshFlight = nil } }
        let snapshot = try await flight.task.value
        try check(stamp)
        guard snapshot.id == account?.id else { throw FriendsError.invalidResponse }
        if refreshFlight?.id == flight.id { apply(snapshot, started: flight.started); errorMessage = nil }
    }
    func loadMoreMixes() async throws {
        guard let cursor = nextMix else { return }
        let action = try beginAction(), stamp = generation
        defer { finish(action) }
        let originalFriends = Set(friends.map(\.id))
        let started = ContinuousClock.now
        let page: FriendsSnapshot = try await api().read("GET", ["me"], before: cursor)
        try check(stamp)
        guard page.id == account?.id else { throw FriendsError.invalidResponse }
        guard nextMix == cursor, originalFriends == Set(friends.map(\.id)) else { return }
        guard originalFriends == Set(page.friends.map(\.id)) else {
            // The paginated response carries the current roster too. On a
            // relationship change the previously loaded mixes may be gone,
            // even if a network failure prevents reloading the first page.
            refreshFlight?.task.cancel(); refreshFlight = nil
            applyRoster(page, started: started)
            mixes = []; nextMix = nil; loadedExtra = false
            try await refresh()
            return
        }
        let existing = Set(mixes.map(\.id))
        mixes.append(contentsOf: page.mixes.filter { !existing.contains($0.id) })
        loadedExtra = true; nextMix = page.nextMixesBefore
    }
    private func mutation(_ method: String, _ route: [String], _ body: Data? = nil, committed: () -> Void = {}) async throws {
        let action = try beginAction(), stamp = generation
        defer { finish(action) }
        try await api().write(method, route, body: body)
        try check(stamp)
        refreshFlight?.task.cancel(); refreshFlight = nil; loadedExtra = false
        committed()
        // A successful write stays successful if only the subsequent read lost the connection.
        do { try await refresh() } catch { if stamp == generation { errorMessage = error.localizedDescription } }
    }
    func request(code: String) async throws {
        let code = code.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard code.utf8.count == 10, FriendsAPI.safeSegment(code) else { throw FriendsError.input }
        try await mutation("POST", ["requests"], JSONEncoder().encode(["code": code]))
    }
    func accept(requesterID: String) async throws {
        try await mutation("POST", ["requests", requesterID, "accept"], Data("{}".utf8)) { requests.removeAll { $0.id == requesterID } }
    }
    func decline(requesterID: String) async throws {
        try await mutation("POST", ["requests", requesterID, "decline"], Data("{}".utf8)) { requests.removeAll { $0.id == requesterID } }
    }
    func remove(friendID: String) async throws {
        try await mutation("DELETE", ["friends", friendID]) {
            friends.removeAll { $0.id == friendID }; invites.removeAll { $0.fromID == friendID }
            // The service deletes mixes for this relationship. The remaining list
            // arrives on refresh, even if the connection drops after the DELETE.
            mixes = []; nextMix = nil
        }
    }
    func invite(friendID: String, link: String) async throws {
        guard let direct = PartyStore.appInvite(in: link) else { throw FriendsError.input }
        try await mutation("POST", ["friends", friendID, "party"], JSONEncoder().encode(["link": direct]))
    }
    func dismiss(inviteID: String) async throws {
        try await mutation("DELETE", ["invites", inviteID]) { invites.removeAll { $0.id == inviteID } }
    }
    func makeMix(friendID: String, title: String? = nil) async throws -> FriendMix {
        let action = try beginAction(), stamp = generation
        defer { finish(action) }
        let client = try api()
        guard sharingTaste else { throw FriendsError.server(409, "taste_required") }
        let name = title?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard name.map({ $0.isEmpty || FriendsAPI.validLabel($0, limit: 120) }) ?? true,
              FriendsAPI.safeSegment(friendID) else { throw FriendsError.input }
        let key = pref("mix." + friendID + "." + (name ?? ""))
        let requestID = defaults.string(forKey: key) ?? UUID().uuidString
        defaults.set(requestID, forKey: key)
        var payload = ["request_id": requestID]
        if let name, !name.isEmpty { payload["title"] = name }
        let mix: FriendMix
        do { mix = try await client.read("POST", ["friends", friendID, "mix"], body: JSONEncoder().encode(payload)) }
        catch let error as FriendsError {
            try check(stamp)
            if case .server(_, let code) = error, code == "mix_removed" || code == "request_id_conflict" { defaults.removeObject(forKey: key) }
            throw error
        }
        try check(stamp)
        defaults.removeObject(forKey: key)
        refreshFlight?.task.cancel(); refreshFlight = nil
        mixes.removeAll { $0.id == mix.id }; mixes.insert(mix, at: 0)
        return mix
    }

    private var currentTrack: FriendTrack? {
        guard sharingPresence, let player, player.isPlaying,
              player.pendingStartGeneration != player.playGeneration,
              let entry = player.current else { return nil }
        if let song = FriendTrack(entry) { return song }
        guard entry.isLocal, entry.source.hasPrefix("/"),
              let id = DownloadStore.shared.selectedYouTubeVideoId(for: entry.source),
              let asset = DownloadStore.shared.asset(for: entry), asset.managed, asset.entry.id == id else { return nil }
        // Publish catalogue metadata saved for the selected recording, never the
        // local entry's filename, tags, path, or private-library thumbnail.
        return FriendTrack(asset.entry)
    }
    func playbackChanged() {
        guard account != nil, sharingPresence else { return }
        let next = currentTrack
        guard next != lastWanted else { return }
        lastWanted = next
        presenceDue = next == nil ? Date() : max(Date().addingTimeInterval(1.5), lastPresenceAttempt.addingTimeInterval(5))
        schedulePublication(); startHeartbeat()
    }
    func setSharingPresence(_ enabled: Bool) async throws {
        guard account != nil else { throw FriendsError.disconnected }
        sharingPresence = enabled; defaults.set(enabled, forKey: pref("sharePresence"))
        lastWanted = currentTrack; presenceDue = Date(); startHeartbeat()
        presenceError = nil
        try await flushSharing()
        if let presenceError { throw presenceError }
    }
    func setSharingTaste(_ enabled: Bool) async throws {
        guard account != nil else { throw FriendsError.disconnected }
        sharingTaste = enabled; defaults.set(enabled, forKey: pref("shareTaste"))
        tasteDue = Date(); sentTaste = nil
        tasteError = nil
        try await flushSharing()
        if let tasteError { throw tasteError }
    }
    private func flushSharing() async throws {
        guard online() else { throw FriendsError.offline }
        errorMessage = nil
        let stamp = generation
        schedulePublication()
        await publication?.value
        try check(stamp)
    }
    private func startHeartbeat() {
        guard account != nil, online(), foreground || currentTrack != nil else {
            heartbeat?.cancel(); heartbeat = nil; return
        }
        guard heartbeat == nil else { return }
        heartbeat = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(50)) } catch { return }
                guard let self, self.account != nil, self.online() else { return }
                if self.currentTrack != nil && self.presenceDue == nil { self.presenceDue = Date() }
                if self.sharingTaste && self.foreground && Date() >= self.nextTasteCheck { self.tasteDue = Date() }
                self.schedulePublication()
                if self.foreground { try? await self.refresh() }
            }
        }
    }
    private func schedulePublication() {
        wake?.cancel(); wake = nil
        guard account != nil, online(), publication == nil, let due = [presenceDue, tasteDue].compactMap({ $0 }).min() else { return }
        let delay = due.timeIntervalSinceNow
        if delay > 0 {
            wake = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(delay)) } catch { return }
                self?.schedulePublication()
            }
            return
        }
        let stamp = generation, previous = retiringPublication
        retiringPublication = nil
        publication = Task { [weak self] in
            guard let self else { return }
            await previous?.value
            await self.publish(stamp)
            guard stamp == self.generation else { return }
            self.publication = nil; self.schedulePublication()
        }
    }
    private func publish(_ stamp: UUID) async {
        while generation == stamp && online() && !Task.isCancelled {
            let now = Date()
            let presence = presenceDue.map { $0 <= now } ?? false
            guard presence || (tasteDue.map { $0 <= now } ?? false) else { return }
            if presence { presenceDue = nil } else { tasteDue = nil }
            do {
                let client = try api()
                if presence {
                    let track = currentTrack
                    guard track != nil || mayHave("presence") else { continue }
                    let earliest = lastPresenceAttempt.addingTimeInterval(5)
                    if track != nil, earliest > now { presenceDue = earliest; continue }
                    if track != nil { mark("presence", true) }
                    lastPresenceAttempt = now
                    let body = try JSONEncoder().encode(["track": track])
                    try await client.write("PUT", ["presence"], body: body)
                    try check(stamp)
                    presenceError = nil
                    mark("presence", track != nil)
                } else {
                    let sample = sharingTaste ? Array(rankedTaste().prefix(10)) : []
                    nextTasteCheck = now.addingTimeInterval(3600)
                    guard sample != sentTaste, !sample.isEmpty || mayHave("taste") else { continue }
                    if !sample.isEmpty { mark("taste", true) }
                    try await client.write("PUT", ["taste"], body: JSONEncoder().encode(["tracks": sample]))
                    try check(stamp)
                    tasteError = nil
                    sentTaste = sample; mark("taste", !sample.isEmpty)
                }
            } catch {
                guard generation == stamp, !Task.isCancelled else { return }
                errorMessage = error.localizedDescription
                if presence { presenceError = error } else { tasteError = error }
                let retry = Date().addingTimeInterval(50)
                if presence { presenceDue = presenceDue ?? retry } else { tasteDue = tasteDue ?? retry }
            }
        }
    }
}
