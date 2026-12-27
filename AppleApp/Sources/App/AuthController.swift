import Foundation
import Observation
import BitChordShared
#if os(iOS)
import UIKit
#endif

/// In-memory sign-in state. The cookie lives in [AuthStore] (Keychain) and
/// is copied into Innertube only through [AuthBridge.applyCookie], which
/// refuses a jar with no SAPISID.
@MainActor @Observable
final class AuthController {
    var signedIn = false
    var accountName: String?
    var accountEmail: String?
    var accountPhotoUrl: String?
    var loginPresented = false
    private(set) var sharedSessionOffer: SharedSessionCredential?
    /// Home/Explore observe this and reload after sign-in / sign-out.
    var sessionEpoch = 0 {
        didSet { PageSession.reset(); LikeStore.shared.clear() }
    }

    private var sessionExpiredObserver: NSObjectProtocol?
    #if os(iOS)
    private var unlockObserver: NSObjectProtocol?
    #endif
    private var acceptingSession = false
    private(set) var restorePending = false
    private(set) var sharedSessionRemovalPending = UserDefaults.standard.bool(forKey: "shared_session_removal_pending") {
        didSet { UserDefaults.standard.set(sharedSessionRemovalPending, forKey: "shared_session_removal_pending") }
    }
    private var sharedSessionPublishingEnabled: Bool {
        !UserDefaults.standard.bool(forKey: "shared_session_sync_suppressed")
    }

