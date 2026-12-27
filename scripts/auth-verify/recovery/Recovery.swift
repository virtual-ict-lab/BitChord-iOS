import Foundation

@main struct Recovery {
    @MainActor static func main() async {
        let legacy = "ytmusic.cookie", shared = "ytmusic.session.shared"
        let remote = SharedSessionCredential(
            schemaVersion: 1, cookie: "SAPISID=remote", accountName: "Remote", email: "",
            avatarURL: nil, pageId: nil, dataSyncId: nil, authUser: "0", deviceName: "Fixture", createdAt: Date()
        )
        precondition(AuthStore.saveSharedSession(remote))
        SecurityFixture.duplicateOnNextAdd = true
        precondition(AuthStore.save("SAPISID=legacy"))
        precondition(AuthStore.legacyCookie.value == "SAPISID=legacy")

        // A locked account list must not resurrect a stale single-account mirror.
        AccountStore.shared.rows = [
            .init(accountId: "a", cookie: "SAPISID=a", name: "First", email: "", profiles: []),
            .init(accountId: "b", cookie: "SAPISID=b", name: "Active", email: "", profiles: []),
        ]
        SecurityFixture.readFailures["account_sessions"] = errSecInteractionNotAllowed
        let auth = AuthController()
        precondition(!auth.signedIn && auth.restorePending && auth.sharedSessionOffer == nil)
        precondition(Innertube.shared.cookie == nil)
        SecurityFixture.readFailures.removeAll()
        SecurityFixture.items["account_sessions"] = Data([0xff])
        auth.retryPendingRestore()
        precondition(auth.restorePending && !auth.signedIn && Innertube.shared.cookie == nil)
        precondition(SecurityFixture.items.removeValue(forKey: "account_sessions") == Data([0xff]))
        auth.retryPendingRestore()
        precondition(auth.signedIn && !auth.restorePending && auth.accountName == "Active")
        precondition(auth.listeningAs?.id == "b" && Innertube.shared.cookie == "SAPISID=b")
        let epoch = auth.sessionEpoch
        auth.retryPendingRestore()
        precondition(auth.sessionEpoch == epoch)

        // A failed sign-in with the same cookie cannot leave the new page's
        // scope installed, and a simultaneous attempt cannot own the rollback.
        var candidate = SignInCapture(cookie: "SAPISID=b", pageId: "new-page", dataSyncId: nil,
            authUser: "0", visitorData: nil, clientVersion: nil, loggedIn: true)
        let accepted: Bool = await withCheckedContinuation { completion in
            auth.accept(candidate) { completion.resume(returning: $0) }
            var overlap: Bool?
            auth.accept(candidate) { overlap = $0 }
            precondition(overlap == false)
        }
        precondition(!accepted && Innertube.shared.cookie == "SAPISID=b" && Innertube.shared.scope == nil)
        candidate.cookie = "SAPISID=new"
        AuthBridge.shared.valid = true
        AccountStore.shared.refuseRecord = true
        let saved: Bool = await withCheckedContinuation { completion in
            auth.accept(candidate) { completion.resume(returning: $0) }
        }
        precondition(!saved && Innertube.shared.cookie == "SAPISID=b" && auth.listeningAs?.id == "b")
        precondition(AuthStore.legacyCookie.value == "SAPISID=legacy")
        AuthBridge.shared.valid = false
        AccountStore.shared.refuseRecord = false

        // Local failure leaves the existing account and shared copy intact.
        SecurityFixture.deleteFailures[legacy] = errSecInteractionNotAllowed
        auth.signOut()
        precondition(auth.signedIn && auth.accountName == "Active" && !auth.sharedSessionRemovalPending)
        precondition(AuthStore.sharedSession.offer != nil)
        SecurityFixture.deleteFailures.removeAll()
        // Temporary cloud failure must not block local removal. The user can
        // retry it after a relaunch, with no resurfaced prompt in the meantime.
        SecurityFixture.deleteFailures[shared] = errSecNotAvailable
        auth.signOut()
        precondition(auth.signedIn && auth.accountName == "First" && auth.sharedSessionRemovalPending)
        auth.signOut()
        precondition(!auth.signedIn && auth.sharedSessionRemovalPending && AuthStore.legacyCookie.value == nil)
        let cold = AuthController()
        precondition(!cold.loginPresented && cold.sharedSessionOffer == nil && cold.sharedSessionRemovalPending)
        cold.retrySharedSessionRemoval()
        precondition(cold.sharedSessionRemovalPending)
        SecurityFixture.deleteFailures.removeAll()
        cold.retrySharedSessionRemoval()
        precondition(!cold.sharedSessionRemovalPending && AuthStore.sharedSession.offer == nil)
        precondition(AuthStore.saveSharedSession(remote))
        precondition(AuthController().sharedSessionOffer == nil)

        // On a fresh device, both stores must be readable before an adoption
        // prompt. An offer never installs a session without explicit approval.
        fixtureDefaults.removeObject(forKey: "shared_session_sync_suppressed")
        SecurityFixture.readFailures[legacy] = errSecInteractionNotAllowed
        let fresh = AuthController()
        precondition(fresh.restorePending && !fresh.loginPresented)
        SecurityFixture.readFailures = [shared: errSecNotAvailable]
        fresh.retryPendingRestore()
        precondition(fresh.restorePending && !fresh.loginPresented)
        SecurityFixture.readFailures.removeAll()
        fresh.retryPendingRestore()
        precondition(!fresh.restorePending && fresh.loginPresented && fresh.sharedSessionOffer?.cookie == remote.cookie)
        precondition(!fresh.signedIn && Innertube.shared.cookie == nil)
        AuthBridge.shared.valid = true
        let adopted: Bool = await withCheckedContinuation { completion in
            fresh.adoptSharedSessionOffer { completion.resume(returning: $0) }
        }
        precondition(adopted && fresh.signedIn && fresh.sharedSessionOffer == nil)
        precondition(Innertube.shared.cookie == remote.cookie && AuthStore.legacyCookie.value == remote.cookie)
        fresh.noteSessionExpired()
        precondition(fresh.accounts.isEmpty && fresh.accountName == nil && Innertube.shared.cookie == nil)
        AuthBridge.shared.valid = false
        let refused: Bool = await withCheckedContinuation { completion in
            fresh.accept(candidate) { completion.resume(returning: $0) }
        }
        precondition(!refused && !fresh.signedIn && Innertube.shared.cookie == nil)
        precondition(AuthStore.legacyCookie.value == remote.cookie)
        let relaunched = AuthController()
        precondition(relaunched.signedIn && Innertube.shared.cookie == remote.cookie)
        relaunched.signOut()
        precondition(!relaunched.signedIn && !relaunched.sharedSessionRemovalPending && AuthStore.sharedSession.offer == nil)
        print("Swift auth recovery fixture passed")
    }
}
