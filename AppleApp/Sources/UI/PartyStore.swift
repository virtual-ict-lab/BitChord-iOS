import SwiftUI
import Observation
import BitChordShared

extension Notification.Name {
    static let partyMembershipDidChange = Notification.Name("BitChordPartyMembershipDidChange")
}

/// Keep the address and the preview together across sheet transitions.
struct PartyJoinPreview {
    let preview: PartyPreview
    let address: String
    let explicitServer: Bool
}

enum PartyFailureMessage: Equatable {
    case catalog(String)
    case server(String)
    case unreachableHost(String)

    func text(in locale: Locale) -> String {
        switch self {
        case .catalog(let message):
            return locale.appCatalogString(message)
        case .server(let message):
            switch message {
            case "This party is full", "That is not a party invite.", "Couldn’t reach the party server.":
                return locale.appCatalogString(message)
            default:
                return message
            }
        case .unreachableHost(let host):
            return String(format: locale.appCatalogString("Couldn’t reach the party server at %@."), locale: locale, host)
        }
    }
}

/// What the Listen Together screen reads, as one observable value.
///
/// # Why this exists rather than the views calling the coordinator
///
/// `PartyCoordinator` publishes its state through a callback, because a Kotlin
/// `StateFlow` is not something a SwiftUI view can observe: it is not an
/// `Observable`, and there is no subscription a view can make. So the one owner
/// pushes, this stores, and the views read a property that Observation can see
/// change. The same shape as every other Kotlin-to-Swift bridge in this app.
///
/// This is the *only* place a `PartyState` becomes a Swift value, which is what makes
/// the two sides impossible to disagree about: there is one copy, and the player
/// binding reads the same coordinator.
@MainActor
@Observable
final class PartyStore {

    /// The party, as this device understands it.
    ///
    /// Seeded from the coordinator rather than defaulted to a fresh `PartyState`, so
    /// a screen that appears after a party is already live shows the party instead of
    /// an empty one for a frame. Kotlin's defaults are not bridged to Swift
    /// synthesised defaults, so this is the real value read at construction.
    private(set) var state: PartyState = PartyCoordinator.shared.session.current {
        didSet {
            guard oldValue.inParty != state.inParty else { return }
            NotificationCenter.default.post(name: .partyMembershipDidChange, object: nil)
        }
    }

    /// Which server answered, and how fast. Drives the line under the address.
    ///
    /// Nil until something has been resolved, rather than a fabricated "unconfigured"
    /// answer: nothing has been probed yet, and a connection state that claims to
    /// know would be the one thing on this screen making a statement it cannot back.
    private(set) var server: ServerChoice?

    /// Whether a call to the server is in flight. Every button that reaches the
    /// server is disabled on this, because a button that appears to work and does
    /// nothing is worse than one that is briefly greyed.
    private(set) var busy = false

    /// Why the last attempt from a sheet did not work.
    ///
    /// Held here rather than read off `state.error` because a sheet covers the bottom
    /// of the screen and a line of red *underneath* it is a line nobody sees. This is
    /// why "no party with that code" used to read as a button that did nothing.
    var failure: PartyFailureMessage?

    /// The signed-in account's face, for the landing page and the join sheet.
    private(set) var avatarUrl: String?

    /// The binding to this device's player.
    ///
    /// Held here rather than started by each view, because membership is what starts
    /// it and membership is not a view's business: a party that ended because the
    /// screen was dismissed would be the worst of both features.
    @ObservationIgnored private var playerBinding: PartySync?

    private(set) var displayedMembership: PartyMembership? = PartyCoordinator.shared.membership

    /// Whether a server has been resolved and answered.
    var serverAnswered: Bool {
        guard let server else { return false }
        return server.connection is ServerConnectionCustomOnline
            || server.connection is ServerConnectionDefaultOnline
    }

    /// Install a state directly, for a check that needs a party that does not exist.
    ///
    /// Narrow on purpose. The real state arrives through [install]'s callback, and
    /// every screen reads it from there; this exists so a check can put the screen in
    /// a state a real server is slow to produce — a full party, a refused one, an
    /// unmeasured clock — without waiting for one.
    ///
    /// The latch matters and is the whole reason this is a method rather than a plain
    /// property write. A screen's `.task` calls `syncFromCoordinator()` when it
    /// appears, which is right in the app and wrong here: it would read the real
    /// coordinator — empty, because this check never joined a party — and wipe the
    /// state that was just installed. So once a state is installed this one sticks
    /// until it is replaced, and the screen renders the state the check asked for.
    func setForCheck(_ state: PartyState, code: String) {
        self.state = state
        self.checkCode = code
        self.checkStateInstalled = true
    }