    init() {
        // AccountStore reads its encrypted blob during restore. Install the
        // Keychain bridge before the first view (and its feed task) exists.
        SecretStoreWiring.install()
        #if os(iOS)
        unlockObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.retryPendingRestore() }
        }
        #endif
        // Apply the Keychain cookie before the first Home `.task` so the
        // signed-in browse is not raced by a guest fetch.
        restore()
        // A screen whose request came back refused tells us through this
        // notification; the store has already tried its own scope refresh.
        sessionExpiredObserver = NotificationCenter.default.addObserver(
            forName: .sessionExpired, object: nil, queue: .main
        ) { [weak self] _ in
            let generation = AuthBridge.shared.sessionGeneration()
            Task { @MainActor in
                guard PageSession.generation() == generation else { return }
                self?.noteSessionExpired()
            }
        }
    }

    /// An unavailable Keychain, failed verification or expired session.
    var sessionUnavailableReason: String?

    func retryPendingRestore() {
        guard restorePending, !signedIn, !acceptingSession, Innertube.shared.cookie == nil else { return }
        restore()
    }

    private func unavailableStore() {
        restorePending = true
        sessionUnavailableReason = AuthStore.isLocked
            ? "Your session is saved but this device has not been unlocked yet."
            : "Your saved session could not be restored. Sign in again to continue."
    }

    func restore() {
        restorePending = false
        sharedSessionOffer = nil
        sessionUnavailableReason = nil
        guard AccountStore.shared.restore() else {
            // An unavailable account store must not silently select the stale
            // single-account migration cookie.
            unavailableStore()
            return
        }
        // Existing single-account installs only have the legacy cookie. Once a
        // validated account is recorded, the account store becomes authoritative.
        var stored = Innertube.shared.cookie
        if stored == nil {
            let legacy = AuthStore.legacyCookie
            guard legacy.available else { unavailableStore(); return }
            stored = legacy.value
        }
        guard let cookie = stored else {
            guard sharedSessionPublishingEnabled, !sharedSessionRemovalPending else { return }
            let shared = AuthStore.sharedSession
            guard shared.available else { restorePending = true; return }
            if let offer = shared.offer, AuthBridge.shared.hasApiSid(cookieHeader: offer.cookie) {
                sharedSessionOffer = offer
                // RootView already presents the sign-in sheet from this state;
                // YtMusicLoginView presents the explicit adoption choice first.
                loginPresented = true
            }
            return
        }
        guard AuthBridge.shared.applyCookie(cookieHeader: cookie) else {
            // The stored cookie is *kept*.
            //
            // It used to be cleared here, on the reasoning that a jar with no
            // signing secret is worse than none. But a stored cookie is the only
            // evidence that the listener ever signed in, and throwing it away means
            // a refusal costs them the session permanently — the one remedy left
            // is to sign in again, which is the thing they were already doing. So a
            // refusal is reported and the cookie stays, and the next launch tries
            // again with whatever the state was by then.
            //
            // The cost of keeping it is bounded and visible: the app reports
            // itself signed out, so nothing goes out claiming to be signed in. A
            // session that is silently gone is a far worse failure than one that is
            // visibly gone.
            sessionUnavailableReason =
                "Your saved session could not be restored. Sign in again to continue."
            return
        }
        signedIn = true
        sessionEpoch += 1
        refreshAccounts()
        accountName = listeningAs?.displayName
        accountEmail = listeningAs?.email
        accountPhotoUrl = listeningAs?.activeProfile?.avatar
        Task { await refreshAccount() }
    }

    /// The account, pushed to the one place that keeps a copy for anybody else who
    /// wants it.
    ///
    /// Listen Together needs a name and a face for its member rows, and it needs them
    /// on *every* device in the party rather than just this one — so the account has
    /// to travel with a join request rather than each device fetching it. A fetch at
    /// join time would be a visible stall on a LAN-scale feature, so it is cached
    /// here instead and refreshed whenever the account actually changes.
    private func publishAccount() {
        MainActor.assumeIsolated {
            PartyAccountCache.update(
                name: accountName,
                email: accountEmail,
                avatarUrl: accountPhotoUrl
            )
            PartyStore.shared.accountChanged()
        }
    }

    /// Installs a freshly captured session.
    ///
    /// Validate the candidate against the page's chosen identity before writing
    /// it. A rejected jar must never replace a session that already worked.
    ///
    /// The page's own identity is adopted before anything validates it — port of
    /// upstream `onWebSession`. The shell fetch can only ever report the default
    /// channel, and the listener just chose one by hand; validating first and
    /// adopting after would check the wrong identity and store the wrong one.
    /// The screen stays open until `onComplete` fires, so a half-finished channel
    /// chooser can never become a durable broken account.
    func accept(_ session: SignInCapture, onComplete: ((Bool) -> Void)? = nil) {
        // Until validation finishes, the current cookie belongs to a candidate.
        // A second attempt must not use it as the session to roll back to.
        guard !acceptingSession else { onComplete?(false); return }
        let previousCookie = signedIn ? Innertube.shared.cookie : nil
        guard session.loggedIn, session.hasSafeHeaders,
              AuthBridge.shared.hasApiSid(cookieHeader: session.cookie),
              AuthBridge.shared.applyCookie(cookieHeader: session.cookie)
        else {
            // Visible rather than silent: the listener confirmed and the app is
            // not signed in, and saying nothing is what made this look like the
            // sign-in had worked.
            sessionUnavailableReason =
                "Google gave a session this app could not use. Try signing in again."
            onComplete?(false)
            return
        }
        acceptingSession = true
        let finish: (Bool) -> Void = { [weak self] accepted in
            self?.acceptingSession = false
            onComplete?(accepted)
        }
        AuthBridge.shared.adoptSessionScope(
            pageId: session.pageId,
            dataSyncId: session.dataSyncId,
            authUser: session.authUser,
            visitorData: session.visitorData,
            clientVersion: session.clientVersion,
            loggedIn: true
        )
        let generation = PageSession.generation()
        let epoch = sessionEpoch
        AuthBridge.shared.ensureSession(callback: SessionDoneAdapter { ok, _ in
            guard ok else {
                Task { @MainActor in
                    guard self.sessionEpoch == epoch, PageSession.generation() == generation else { finish(false); return }
                    self.restorePreviousSession(cookie: previousCookie)
                    self.sessionUnavailableReason =
                        "Google gave a session this app could not use. Try signing in again."
                    finish(false)
                }
                return
            }
            AccountBridge.shared.account(callback: AccountCallbackAdapter { json, _ in
                Task { @MainActor in
                    guard self.sessionEpoch == epoch, PageSession.generation() == generation else { finish(false); return }
                    guard let json,
                          let info = try? JSONDecoder().decode(AccountInfo.self, from: Data(json.utf8))
                    else {
                        self.restorePreviousSession(cookie: previousCookie)
                        self.sessionUnavailableReason =
                            "Google gave a session this app could not use. Try signing in again."
                        finish(false)
                        return
                    }
                    // The account's own channels are the page's choice, not the
                    // shell's default: the ids come from the confirmed page and
                    // only the display name comes from the server.
                    // Expiry removes identities from the UI. Match the saved
                    // records here so a refreshed cookie replaces the expired
                    // account even when its fallback ID has changed.
                    let stored = AccountStore.shared.accounts().map { AccountSummary($0) }
                    let id = stored.first(where: {
                        !info.email.isEmpty && $0.email.caseInsensitiveCompare(info.email) == .orderedSame
                    })?.id ?? AccountSessionsKt.sessionIdOf(
                        cookie: session.cookie, dataSyncId: session.dataSyncId
                    )
                    let profileId = AccountSessionsKt.profileIdOf(
                        pageId: session.pageId, dataSyncId: session.dataSyncId, name: info.name
                    )
                    let photo = SignInProfilePreview.safeAvatarURL(info.photoUrl)?.absoluteString
                        ?? stored.first { $0.id == id }?.profiles.first { $0.id == profileId }?.avatar
                    guard self.record(account: AccountSummary(
                        id: id,
                        name: info.name,
                        email: info.email,
                        cookie: session.cookie,
                        profiles: [AccountProfile(
                            profileId: profileId,
                            name: info.name,
                            avatar: photo,
                            pageId: session.pageId,
                            dataSyncId: session.dataSyncId,
                            authUser: session.authUser
                        )]
                    )) else {
                        self.restorePreviousSession(cookie: previousCookie)
                        self.sessionUnavailableReason =
                            "Your account was verified, but its session could not be saved. Try again."
                        finish(false)
                        return
                    }
                    // The legacy single-cookie key is a migration mirror. The
                    // validated account store is the source of truth on launch.
                    _ = AuthStore.save(session.cookie)
                    self.sessionUnavailableReason = nil
                    self.restorePending = false
                    self.sharedSessionOffer = nil
                    UserDefaults.standard.removeObject(forKey: "shared_session_sync_suppressed")
                    self.signedIn = true
                    self.sessionEpoch += 1
                    self.accountName = info.name
                    self.accountEmail = info.email
                    self.accountPhotoUrl = photo
                    self.publishAccount()
                    Task { await self.refreshAccount() }
                    finish(true)
                }
            })
        })
    }

    /// Adopts the offered session through the same account/profile validation
    /// as a newly captured sign-in. It is never applied silently at restore.
    func adoptSharedSessionOffer(onComplete: @escaping (Bool) -> Void) {
        guard let offer = sharedSessionOffer, offer.isAdoptable else {
            onComplete(false)
            return
        }
        accept(offer.signInCapture) { [weak self] accepted in
            guard let self else { onComplete(false); return }
            if accepted { self.sharedSessionOffer = nil }
            onComplete(accepted)
        }
    }

    /// Choosing ordinary sign-in dismisses this offer but leaves the remote
    /// item available for a later explicit attempt.
    func dismissSharedSessionOffer() {
        sharedSessionOffer = nil
    }

    private func restorePreviousSession(cookie: String?) {
        // The rejected page may have installed a different scope and visitor
        // for the *same* cookie. Reassigning an equal cookie preserves both.
        _ = AuthBridge.shared.applyCookie(cookieHeader: nil)
        // A refused sign-in after expiry must not reactivate the saved cookie.
        guard let cookie else { return }
        if AccountStore.shared.restore(), Innertube.shared.cookie == cookie { return }
        _ = AuthBridge.shared.applyCookie(cookieHeader: cookie)
        if let previous = listeningAs, previous.cookie == cookie, let profile = previous.activeProfile {
            Innertube.shared.adoptPageScope(
                pageId: profile.pageId, dataSyncId: profile.dataSyncId, authUser: profile.authUser
            )
        } else {
            AuthBridge.shared.clearChannelOverride()
        }
    }

    /// Whether a bridge's failure message is the store's "session is gone"
    /// refusal (`Innertube.AuthenticationException`). Asked of the shared
    /// matcher so the text lives in one place.
    static func isSessionExpired(_ message: String?) -> Bool {
        AuthBridge.shared.isSessionExpired(message: message)
    }

    /// Posts `.sessionExpired` when [error] is the store's session-gone refusal,
    /// so a screen only has to say "this failed" and the auth state follows.
    @discardableResult
    static func reportIfSessionExpired(_ error: Error, message: String? = nil) -> Bool {
        let text = message ?? error.localizedDescription
        guard isSessionExpired(text) else { return false }
        NotificationCenter.default.post(name: .sessionExpired, object: nil)
        return true
    }

    /// A signed-in request was refused because the session itself is over.
    ///
    /// The store has already tried to refresh its scope once on the 401 (see
    /// `Innertube.postMusic`), so this is the terminal answer: report it and go
    /// signed-out, which makes every screen offer a sign-in instead of an error
    /// a retry cannot fix. The stored cookie is kept — it is the only evidence
    /// that the account was ever signed in, and the next launch retries it.
    func noteSessionExpired() {
        guard signedIn else { return }
        _ = AuthBridge.shared.applyCookie(cookieHeader: nil)
        signedIn = false
        accountName = nil
        accountEmail = nil
        accountPhotoUrl = nil
        accounts = []
        listeningAs = nil
        publishAccount()
        Task { await PageRequestCoordinator.shared.invalidate() }
        sessionUnavailableReason = "Your session has expired. Sign in again to continue."
        sessionEpoch += 1
    }

    func signOut() {
        // Upstream's sign-out removes the *account*, not just the session: the
        // credential is what the account is, so forgetting one is the same act.
        // Leaving a stored account behind after "sign out" would let a later
        // sign-in silently resume the old identity.
        guard AuthStore.clear() else {
            sessionUnavailableReason = "The session could not be removed from Keychain. Try again after unlocking this device."
            return
        }
        guard AccountStore.shared.forget(accountId: AccountStore.shared.activeAccount()?.accountId ?? "") else {
            sessionUnavailableReason = "The account could not be removed from Keychain. Try again after unlocking this device."
            return
        }
        // A cloud outage must not keep this device signed in. Suppress offers
        // before deleting, including when a stale item returns from another device.
        UserDefaults.standard.set(true, forKey: "shared_session_sync_suppressed")
        sharedSessionOffer = nil
        restorePending = false
        sessionUnavailableReason = nil
        sharedSessionRemovalPending = !AuthStore.clearSharedSession()
        Task { await PageRequestCoordinator.shared.invalidate() }
        if let remaining = Innertube.shared.cookie {
            _ = AuthStore.save(remaining)
            signedIn = true
            sessionEpoch += 1
            refreshAccounts()
            accountName = listeningAs?.displayName
            accountEmail = listeningAs?.email
            accountPhotoUrl = listeningAs?.activeProfile?.avatar
            publishAccount()
            Task { await refreshAccount() }
            return
        }
        _ = AuthBridge.shared.applyCookie(cookieHeader: nil)
        signedIn = false
        accountName = nil
        accountEmail = nil
        accountPhotoUrl = nil
        sessionEpoch += 1
        accounts = []
        listeningAs = nil
        publishAccount()
    }

    func retrySharedSessionRemoval() {
        guard sharedSessionRemovalPending else { return }
        sharedSessionRemovalPending = !AuthStore.clearSharedSession()
    }

    // ---- Listening as --------------------------------------------------------

    /// The stored accounts, in the order they were added. Bumped by
    /// [sessionEpoch] rather than observed directly: the store is Kotlin and
    /// this is an `@Observable` class, and a second source of truth for "who is
    /// signed in" is precisely the thing that made this feature hard to get
    /// right in the first place.
    private(set) var accounts: [AccountSummary] = []

    /// The YouTube identity currently in effect, if any. Null means the shell's
    /// own default identity, which is the correct answer for a signed-out
    /// listener and for a Google account whose channel list has not been read.
    private(set) var listeningAs: AccountSummary?

    /// Records a signed-in account and selects it.
    @discardableResult
    func record(account: AccountSummary) -> Bool {
        // Built as the shared module's own records rather than passing the Swift
        // value types across: the store persists exactly what it is handed, and
        // a second shape would be a second thing that could disagree about a field.
        let profiles = account.profiles.map { profile in
            YouTubeProfile(
                profileId: profile.id,
                name: profile.name,
                handle: profile.handle,
                avatar: profile.avatar,
                pageId: profile.pageId,
                dataSyncId: profile.dataSyncId,
                authUser: profile.authUser,
                isBrandAccount: false
            )
        }
        let saved = AccountStore.shared.record(
            accountId: account.id,
            cookie: account.cookie,
            name: account.name,
            email: account.email,
            profiles: profiles
        )
        if saved { refreshAccounts() }
        return saved
    }

    /// Selects an identity, for the list UI and for the avatar's swipe.
    ///
    /// Both go through here rather than calling the store, so the account list,
    /// the "listening as" label and the request headers cannot be updated by two
    /// different paths and left disagreeing.
    func select(accountId: String?, profileId: String?) {
        guard signedIn, !acceptingSession, let accountId, let profileId else { return }
        let previous = AccountStore.shared.activeSelection()
        guard AccountStore.shared.selectExisting(accountId: accountId, profileId: profileId)
        else { return }
        refreshAccounts()
        if previous?.account.accountId != AccountStore.shared.activeSelection()?.account.accountId
            || previous?.profile.profileId != AccountStore.shared.activeSelection()?.profile.profileId {
            sessionEpoch += 1
            accountName = listeningAs?.displayName
            accountEmail = listeningAs?.email
            accountPhotoUrl = listeningAs?.activeProfile?.avatar
            publishAccount()
            Task { await refreshAccount() }
        }
    }

    /// Moves to the next or previous identity. False at either end, so a swipe
    /// past the last one does nothing visible rather than wrapping.
    @discardableResult
    func stepProfile(forward: Bool) -> Bool {
        guard signedIn, !acceptingSession else { return false }
        let moved = AccountStore.shared.step(forward: forward)
        if moved {
            refreshAccounts()
            sessionEpoch += 1
            accountName = listeningAs?.displayName
            accountEmail = listeningAs?.email
            accountPhotoUrl = listeningAs?.activeProfile?.avatar
            publishAccount()
            Task { await refreshAccount() }
        }
        return moved
    }

    private func refreshAccounts() {
        let summaries: [AccountSummary] = AccountStore.shared.accounts().map { AccountSummary($0) }
        accounts = summaries
        if let selection = AccountStore.shared.activeSelection(), selection.account.cookie == Innertube.shared.cookie {
            listeningAs = AccountSummary(selection.account, active: selection.profile)
        } else if let active = AccountStore.shared.activeAccount(), active.cookie == Innertube.shared.cookie {
            // An older account may have no channel metadata. Its session can
            // still be active even when it is not the first item in the list.
            listeningAs = AccountSummary(active)
        } else {
            listeningAs = nil
        }
    }

    private func refreshFailed(_ message: String?) {
        // Transport exceptions can contain full URLs. Only the known expiry
        // signal is actionable here, and it must clear the live identity.
        if Self.isSessionExpired(message) {
            noteSessionExpired()
        } else {
            sessionUnavailableReason = "Your saved session could not be verified."
        }
    }

    private func refreshAccount() async {
        let epoch = sessionEpoch
        let generation = PageSession.generation()
        guard signedIn, !acceptingSession,
              Innertube.shared.cookie == listeningAs?.cookie || listeningAs == nil else { return }
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            AuthBridge.shared.ensureSession(callback: SessionDoneAdapter { ok, message in
                guard ok else {
                    Task { @MainActor in
                        if self.sessionEpoch == epoch, PageSession.generation() == generation {
                            self.refreshFailed(message)
                        }
                        cont.resume()
                    }
                    return
                }
                AccountBridge.shared.account(callback: AccountCallbackAdapter { json, message in
                    Task { @MainActor in
                        guard PageSession.generation() == generation else { cont.resume(); return }
                        if self.signedIn, self.sessionEpoch == epoch,
                           let json, let info = try? JSONDecoder().decode(AccountInfo.self, from: Data(json.utf8)) {
                            self.accountName = info.name
                            self.accountEmail = info.email
                            if let photo = SignInProfilePreview.safeAvatarURL(info.photoUrl)?.absoluteString {
                                self.accountPhotoUrl = photo
                                if let selection = self.listeningAs, let profile = selection.activeProfile,
                                   profile.avatar != photo,
                                   AccountStore.shared.updateProfileAvatar(accountId: selection.id, profileId: profile.id, avatar: photo) {
                                    self.refreshAccounts()
                                }
                            }
                            self.sessionUnavailableReason = nil
                            self.publishAccount()
                            self.publishSharedSession(info: info)
                        } else if self.signedIn, self.sessionEpoch == epoch {
                            self.refreshFailed(message)
                        }
                        cont.resume()
                    }
                })
            })
        }
    }

    /// Called only after `ensureSession` and the account request both validate
    /// the current epoch. A stale or refused cookie cannot overwrite the item.
    private func publishSharedSession(info: AccountInfo) {
        guard sharedSessionPublishingEnabled,
              let account = AccountStore.shared.activeAccount(),
              !account.cookie.isEmpty, account.cookie == Innertube.shared.cookie
        else { return }
        let profile = listeningAs?.activeProfile
        let credential = SharedSessionCredential(
            schemaVersion: SharedSessionCredential.currentSchemaVersion,
            cookie: account.cookie,
            accountName: info.name,
            email: info.email,
            avatarURL: SignInProfilePreview.safeAvatarURL(info.photoUrl)?.absoluteString,
            pageId: profile?.pageId,
            dataSyncId: profile?.dataSyncId,
            authUser: profile?.authUser,
            deviceName: Self.localDeviceName,
            createdAt: Date()
        )
        if AuthStore.saveSharedSession(credential), sharedSessionRemovalPending {
            // An explicit subsequent sign-in has replaced the previous item.
            sharedSessionRemovalPending = false
        }
    }

    private static var localDeviceName: String {
        #if os(iOS)
        let name = UIDevice.current.name
        #else
        let name = ProcessInfo.processInfo.hostName
        #endif
        return name.isEmpty ? "This device" : name
    }
}

private final class SessionDoneAdapter: AuthBridgeDoneCallback {
    private let onResult: (Bool, String?) -> Void
    init(onResult: @escaping (Bool, String?) -> Void) { self.onResult = onResult }
    func onResult(ok: Bool, message: String?) { onResult(ok, message) }
}

private final class IdentityDoneAdapter: AuthBridgeIdentityCallback {
    private let onResult: (String?, String?, String?) -> Void
    init(onResult: @escaping (String?, String?, String?) -> Void) { self.onResult = onResult }
    func onResult(pageId: String?, dataSyncId: String?, authUser: String?) {
        onResult(pageId, dataSyncId, authUser)
    }
}

private final class AccountCallbackAdapter: AccountBridgeAccountCallback {
    private let onResult: (String?, String?) -> Void
    init(onResult: @escaping (String?, String?) -> Void) { self.onResult = onResult }
    func onResult(json: String?, message: String?) { onResult(json, message) }
}

private struct AccountInfo: Decodable {
    let name: String
    let email: String
    let photoUrl: String?
}

/// One signed-in Google account and the YouTube identities under it.
///
/// A Swift value rather than a view of the Kotlin record, because the UI needs
/// to compare identities for equality to decide what is selected — and asking a
/// Kotlin data class for that from Swift means two object graphs and an
/// `isEqual` that may or may not be structural.
struct AccountSummary: Identifiable, Hashable {
    let id: String
    let name: String
    let email: String
    let cookie: String
    let profiles: [AccountProfile]