    @ObservationIgnored private var checkCode = ""
    @ObservationIgnored private var checkStateInstalled = false

    /// Registered once. See `install`.
    private static var installed = false

    // MARK: - Wiring

    /// Hand the party a player to follow, or take it away with nil.
    func attach(player: PartySync?) {
        playerBinding = player
        reconcilePlayerBinding()
    }

    /// Start or stop following, to match the party.
    ///
    /// Driven by membership rather than by a frame, and checked on every publish,
    /// because a session ends in three ways — the listener leaves, the server sends a
    /// `bye`, and the process starts — and only the first two of those are visible
    /// from here.
    private func reconcilePlayerBinding() {
        if PartyCoordinator.shared.membership != nil {
            playerBinding?.start()
        } else {
            playerBinding?.stop()
        }
    }

    /// Attach the store to the coordinator, once per process.
    ///
    /// The platform pieces the coordinator cannot supply for itself — the monotonic
    /// clock, and somewhere to push state — are set here rather than in the app's
    /// launch task, so that nothing which reaches the coordinator before this runs
    /// can read a clock of zero and believe it.
    static func install() {
        guard !installed else { return }
        installed = true
        PartyCoordinator.shared.localNowMs = { KotlinLong(value: PartySocket.localNowMs()) }
        PartyCoordinator.shared.onStateChanged = { _ in
            Task { @MainActor in
                // A callback can arrive after a leave or join. Read the state
                // and its membership together when this task actually runs.
                shared.refreshPartySnapshot()
            }
        }
        shared.syncFromCoordinator()
    }

    static let shared = PartyStore()

    /// Pull everything the coordinator holds, for a screen that has just appeared.
    func syncFromCoordinator() {
        if checkStateInstalled { return }
        if let value = PartyCoordinator.shared.server.value as? ServerChoice { server = value }
        avatarUrl = PartyAccountCache.avatarUrl
        refreshPartySnapshot()
    }

    private func refreshPartySnapshot() {
        let coordinator = PartyCoordinator.shared
        if let choice = coordinator.server.value as? ServerChoice, choice !== server { server = choice }
        let membership = coordinator.membership
        let snapshot = coordinator.session.current
        guard coordinator.membership === membership else { return }
        displayedMembership = membership
        state = snapshot
        syncBusyFromCoordinator()
        reconcilePlayerBinding()
    }

    private func syncBusyFromCoordinator() {
        if let value = PartyCoordinator.shared.busy.value as? Bool, value != busy {
            busy = value
        }
    }

    /// Told by the app when the signed-in account changes.
    func accountChanged() {
        let account = PartyAccountCache.account
        avatarUrl = account?.avatarUrl
        AppSettings.shared.setPartyAccount(
            value: account.map {
                PartyAccount(name: $0.name, email: $0.email, avatarUrl: $0.avatarUrl)
            }
        )
    }

    // MARK: - Reading

    /// Where the party is right now, on this device's clock.
    ///
    /// Recomputed on read rather than held, because it is a function of the clock
    /// and the last anchor: hold it and it goes stale between the frames that would
    /// refresh it, and two devices a second apart would show two numbers.
    var partyPositionMs: Int64? {
        let session = PartyCoordinator.shared.session
        let playback = session.current.playback
        guard playback.track != nil, !playback.isPlaying || session.current.clockSynced else { return nil }
        return session.correctedPosition(playback: playback, localNowMs: PartySocket.localNowMs())
    }

    /// True when the listener or the build has provided a party server.
    var hasServer: Bool {
        let address = PartyCoordinator.shared.defaultServer()
        return !address.isEmpty && serverProblem(address) == nil
    }

    /// The party code, or empty when this device is not in one.
    ///
    /// Read off the session rather than the membership, because the code is what the
    /// party calls itself and it stays the same for as long as this device is in it —
    /// whereas the membership is a credential that is dropped the moment the session
    /// ends, and a code that vanished at the same moment would take the share sheet's
    /// contents with it.
    var code: String {
        let live = PartyCoordinator.shared.session.code
        return live.isEmpty ? checkCode : live
    }

    var inParty: Bool { state.inParty }

    var isHost: Bool { state.isHost }

    /// Whether a frame has arrived, as opposed to merely having joined.
    ///
    /// The one distinction the screen draws: before the welcome there is no party to
    /// describe, so everything party-shaped is still empty and saying "reconnecting"
    /// would be describing a socket that has not had its first chance yet.
    var isLive: Bool { state.connection == PartyConnection.live }

    /// The signed-in account's name, for the join sheet's default.
    var accountName: String { PartyAccountCache.account?.name ?? "" }

    /// What to put in the nickname field, and the default for a create or join.
    ///
    /// The stored nickname wins over the account's name, because a listener who has
    /// chosen what to be called in a party means it every time rather than once.
    var nickname: String {
        let stored = PlatformSettings.shared.getString(key: "listen_together_nickname", default: "")
        return stored.isEmpty ? accountName : stored
    }

    func setNickname(_ value: String) {
        AppSettings.shared.setListenTogetherNickname(value: value)
    }

    /// QR codes can open the native scheme directly.
    var inviteLink: URL? { PartyCoordinator.shared.inviteLink().flatMap { URL(string: $0) } }

    var shareInviteLink: URL? {
        guard let direct = inviteLink else { return nil }
        guard let page = PartyInvitePage.configured,
              let invite = JamInviteLink.shared.parseInvite(value: direct.absoluteString) else { return direct }
        return page.shareURL(code: invite.code, server: invite.serverUrl) ?? direct
    }

    static func appInvite(in message: String) -> String? {
        var found: String?
        for raw in JamInviteLink.shared.messageUrls(value: message) {
            let converted = PartyInvitePage.configured?.appLink(from: raw) {
                PartyCoordinator.shared.serverProblem(raw: $0) == nil
            }
            guard let link = converted ?? JamInviteLink.shared.linkInMessage(value: raw),
                  let invite = JamInviteLink.shared.parseInvite(value: link) else { continue }
            let canonical: String
            if let server = invite.serverUrl {
                guard let appLink = JamInviteLink.shared.appLink(code: invite.code, serverUrl: server) else { continue }
                canonical = appLink
            } else {
                canonical = "bitchord://party/" + invite.code
            }
            if let found, found != canonical { return nil }
            found = canonical
        }
        return found
    }

    // MARK: - The server

    /// The listener's own address, or empty. Never the build's default.
    var configuredServer: String {
        PlatformSettings.shared.getString(key: "listen_together_server", default: "")
    }

    func setConfiguredServer(_ value: String) {
        AppSettings.shared.setListenTogetherServer(value: value)
    }

    /// Whether an address is usable, and what is wrong with it if not.
    func serverProblem(_ raw: String) -> String? { PartyCoordinator.shared.serverProblem(raw: raw) }

    func testServer(_ address: String) async -> ServerChoice? {
        await withCheckedContinuation { continuation in
            PartyCoordinator.shared.testServer(address: address) { choice, _ in
                continuation.resume(returning: choice)
            }
        }
    }