    /// Only set on the summary that represents the current selection, so a list
    /// row and the header avatar can be told apart by identity rather than by
    /// each asking the store again.
    var activeProfileId: String? = nil

    init(_ session: GoogleAccountSession, active: YouTubeProfile? = nil) {
        id = session.accountId
        name = session.name
        email = session.email
        cookie = session.cookie
        profiles = session.profiles.map(AccountProfile.init)
        activeProfileId = (active ?? session.profiles.first)?.profileId
    }

    init(
        id: String, name: String, email: String, cookie: String,
        profiles: [AccountProfile], activeProfileId: String? = nil
    ) {
        self.id = id
        self.name = name
        self.email = email
        self.cookie = cookie
        self.profiles = profiles
        self.activeProfileId = activeProfileId
    }

    /// What to show where a name is wanted. A Google account whose display name
    /// has not been read yet still has an email, and an empty label in a
    /// selector is worse than a rough one.
    var displayName: String {
        if !name.isEmpty { return name }
        if !email.isEmpty { return email }
        return String(id.prefix(8))
    }

    var activeProfile: AccountProfile? {
        profiles.first { $0.id == activeProfileId } ?? profiles.first
    }
}

/// One YouTube identity — a personal channel or a brand channel.
struct AccountProfile: Identifiable, Hashable {
    let id: String
    let name: String
    let handle: String
    let avatar: String?
    let pageId: String?
    let dataSyncId: String?
    let authUser: String?

    init(
        profileId: String, name: String, handle: String = "", avatar: String? = nil,
        pageId: String? = nil, dataSyncId: String? = nil, authUser: String? = nil
    ) {
        id = profileId
        self.name = name
        self.handle = handle
        self.avatar = avatar
        self.pageId = pageId
        self.dataSyncId = dataSyncId
        self.authUser = authUser
    }

    init(_ profile: YouTubeProfile) {
        id = profile.profileId
        name = profile.name
        handle = profile.handle
        avatar = SignInProfilePreview.safeAvatarURL(profile.avatar)?.absoluteString
        pageId = profile.pageId
        dataSyncId = profile.dataSyncId
        authUser = profile.authUser
    }

    var subtitle: String {
        handle.isEmpty ? name : handle
    }
}