    func resolveServer() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            PartyCoordinator.shared.resolveServer { _ in
                Task { @MainActor in
                    self.syncFromCoordinator()
                    continuation.resume()
                }
            }
        }
    }

    // MARK: - Joining and leaving

    func create(nickname: String, autoplay: Bool, maxMembers: Int32 = 5) async throws {
        try Task.checkCancellation()
        setNickname(nickname)
        failure = nil
        _ = try await createMembership(nickname: nickname, autoplay: autoplay, maxMembers: maxMembers)
    }

    func join(code: String, nickname: String, expectedServer: String) async throws {
        try Task.checkCancellation()
        setNickname(nickname)
        do {
            _ = try await joinMembership(code: code, nickname: nickname, expectedServer: expectedServer)
            failure = nil
        } catch {
            failure = Self.describe(error)
            throw error
        }
    }

    func joinInvite(link: String, nickname: String) async throws {
        try Task.checkCancellation()
        setNickname(nickname)
        do {
            _ = try await joinInviteMembership(link: link, nickname: nickname)
            failure = nil
        } catch {
            failure = Self.describe(error)
            throw error
        }
    }

    /// Look a party up without joining it.
    ///
    /// Both doors in — a tapped link and six characters typed — come through here, so
    /// what the listener agrees to is the same picture either way.
    func preview(code: String, server: String? = nil) async throws -> PartyJoinPreview {
        // The awaiting view may start its next lookup before the publish callback is delivered.
        defer { syncBusyFromCoordinator() }
        try Task.checkCancellation()
        let address = server ?? PartyCoordinator.shared.defaultServer()
        let value = try await previewParty(code: code, server: address)
        try Task.checkCancellation()
        failure = nil
        return PartyJoinPreview(preview: value, address: address, explicitServer: server != nil)
    }

    func leave() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            PartyCoordinator.shared.leave { _ in
                Task { @MainActor in
                    self.syncFromCoordinator()
                    continuation.resume()
                }
            }
        }
        failure = nil
    }

    // MARK: - Controls

    private func isCurrentRoom(_ displayed: PartyMembership?) -> Bool {
        guard let displayed else { return false }
        return PartyCoordinator.shared.membership === displayed
    }

    func sendTransport(_ command: PartySync.Command, from displayed: PartyMembership?) {
        guard isCurrentRoom(displayed) else { return }
        _ = playerBinding?.handle(command)
    }

    func seek(toMs ms: Int64) { PartyCoordinator.shared.seek(positionMs: ms) }
    func setMaxMembers(_ count: Int32) { PartyCoordinator.shared.setMaxMembers(count: count) }
    func setHostOnlyControl(_ on: Bool) { PartyCoordinator.shared.setHostOnlyControl(enabled: on) }
    func kick(_ memberId: String) { PartyCoordinator.shared.kick(memberId: memberId) }
    func removeFromPartyQueue(_ displayed: PartyQueue, at index: Int, from membership: PartyMembership?) -> String? {
        let coordinator = PartyCoordinator.shared
        let current = coordinator.session.current
        guard isCurrentRoom(membership), current.connection == .live else {
            return "Connecting to the party"
        }
        guard current.canControl else { return "Only the host can change the music" }
        guard displayed.seq == current.queue.seq, current.queue.seq == current.playback.queueSeq,
              displayed.items.indices.contains(index), current.queue.items.indices.contains(index),
              displayed.items[index].videoId == current.queue.items[index].videoId else {
            return "The party queue changed. Try again."
        }
        guard Int(current.playback.queueIndex) != index else { return "This song is playing now." }

        let videoID = current.queue.items[index].videoId
        // The server deletes the first occurrence for this video ID.
        guard current.queue.items.filter({ $0.videoId == videoID }).count == 1 else {
            return "This song is in the queue more than once. The server can’t remove a specific copy."
        }
        guard coordinator.queueRemove(videoId: videoID) else { return "Connecting to the party" }
        return nil
    }

    func playInParty(_ queue: PartyQueue, at index: Int, from membership: PartyMembership?) -> Bool {
        guard isCurrentRoom(membership) else { return false }
        return playerBinding?.playFromQueue(queue, at: index) ?? false
    }

    // MARK: - Errors

    /// A sentence to show, from whatever came back.
    ///
    /// The server's own message when it sent one, because it is the only party that
    /// knows why it said no; otherwise a plain statement of what failed, never the
    /// raw error — which on a network failure is a URL, a host name and a stack of
    /// framework text, and a party server's address is not something to put in front
    /// of a listener.
    static func describe(_ error: Error) -> PartyFailureMessage {
        let ns = error as NSError
        if ns.domain == "KotlinException" {
            let said = ns.localizedDescription
            if !said.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return .server(said) }
        }
        if let url = ns.userInfo[NSURLErrorFailingURLErrorKey] as? URL,
           let host = url.host(), !host.isEmpty {
            return .unreachableHost(host)
        }
        return .catalog("Couldn’t reach the party server.")
    }
}

// MARK: - Bridging the suspending calls

/// Kotlin suspend functions arrive in Swift as completion handlers, and a party call
/// is awaited from a view rather than from a callback. These three keep the
/// continuation in one place instead of at every call site, and are the reason the
/// store's methods above read as ordinary `async` ones.
///
/// Each resumes exactly once and never resumes with a failure: the caller catches, and
/// `describe` is given the error to turn into a sentence.

private func createMembership(nickname: String, autoplay: Bool, maxMembers: Int32) async throws -> PartyMembership {
    try await withCheckedThrowingContinuation { continuation in
        PartyCoordinator.shared.create(nickname: nickname, autoplay: autoplay, maxMembers: maxMembers) { value, error in
            if let error { continuation.resume(throwing: error) }
            else if let value { continuation.resume(returning: value) }
            else { continuation.resume(throwing: PartyStoreError.noValue) }
        }
    }
}

private func joinMembership(code: String, nickname: String, expectedServer: String) async throws -> PartyMembership {
    try await withCheckedThrowingContinuation { continuation in
        PartyCoordinator.shared.join(code: code, nickname: nickname, expectedServer: expectedServer) { value, error in
            if let error { continuation.resume(throwing: error) }
            else if let value { continuation.resume(returning: value) }
            else { continuation.resume(throwing: PartyStoreError.noValue) }
        }
    }
}

private func joinInviteMembership(link: String, nickname: String) async throws -> PartyMembership {
    try await withCheckedThrowingContinuation { continuation in
        PartyCoordinator.shared.joinInvite(link: link, nickname: nickname) { value, error in
            if let error { continuation.resume(throwing: error) }
            else if let value { continuation.resume(returning: value) }
            else { continuation.resume(throwing: PartyStoreError.noValue) }
        }
    }
}

private func previewParty(code: String, server: String?) async throws -> PartyPreview {
    try await withCheckedThrowingContinuation { continuation in
        PartyCoordinator.shared.preview(code: code, server: server) { value, error in
            if let error { continuation.resume(throwing: error) }
            else if let value { continuation.resume(returning: value) }
            else { continuation.resume(throwing: PartyStoreError.noValue) }
        }
    }
}

enum PartyStoreError: Error {
    /// A call that reported neither a value nor a reason.
    ///
    /// Its own case rather than a fabricated error, so it can never be mistaken for
    /// something the server said.
    case noValue
}

// MARK: - The account, and the queue

/// The signed-in account, kept in one place because two features now want it and
/// neither should own it.
enum PartyAccountCache {
    private static var stored: PartyAccountCacheValue?

    struct PartyAccountCacheValue {
        let name: String
        let email: String
        let avatarUrl: String?
    }

    static var account: PartyAccountCacheValue? { stored }

    static var avatarUrl: String? { stored?.avatarUrl }

    static func update(name: String?, email: String?, avatarUrl: String?) {
        guard let name, !name.isEmpty else {
            stored = nil
            return
        }
        stored = PartyAccountCacheValue(
            name: name,
            email: email ?? "",
            avatarUrl: avatarUrl.flatMap { $0.hasPrefix("http") ? $0 : nil }
        )
    }
}

/// Artwork supplied by a party is remote media. Never interpret it as a
/// local-library reference, file URL or URL containing user credentials.
enum PartyArtwork {
    static func url(_ raw: String?) -> URL? {
        guard let raw, let url = URL(string: raw), let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http", url.host?.isEmpty == false,
              url.user == nil, url.password == nil else { return nil }
        return url
    }
}

extension QueueEntry {
    /// This queue entry as the party describes a track.
    ///
    /// `PartyTrack` is deliberately not `Song`: a party shares *which* track and
    /// where the playhead is, never how a device gets the audio. Two people in a party
    /// can be on entirely different sources and still be in the same place in the
    /// same song, and this is what guarantees it — only the identity and the labels
    /// cross.
    func asPartyTrack(videoId: String) -> PartyTrack {
        PartyTrack(
            videoId: videoId,
            title: title,
            artist: artist,
            thumbnailUrl: PartyArtwork.url(presenceArtworkURL).flatMap { $0.scheme == "https" ? $0.absoluteString : nil },
            durationMs: durationMilliseconds.map { KotlinLong(value: $0) },
            fromAutoplay: fromAutoplay
        )
    }

    /// A party track as something this device can play.
    ///
    /// The inverse of `asPartyTrack`, and needed because a queue row arrives as the
    /// party's idea of a track while the player only speaks `QueueEntry`. The source
    /// is `yt:` for the same reason the party's own track carries a video id: this
    /// device resolves it through its own sources, exactly as it would any other song
    /// somebody handed it.
    static func asPartyTrack(_ track: PartyTrack) -> QueueEntry {
        QueueEntry(
            id: track.videoId,
            title: track.title,
            artist: track.artist,
            source: "yt:" + track.videoId,
            thumbnailUrl: PartyArtwork.url(track.thumbnailUrl)?.absoluteString,
            durationText: nil,
            albumName: nil,
            artworkData: nil,
            isLocal: false,
            fromAutoplay: track.fromAutoplay
        )
    }
}
