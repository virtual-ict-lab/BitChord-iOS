import Foundation

final class NotificationCount: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func increment() { lock.lock(); defer { lock.unlock() }; count += 1 }
    var value: Int { lock.lock(); defer { lock.unlock() }; return count }
}

@main struct Checks {
    @MainActor static func main() async {
        let firstAccount = PageSession.partition
        let secondAccount = "bitchord-test-" + UUID().uuidString
        defer {
            for account in [firstAccount, secondAccount] {
                UserDefaults.standard.removeObject(forKey: "playlist_removed_occurrences." + account)
            }
        }
        var failures = 0
        func check(_ name: String, _ condition: Bool) {
            print("\(condition ? "PASS" : "FAIL"): \(name)")
            if !condition { failures += 1 }
        }
        func drainArtworkCallback() async {
            await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
        }
        func emptyActivities(_ payload: String?) -> Bool {
            guard let payload, let data = payload.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let d = object["d"] as? [String: Any], let activities = d["activities"] as? [Any]
            else { return false }
            return (object["op"] as? Int) == 3 && activities.isEmpty
        }
        let gateway = DiscordGateway()
        var rejectedRedirect = false
        gateway.urlSession(URLSession(configuration: .ephemeral, delegate: gateway, delegateQueue: .main),
                           task: URLSessionTask(), willPerformHTTPRedirection: HTTPURLResponse(),
                           newRequest: URLRequest()) { rejectedRedirect = $0 == nil }
        check("session handshake rejects redirection", rejectedRedirect)
        gateway.connect(token: "inactive-fixture")
        check("old settings cannot grant permission at launch", URLSession.sockets.isEmpty)
        let defaultsName = "app.bitchord.consent-test." + UUID().uuidString
        let prefs = UserDefaults(suiteName: defaultsName)!
        let consent = DiscordSession(defaults: prefs)
        defer { prefs.removePersistentDomain(forName: defaultsName) }
        let savedKeys = ["discord_token", "discord_username", "discord_name", "discord_avatar"]
        for key in savedKeys { prefs.set("fixture", forKey: key) }
        prefs.set(true, forKey: "discord_rpc_enabled")
        prefs.set(42, forKey: "unrelated")
        var credentialWrites = 0
        consent.refreshSignIn()
        check("old switch and credentials cannot replace first consent",
              !consent.hasConsented && consent.begin() == nil && !consent.restoreIfNeeded() &&
              !consent.reconnect() && Keychain.reads == 0 && URLSession.sockets.isEmpty)
        let cancelled = consent.begin(accepting: true)!
        check("second window cannot replace an active sign-in", consent.begin(accepting: true) == nil)
        consent.cancel(cancelled)
        check("cancelled approval cannot save credentials",
              !consent.finish(cancelled) { credentialWrites += 1; return true } && credentialWrites == 0)
        check("cancelling before activation remembers no approval",
              !DiscordSession(defaults: prefs).hasConsented)
        let lateConsent = consent.begin(accepting: true)!
        var attempts = [String]()
        check("Keychain deletion failure is reported",
              !consent.remove { attempts.append($0); return false })
        check("removal failure prevents reuse across a relaunch",
              consent.removalPending && consent.begin(accepting: true) == nil &&
              DiscordSession(defaults: prefs).begin(accepting: true) == nil)
        check("removal invalidates the pending session",
              !consent.finish(lateConsent) { credentialWrites += 1; return true } && credentialWrites == 0 && !DiscordBridge.shared.isAllowed())
        check("cleanup removes old account data only",
              savedKeys.allSatisfy { prefs.object(forKey: $0) == nil } &&
              !prefs.bool(forKey: "discord_rpc_enabled") && prefs.integer(forKey: "unrelated") == 42)
        check("removal may be retried", consent.remove { attempts.append($0); return true }
              && attempts == ["discord_token", "discord_token"] && !consent.removalPending &&
              !DiscordSession(defaults: prefs).removalPending)
        let refused = consent.begin(accepting: true)!
        check("a refused write does not leave the gateway enabled",
              !consent.finish(refused) { false } && !consent.enabled && !DiscordBridge.shared.isAllowed())
        check("a failed write cannot persist consent", !DiscordSession(defaults: prefs).hasConsented)
        let enabledID = consent.begin(accepting: true)!
        check("explicit consent and a successful login persist activation",
              consent.finish(enabledID) { true } && consent.enabled && consent.hasConsented &&
              consent.sharingRequested && prefs.bool(forKey: "discord_rpc_enabled"))
        check("second callback cannot commit again", !consent.finish(enabledID) { credentialWrites += 1; return true } && credentialWrites == 0)
        DiscordGateway.shared.connect(token: "consent-then-disconnect")
        let consentSocket = URLSession.sockets.last!
        consent.disable()
        let afterStop = URLSession.sockets.count
        consentSocket.deliver("{\"op\":0,\"t\":\"READY\"}")
        DiscordGateway.shared.connect(token: "inactive-fixture")
        check("off closes the socket and rejects reconnection and callbacks",
              consentSocket.closeCode == .goingAway && !consent.enabled && !DiscordBridge.shared.isAllowed() &&
              afterStop == URLSession.sockets.count && DiscordGateway.shared.connectionStatus == "Disconnected")
        let resumedOff = DiscordSession(defaults: prefs)
        check("off survives relaunch without forgetting approval",
              resumedOff.hasConsented && !resumedOff.restoreIfNeeded() && !resumedOff.enabled &&
              URLSession.sockets.count == afterStop)
        resumedOff.refreshSignIn()
        check("settings can still show the linked account and its card while off",
              resumedOff.hasConsented && !resumedOff.sharingRequested)
        check("turning on again requires neither a web login nor a second approval",
              resumedOff.reconnect() && resumedOff.enabled && resumedOff.hasConsented &&
              URLSession.sockets.count == afterStop + 1)
        let readsAfterOn = Keychain.reads
        resumedOff.refreshSignIn()
        check("reopening settings and new windows do not reopen the connection",
              !resumedOff.restoreIfNeeded() && !resumedOff.reconnect() &&
              Keychain.reads == readsAfterOn && URLSession.sockets.count == afterStop + 1)
        // Simulate quitting without touching the persistent on/off switch.
        DiscordGateway.shared.disconnect()
        DiscordBridge.shared.endSession()
        let delayedDiscord = DiscordSession(defaults: prefs)
        Keychain.available = false
        check("a locked sign-in keeps the on switch available",
              !delayedDiscord.restoreIfNeeded() && delayedDiscord.sharingRequested && !delayedDiscord.enabled)
        delayedDiscord.disable()
        Keychain.available = true
        check("turning off during unlock cancels the pending reconnect, including next launch",
              delayedDiscord.hasConsented && !delayedDiscord.sharingRequested && !delayedDiscord.restoreIfNeeded() &&
              !DiscordSession(defaults: prefs).restoreIfNeeded())
        check("sharing can resume manually after unlock without a new prompt", delayedDiscord.reconnect())
        DiscordGateway.shared.disconnect()
        DiscordBridge.shared.endSession()
        let reopenedDiscord = DiscordSession(defaults: prefs)
        Keychain.available = false
        check("a locked Keychain postpones connection without forgetting approval",
              !reopenedDiscord.restoreIfNeeded() && reopenedDiscord.keychainUnavailable && reopenedDiscord.hasConsented &&
              prefs.bool(forKey: "discord_rpc_enabled") && !DiscordBridge.shared.isAllowed())
        Keychain.available = true
        check("launch after unlock restores enabled sharing without another prompt",
              reopenedDiscord.restoreIfNeeded() && reopenedDiscord.enabled && !reopenedDiscord.keychainUnavailable &&
              URLSession.sockets.count == afterStop + 3)
        let rejectedSocket = URLSession.sockets.last!
        rejectedSocket.closeCode = .authenticationFailed
        rejectedSocket.receiver?(.failure(NSError(domain: NSURLErrorDomain, code: -1011)))
        check("fatal rejection stops automatic retries without a new consent prompt",
              !reopenedDiscord.enabled && reopenedDiscord.rejected && reopenedDiscord.hasConsented && !reopenedDiscord.restoreIfNeeded() &&
              !DiscordSession(defaults: prefs).restoreIfNeeded() && !DiscordBridge.shared.isAllowed() &&
              DiscordGateway.shared.onRejection == nil && rejectedSocket.closeCode == .goingAway)
        check("requesting removal immediately resets consent even when Keychain deletion fails",
              !reopenedDiscord.remove { _ in false } && !reopenedDiscord.hasConsented && !reopenedDiscord.rejected &&
              !reopenedDiscord.sharingRequested && !DiscordSession(defaults: prefs).hasConsented)
        let blocked = DiscordSession(defaults: prefs)
        check("a pending removal prevents reconnect even if consent is attempted",
              !blocked.reconnect(accepting: true) && !blocked.restoreIfNeeded())
        check("after removal a new sign-in requires approval again",
              blocked.remove { _ in true } && !blocked.reconnect() && blocked.begin() == nil)
        check("a saved login can be enabled once after first consent", blocked.reconnect(accepting: true))
        blocked.disable()
        Keychain.value = nil
        blocked.refreshSignIn()
        check("a deleted credential cannot authorize a different login",
              !blocked.hasConsented && !blocked.sharingRequested && !blocked.reconnect())
        DiscordBridge.shared.beginSession()
        var legacyTime: TimeInterval = 0
        gateway.presenceClock = { legacyTime += 21; return legacyTime }
        let largeReady = "{\"op\":0,\"t\":\"READY\",\"d\":{\"padding\":\"" +
            String(repeating: "x", count: 2 * 1024 * 1024) + "\"}}"
        for binary in [false, true] {
            gateway.connect(token: "large-ready-test")
            let largeSocket = URLSession.sockets.last!
            largeSocket.deliver("{\"op\":10,\"d\":{\"heartbeat_interval\":45000}}")
            gateway.updatePresence(title: "song", artist: "artist", album: nil,
                                   positionMs: 0, durationMs: 1000, speed: 1, videoId: "video")
            if binary { largeSocket.deliver(Data(largeReady.utf8)) }
            else { largeSocket.deliver(largeReady) }
            check("large READY (binary=\(binary)) connects and publishes queued activity",
                  gateway.connectionStatus == "Connected to Discord" && gateway.presenceSent)
            check("receive allocation remains bounded", largeSocket.maximumMessageSize <= 16 * 1024 * 1024)
            largeSocket.deliver(String(repeating: "x", count: 16 * 1024 * 1024 + 1))
            check("oversized message still retires the socket safely",
                  gateway.connectionStatus == "Reconnecting to Discord" && !gateway.presenceSent)
            gateway.disconnect()
        }
        gateway.connect(token: "offline-test-token")
        var socket = URLSession.sockets.last!
        socket.deliver("{\"op\":0,\"t\":\"READY\"}")
        gateway.updatePresence(title: "song", artist: "artist", album: nil,
                               positionMs: 0, durationMs: 1000, speed: 1, videoId: "video")
        let beforeOff = socket.sent.count
        PlatformSettings.shared.enabled = false
        socket.deliver("{\"op\":0,\"t\":\"READY\"}")
        check("READY while sharing is disabled cannot replay the last song", socket.sent.count == beforeOff)
        gateway.updatePresence(title: "song", artist: "artist", album: nil,
                               positionMs: 0, durationMs: 1000, speed: 1, videoId: "video")
        check("disabled sharing rejects an update from a late caller", socket.sent.count == beforeOff)
        PlatformSettings.shared.enabled = true
        gateway.connect(token: "new-consent-test")
        socket = URLSession.sockets.last!
        socket.deliver("{\"op\":0,\"t\":\"READY\"}")
        gateway.updatePresence(title: "song", artist: "artist", album: nil,
                               positionMs: 0, durationMs: 1000, speed: 1, videoId: "video")
        check("reenabling sharing can publish the current song", socket.sent.last?.contains("song") == true)
        gateway.clearPresence()
        check("pause or disable sends an empty activity list immediately", emptyActivities(socket.sent.last))
        socket.deliver("{\"op\":0,\"t\":\"READY\"}")
        check("READY after clearing cannot resurrect the previous activity", emptyActivities(socket.sent.last))
        gateway.disconnect()
        gateway.connect(token: "new-offline-test-token")
        let nextSocket = URLSession.sockets.last!
        nextSocket.deliver("{\"op\":0,\"t\":\"READY\"}")
        socket.deliver("{\"op\":0,\"t\":\"READY\"}")
        check("a replaced socket cannot publish into the new session", nextSocket.sent.isEmpty)
        gateway.clearPresence()
        check("clearing before a track was shared is safe", emptyActivities(nextSocket.sent.last))
        gateway.disconnect()

        gateway.connect(token: "binary-ready-test")
        let binarySocket = URLSession.sockets.last!
        gateway.updatePresence(title: "song", artist: "artist", album: nil,
                               positionMs: 0, durationMs: 1000, speed: 1, videoId: "video")
        binarySocket.receiver?(.success(.data(Data("{\"op\":0,\"t\":\"READY\"}".utf8))))
        check("binary JSON READY releases queued presence", binarySocket.sent.count == 1)
        binarySocket.sendError = NSError(domain: NSURLErrorDomain, code: -1009)
        gateway.updatePresence(title: "changed song", artist: "artist", album: nil,
                               positionMs: 0, durationMs: 1000, speed: 1, videoId: "video")
        check("send failure retires the broken socket", binarySocket.closeCode == .goingAway)
        check("send failure is observable without logging credentials",
              gateway.connectionStatus == "Reconnecting to Discord" &&
              gateway.lastFailure == "send_error_-1009" && !gateway.presenceSent)
        gateway.disconnect()

        gateway.connect(token: "secret-for-redaction-test")
        let delayedSocket = URLSession.sockets.last!
        delayedSocket.delaySends = true
        delayedSocket.deliver("{\"op\":10,\"d\":{\"heartbeat_interval\":45000}}")
        check("HELLO alone is not reported as connected", gateway.connectionStatus == "Authenticating with Discord")
        gateway.disconnect()
        gateway.connect(token: "replacement-session")
        let replacement = URLSession.sockets.last!
        replacement.deliver("{\"op\":0,\"t\":\"READY\"}")
        delayedSocket.delayedSends.first?(NSError(domain: NSURLErrorDomain, code: -1009))
        check("stale send failure cannot cancel a replacement session",
              replacement.closeCode == .invalid && gateway.connectionStatus == "Connected to Discord")
        replacement.closeCode = .authenticationFailed
        replacement.receiver?(.failure(NSError(domain: NSURLErrorDomain, code: -1011)))
        check("rejected authentication requests a fresh login",
              gateway.connectionStatus == "Discord login expired - sign in again")
        check("diagnostics exclude credentials and raw gateway payloads",
              !PlaybackDebugLog.shared.messages.joined().contains("secret-for-redaction-test") &&
              !PlaybackDebugLog.shared.messages.joined().contains("\"op\""))
        gateway.disconnect()

        DiscordGateway.shared.connect(token: "controller-test-token")
        DiscordGateway.shared.presenceClock = { legacyTime += 21; return legacyTime }
        let controllerSocket = URLSession.sockets.last!
        controllerSocket.deliver("{\"op\":0,\"t\":\"READY\"}")
        let presence = PresenceHarness()
        presence.current = .youtube(videoId: "same", title: "song", artist: "artist")
        presence.state = .playing
        presence.publishPresence()
        let cover = "https://lh3.googleusercontent.com/current-cover"
        presence.current?.thumbnailUrl = cover
        let beforeCoverSend = controllerSocket.sent.count
        presence.publishPresence()
        DiscordGateway.shared.flushPendingPresence()
        let bridge = DiscordBridge.shared
        let albumAsset = "mp:external/test/https/lh3.googleusercontent.com/current-cover"
        check("cover is resolved once before any URL reaches the socket",
              bridge.artworkRequests.count == 1 && bridge.artworkRequests.last?.0 == cover &&
              controllerSocket.sent.count == beforeCoverSend)
        bridge.artworkRequests.last?.1.onResult(asset: albumAsset, retrySeconds: 0)
        await drainArtworkCallback()
        check("cover follows the current track through the gateway with one update",
              controllerSocket.sent.count == beforeCoverSend + 1 &&
              controllerSocket.sent.last?.contains("mp:external") == true)
        presence.publishPresence()
        check("unchanged resolved art incurs no lookup or presence write",
              bridge.artworkRequests.count == 1 && controllerSocket.sent.count == beforeCoverSend + 1)
        presence.current?.thumbnailUrl = nil
        presence.publishPresence()
        check("a missing cover is passed as nil instead of retaining the last artwork",
              controllerSocket.sent.last?.contains("large_image") == false)
        presence.state = .paused
        check("controller pause clears the shared gateway", emptyActivities(controllerSocket.sent.last))
        presence.pendingStartGeneration = presence.playGeneration
        let beforeResume = controllerSocket.sent.count
        presence.state = .playing
        presence.publishPresence()
        check("a held load cannot publish through a tentative resume or artwork callback",
              controllerSocket.sent.count == beforeResume)
        presence.pendingStartGeneration = nil
        presence.publishPresence()
        check("resuming playback republishes activity", !emptyActivities(controllerSocket.sent.last))
        presence.state = .buffering
        presence.state = .playing
        check("stream recovery republishes after clearing during buffering", !emptyActivities(controllerSocket.sent.last))
        let approved = consent.begin()!
        check("activate settings fixture", consent.finish(approved) { true })
        consent.disable()
        presence.publishPresence()
        check("settings turn-off clears activity and closes the session",
              emptyActivities(controllerSocket.sent.last) && controllerSocket.closeCode == .goingAway)
        DiscordBridge.shared.beginSession()

        PlatformSettings.shared.enabled = true
        DiscordGateway.shared.connect(token: "party-presence-test")
        var partyTime = legacyTime + 21
        DiscordGateway.shared.presenceClock = { partyTime }
        let partySocket = URLSession.sockets.last!
        partySocket.deliver("{\"op\":0,\"t\":\"READY\"}")
        let follower = PresenceHarness()
        follower.sharedPartyPlaybackIsPlaying = true
        follower.current = .youtube(videoId: "party-a", title: "First", artist: "artist")
        follower.state = .playing
        let firstCount = partySocket.sent.count
        follower.state = .stopped
        follower.current = .youtube(videoId: "party-b", title: "Second", artist: "artist")
        follower.state = .buffering
        check("a party track change keeps the existing activity during the load",
              partySocket.sent.count == firstCount && !emptyActivities(partySocket.sent.last))
        partyTime += 5
        follower.state = .playing
        check("a loaded party track replaces the old title directly",
              partySocket.sent.count == firstCount + 1 && partySocket.sent.last?.contains("Second") == true)
        partyTime += 5
        follower.state = .buffering
        follower.sharedPartyPlaybackIsPlaying = false
        follower.publishPresence()
        check("a shared pause clears activity even with local audio already buffering",
              emptyActivities(partySocket.sent.last))
        partyTime += 5
        follower.sharedPartyPlaybackIsPlaying = true
        follower.state = .playing
        partyTime += 5
        follower.state = .buffering
        let bufferingCount = partySocket.sent.count
        partyTime += 5
        follower.publishPresence()
        check("a short party stream recovery keeps activity", partySocket.sent.count == bufferingCount)
        partyTime += 4
        DiscordGateway.shared.flushPendingPresence()
        check("a prolonged party load clears activity without another player event",
              partySocket.sent.count == bufferingCount + 1 && emptyActivities(partySocket.sent.last))
        DiscordGateway.shared.disconnect()
        legacyTime = partyTime
        DiscordGateway.shared.presenceClock = { legacyTime += 21; return legacyTime }

        // Deterministic burst/reconnect checks: no real accounts or waiting.
        PlatformSettings.shared.enabled = true
        let paced = DiscordGateway()
        var clock: TimeInterval = 100
        paced.presenceClock = { clock }
        paced.connect(token: "pacing-test")
        let pacedSocket = URLSession.sockets.last!
        pacedSocket.deliver("{\"op\":0,\"t\":\"READY\"}")
        func update(_ title: String, position: Int64 = 0, cover: String? = nil) {
            paced.updatePresence(title: title, artist: "artist", album: nil, positionMs: position,
                                 durationMs: 100000, speed: 1, videoId: "id", artworkUrl: cover)
        }
        update("first")
        for _ in 0..<30 { update("first") }
        check("identical updates send once", pacedSocket.sent.count == 1)
        update("first", position: 500)
        check("subsecond timeline sampling is deduplicated", pacedSocket.sent.count == 1)
        for i in 0..<30 { update("song-\(i)") }
        check("rapid track changes do not flood the socket", pacedSocket.sent.count == 1)
        clock += 4.2
        paced.flushPendingPresence()
        check("pending burst sends only the latest track", pacedSocket.sent.count == 2 && pacedSocket.sent.last!.contains("song-29"))
        update("pending-old")
        paced.clearPresence()
        check("pause replaces pending music and normally clears immediately", emptyActivities(pacedSocket.sent.last))
        let afterClear = pacedSocket.sent.count
        clock += 21
        paced.flushPendingPresence()
        check("cleared pending song cannot reappear", pacedSocket.sent.count == afterClear)
        update("seek-song")
        clock += 4.2
        update("seek-song", position: 10000)
        check("a real seek updates the timeline", pacedSocket.sent.count == afterClear + 2)
        update("waiting-at-disconnect")
        paced.disconnect()
        clock += 21
        paced.flushPendingPresence()
        check("disconnect cancels pending sends", pacedSocket.sent.count == afterClear + 2)
        paced.connect(token: "pacing-test")
        let reconnectSocket = URLSession.sockets.last!
        update("reconnected", cover: cover)
        reconnectSocket.deliver("{\"op\":0,\"t\":\"READY\"}")
        check("READY sends the title immediately without a raw URL", reconnectSocket.sent.last?.contains("reconnected") == true &&
              reconnectSocket.sent.last?.contains("large_image") == false)
        let beforeLookup = bridge.artworkRequests.count
        clock += 0.5
        for _ in 0..<20 { update("reconnected", cover: cover) }
        check("stable cover gets just one lookup", bridge.artworkRequests.count == beforeLookup + 1)
        bridge.artworkRequests.last?.1.onResult(asset: albumAsset, retrySeconds: 0)
        await drainArtworkCallback()
        check("resolved cover waits for the next presence slot", reconnectSocket.sent.count == 1)
        clock += 4.2
        paced.flushPendingPresence()
        check("current cover uses that slot", reconnectSocket.sent.last?.contains("mp:external") == true)
        clock += 21
        update("slow cover", cover: cover + "2")
        clock += 0.5
        paced.flushPendingPresence()
        let delayedAsset = bridge.artworkRequests.last!.1
        let beforeBurst = reconnectSocket.sent.count
        let beforeBurstHTTP = bridge.artworkRequests.count
        for i in 0..<1000 {
            clock += 0.1
            update("skip-\(i)", cover: cover + String(i))
        }
        let burstWrites = reconnectSocket.sent.count - beforeBurst
        check("1000 skips update titles within the existing budget while the old HTTP request is outstanding",
              (23...25).contains(burstWrites) && bridge.artworkRequests.count == beforeBurstHTTP &&
              reconnectSocket.sent.last?.contains("skip-") == true)
        delayedAsset.onResult(asset: albumAsset + "2", retrySeconds: 0)
        await drainArtworkCallback()
        clock += 5
        paced.flushPendingPresence()
        check("last skipped title arrives without obsolete cover", reconnectSocket.sent.last?.contains("skip-999") == true &&
              reconnectSocket.sent.last?.contains("large_image") == false && bridge.artworkRequests.last?.0 == cover + "999")
        let before429 = bridge.artworkRequests.count
        bridge.artworkRequests.last?.1.onResult(asset: nil, retrySeconds: 30.25)
        await drainArtworkCallback()
        let retryTimer = RunLoop.main.lastTimer
        check("429 schedules a one-shot wake for the requested interval",
              retryTimer?.isValid == true && abs((retryTimer?.fireDate.timeIntervalSinceNow ?? 0) - 30.25) < 0.5)
        clock += 30.24
        paced.flushPendingPresence()
        check("no HTTP before the fractional deadline", bridge.artworkRequests.count == before429)
        clock += 0.011
        RunLoop.main.lastTimer?.fire()
        check("timer retries current art without any new playback event or fixed 60s wait",
              bridge.artworkRequests.count == before429 + 1 && bridge.artworkRequests.last?.0 == cover + "999")
        bridge.artworkRequests.last?.1.onResult(asset: nil, retrySeconds: 120)
        await drainArtworkCallback()
        clock += 21
        update("limited", cover: cover + "4")
        check("rate limit suppresses new lookups while music still updates",
              bridge.artworkRequests.count == before429 + 1 && reconnectSocket.sent.last?.contains("limited") == true)
        update("must-not-leak")
        let sentAtShutdown = reconnectSocket.sent.count
        PlatformSettings.shared.enabled = false
        update("must-not-leak")
        clock += 21
        paced.flushPendingPresence()
        check("sharing off discards queued music", reconnectSocket.sent.count == sentAtShutdown &&
              reconnectSocket.closeCode == .goingAway)
        paced.disconnect()
        PlatformSettings.shared.enabled = true

        let retrying = DiscordGateway()
        clock = 100
        retrying.presenceClock = { clock }
        retrying.connect(token: "cover-retry-test")
        let retrySocket = URLSession.sockets.last!
        retrySocket.deliver("{\"op\":0,\"t\":\"READY\"}")
        retrying.updatePresence(title: "Retry cover", artist: "artist", album: nil, positionMs: 0,
                                durationMs: 100000, speed: 1, videoId: nil, artworkUrl: cover)
        clock += 0.5
        retrying.flushPendingPresence()
        bridge.artworkRequests.last?.1.onResult(asset: nil, retrySeconds: 0)
        await drainArtworkCallback()
        let afterFailure = bridge.artworkRequests.count
        clock += 30
        RunLoop.main.lastTimer?.fire()
        check("temporary failure retries the same artwork without another playback update",
              bridge.artworkRequests.count == afterFailure + 1)
        bridge.artworkRequests.last?.1.onResult(asset: albumAsset, retrySeconds: 0)
        await drainArtworkCallback()
        check("the recovered cover replaces the app icon without changing tracks",
              retrySocket.sent.count == 2 && retrySocket.sent.last?.contains("mp:external") == true)
        let secondCover = cover + "-second"
        retrying.updatePresence(title: "After reconnect", artist: "artist", album: nil, positionMs: 0,
                                durationMs: 100000, speed: 1, videoId: nil, artworkUrl: secondCover)
        clock += 4.2
        retrying.flushPendingPresence()
        bridge.artworkRequests.last?.1.onResult(asset: nil, retrySeconds: 0)
        await drainArtworkCallback()
        let beforeNetworkRetry = bridge.artworkRequests.count
        clock += 4.2
        retrying.artworkNetworkChanged()
        check("network recovery retries a failed cover promptly",
              bridge.artworkRequests.count == beforeNetworkRetry + 1 && bridge.artworkRequests.last?.0 == secondCover)
        bridge.artworkRequests.last?.1.onResult(asset: nil, retrySeconds: 42)
        await drainArtworkCallback()
        clock += 5
        retrying.artworkNetworkChanged()
        check("network recovery leaves Discord's retry-after in force", bridge.artworkRequests.count == beforeNetworkRetry + 1)
        let changingPath = DiscordGateway()
        clock = 200
        changingPath.presenceClock = { clock }
        changingPath.connect(token: "artwork-path-change-test")
        let pathSocket = URLSession.sockets.last!
        pathSocket.deliver("{\"op\":0,\"t\":\"READY\"}")
        changingPath.updatePresence(title: "Old path", artist: "artist", album: nil, positionMs: 0,
                                    durationMs: 100000, speed: 1, videoId: nil, artworkUrl: cover)
        clock += 0.5
        changingPath.flushPendingPresence()
        let oldPathReply = bridge.artworkRequests.last!.1
        let onOldPath = bridge.artworkRequests.count
        changingPath.artworkNetworkChanged()
        oldPathReply.onResult(asset: nil, retrySeconds: 0)
        await drainArtworkCallback()
        clock += 4.09
        changingPath.flushPendingPresence()
        check("a path change still waits for the artwork send interval", bridge.artworkRequests.count == onOldPath)
        clock += 0.02
        changingPath.flushPendingPresence()
        check("an old-path failure does not delay the retried artwork by 30 seconds",
              bridge.artworkRequests.count == onOldPath + 1 && bridge.artworkRequests.last?.0 == cover)
        let onNewPath = bridge.artworkRequests.count
        changingPath.artworkNetworkChanged()
        bridge.artworkRequests.last?.1.onResult(asset: nil, retrySeconds: 42)
        await drainArtworkCallback()
        clock += 41.99
        changingPath.flushPendingPresence()
        check("a late 429 from the old path still applies to the new path",
              bridge.artworkRequests.count == onNewPath)
        clock += 0.02
        changingPath.flushPendingPresence()
        check("old-path 429 retries at Discord's deadline",
              bridge.artworkRequests.count == onNewPath + 1)
        changingPath.disconnect()

        retrying.disconnect()

        let fallbackGateway = DiscordGateway()
        clock = 100
        fallbackGateway.presenceClock = { clock }
        fallbackGateway.connect(token: "cover-candidates-test")
        let fallbackSocket = URLSession.sockets.last!
        fallbackSocket.deliver("{\"op\":0,\"t\":\"READY\"}")
        let trackID = "test_ID-123"
        let thumbnail = "https://i.ytimg.com/vi/\(trackID)/hqdefault.jpg"
        let thumbnailAsset = "mp:external/stub/https/i.ytimg.com/thumbnail.jpg"
        fallbackGateway.updatePresence(title: "Track", artist: "artist", album: nil, positionMs: 0,
                                       durationMs: 100000, speed: 1, videoId: trackID,
                                       artworkUrl: cover, thumbnailUrl: "bitchord-local-artwork:///private")
        clock += 0.5
        fallbackGateway.flushPendingPresence()
        check("catalogue cover is attempted before the same video's thumbnail",
              bridge.artworkRequests.last?.0 == cover)
        bridge.artworkRequests.last?.1.onResult(asset: nil, retrySeconds: 0)
        await drainArtworkCallback()
        let beforeFallback = bridge.artworkRequests.count
        clock += 4.2
        fallbackGateway.flushPendingPresence()
        check("the video thumbnail is tried once when the album cover fails",
              bridge.artworkRequests.count == beforeFallback + 1 && bridge.artworkRequests.last?.0 == thumbnail)
        bridge.artworkRequests.last?.1.onResult(asset: thumbnailAsset, retrySeconds: 0)
        await drainArtworkCallback()
        check("the video thumbnail replaces the app icon",
              fallbackSocket.sent.count == 2 && fallbackSocket.sent.last?.contains("thumbnail.jpg") == true)
        clock += 26
        RunLoop.main.lastTimer?.fire()
        check("the album cover retry keeps the thumbnail on screen",
              bridge.artworkRequests.last?.0 == cover && fallbackSocket.sent.count == 2)
        bridge.artworkRequests.last?.1.onResult(asset: albumAsset, retrySeconds: 0)
        await drainArtworkCallback()
        check("a recovered album cover supersedes the fallback",
              fallbackSocket.sent.count == 3 && fallbackSocket.sent.last?.contains("current-cover") == true)
        fallbackGateway.disconnect()

        var pacer = DiscordPresencePacer()
        var times: [Double] = []
        for tick in 0..<1000 {
            let now = Double(tick) / 10
            let payload = tick % 3 == 0 ? "{\"d\":{\"activities\":[]}}" :
                "{\"d\":{\"activities\":[{\"name\":\"\(tick)\"}]}}"
            if pacer.delay(for: payload, at: now) == 0 {
                pacer.record(payload, at: now)
                times.append(now)
            }
            if tick % 20 == 0 { pacer.resetDelivery() }
        }
        check("rolling budget includes clears and survives reconnects",
              times.allSatisfy { end in times.filter { $0 > end - 20 && $0 <= end }.count <= 5 })

        var cachedEntry = QueueEntry.youtube(videoId: "cached", title: "saved", artist: "artist", thumbnailUrl: "bitchord-local-artwork:///saved.m4a")
        cachedEntry.publicArtworkURL = cover
        let restored = try! JSONDecoder().decode(QueueEntry.self, from: JSONEncoder().encode(cachedEntry))
        check("saved queues preserve both local artwork and public cover",
              restored.thumbnailUrl == cachedEntry.thumbnailUrl && restored.presenceArtworkURL == cover)
        var oldJSON = try! JSONSerialization.jsonObject(with: JSONEncoder().encode(cachedEntry)) as! [String: Any]
        oldJSON.removeValue(forKey: "publicArtworkURL")
        let legacy = try! JSONDecoder().decode(QueueEntry.self, from: JSONSerialization.data(withJSONObject: oldJSON))
        check("old saved queues still decode without a public cover field", legacy.publicArtworkURL == nil)
        check("legacy cached local art falls back to the catalogue public cover",
              legacy.cachedPresenceArtworkURL(catalogueURL: cover) == cover)
        var originalCoverEntry = cachedEntry
        originalCoverEntry.publicArtworkURL = nil
        originalCoverEntry.thumbnailUrl = cover
        check("a cached public thumbnail survives missing catalogue metadata",
              originalCoverEntry.cachedPresenceArtworkURL(catalogueURL: nil) == cover)
        let downloaded = DownloadedTrack(path: "/saved.m4a", title: "saved", artist: "artist", album: "album", artwork: nil,
                                         artworkURL: cachedEntry.thumbnailUrl, publicArtworkURL: cover)
        let downloads = DownloadsHarness()
        downloads.store.items = [downloaded]
        let downloadEntry = QueueEntry.from(downloads.tracks[0])
        check("Downloads UI preserves public cover while playing a local file",
              downloadEntry.isLocal && downloadEntry.thumbnailUrl == cachedEntry.thumbnailUrl && downloadEntry.presenceArtworkURL == cover)

        DiscordGateway.shared.connect(token: "saved-cover-test")
        let savedSocket = URLSession.sockets.last!
        savedSocket.deliver("{\"op\":0,\"t\":\"READY\"}")
        DownloadStore.shared.videoIDs[downloadEntry.source] = trackID
        var oldDownload = downloadEntry
        oldDownload.publicArtworkURL = nil
        presence.current = oldDownload
        let beforeSavedLookup = bridge.artworkRequests.count
        presence.publishPresence()
        DiscordGateway.shared.flushPendingPresence()
        check("legacy download uses the original YouTube video's thumbnail without sharing a local URL",
              bridge.artworkRequests.count == beforeSavedLookup + 1 &&
              bridge.artworkRequests.last?.0 == thumbnail &&
              savedSocket.sent.last?.contains("large_image") == false)
        DiscordGateway.shared.disconnect()

        let notifications = NotificationCount()
        let observer = NotificationCenter.default.addObserver(forName: .libraryPlaylistsChanged, object: nil, queue: nil) { _ in
            notifications.increment()
        }
        let result = await LibraryActions.removeFromPlaylist(playlistId: "VLtest", setVideoId: "one", videoId: "same")
        check("confirmed removal notifies library consumers", result == nil && notifications.value == 1)
        let rows = ["one", "two", "newly-added"]
        check("only the removed occurrence is hidden, including a late playback snapshot",
              PlaylistEdits.shared.retainingMembers(rows, playlistID: "test", setVideoID: { $0 }) == ["two", "newly-added"])
        let relaunchedEdits = PlaylistEdits()
        check("restored playback after relaunch cannot revive a confirmed removal",
              relaunchedEdits.retainingMembers(rows, playlistID: "test", setVideoID: { $0 }) == ["two", "newly-added"])
        check("another playlist is unaffected", PlaylistEdits.shared.retainingMembers(rows, playlistID: "other", setVideoID: { $0 }) == rows)
        check("same video with different registration IDs retains distinct identity",
              PlaylistEdits.itemID(videoID: "same", setVideoID: "one") != PlaylistEdits.itemID(videoID: "same", setVideoID: "two"))
        LibraryActionsBridge.shared.ok = false
        LibraryActionsBridge.shared.message = nil
        let error = await LibraryActions.removeFromPlaylist(playlistId: "VLtest", setVideoId: "two", videoId: "same")
        check("failed removal with no server message remains a failure", error != nil && notifications.value == 1)
        check("failed removal keeps its row visible",
              PlaylistEdits.shared.retainingMembers(rows, playlistID: "VLtest", setVideoID: { $0 }) == ["two", "newly-added"])
        LibraryActionsBridge.shared.delayed = true
        let pending = Task { @MainActor in
            await LibraryActions.removeFromPlaylist(playlistId: "test", setVideoId: "two", videoId: "same")
        }
        while LibraryActionsBridge.shared.pending == nil { await Task.yield() }
        PageSession.epoch += 1
        PageSession.partition = secondAccount
        LibraryActionsBridge.shared.pending?.onResult(ok: true, message: nil)
        let stale = await pending.value
        check("old-account success cannot edit the new account", stale != nil && notifications.value == 1)
        check("account changes discard old removal markers",
              PlaylistEdits.shared.retainingMembers(rows, playlistID: "test", setVideoID: { $0 }) == rows)
        let firstPage = try! JSONDecoder().decode(DetailPageModel.self, from: Data(#"{"songs":[{"videoId":"same","setVideoId":"one"}],"continuation":"NEXT"}"#.utf8))
        let extraPage = try! JSONDecoder().decode(DetailPageModel.self, from: Data(#"{"songs":[{"videoId":"same","setVideoId":"one"},{"videoId":"same","setVideoId":"two"}],"continuation":"LAST"}"#.utf8))
        let detail = DetailHarness()
        detail.page = firstPage
        detail.continuation = "NEXT"
        InnertubeDetail.shared.nextPage = extraPage
        let paging = DetailHarness()
        paging.page = firstPage
        paging.continuation = "NEXT"
        paging.controller.owns = true
        paging.trigger()
        check("the page does not schedule a second request after handoff",
              paging.loadMoreTask == nil && InnertubeDetail.shared.pageRequests.isEmpty)
        paging.controller.owns = false
        InnertubeDetail.shared.beforePageReply = { paging.controller.owns = true }
        paging.trigger()
        paging.trigger()
        await paging.loadMoreTask?.value
        InnertubeDetail.shared.beforePageReply = nil
        check("only one request starts and its late result cannot overwrite playback's page",
              InnertubeDetail.shared.pageRequests == ["NEXT"] && paging.loadMoreTask == nil &&
              paging.page?.songs.count == 1 && paging.continuation == "NEXT")
        paging.page = try! JSONDecoder().decode(DetailPageModel.self, from: Data(
            #"{"playlistOwned":true,"songs":[{"videoId":"same","setVideoId":"one"}],"continuation":"NEXT"}"#.utf8))
        paging.trigger()
        await paging.loadMoreTask?.value
        check("an editable playlist can still page independently of its earlier playback snapshot",
              InnertubeDetail.shared.pageRequests == ["NEXT", "NEXT"] &&
              paging.page?.songs.count == 2 && paging.continuation == "LAST")
        await detail.more()
        check("view pagination retains a different occurrence of the same video",
              detail.page?.songs.compactMap(\.setVideoId) == ["one", "two"] && detail.continuation == "LAST")
        detail.controller.owns = true
        detail.controller.playbackContextEntries = detail.page!.songs.map { $0.asEntry() }
        detail.controller.playbackContextContinuation = "LAST"
        PlaylistEdits.shared.recordRemoval(playlistID: "test", setVideoID: "one")
        detail.refresh()
        check("actual playback mirroring cannot restore a removed playlist row",
              detail.page?.songs.compactMap(\.setVideoId) == ["two"])
        detail.refresh()
        check("repeated mirroring preserves the removal and pagination token",
              detail.page?.songs.compactMap(\.setVideoId) == ["two"] && detail.continuation == "LAST")
        let editable = DetailHarness()
        editable.page = try! JSONDecoder().decode(DetailPageModel.self, from: Data(#"{"playlistOwned":true,"songs":[{"videoId":"seed","setVideoId":"existing"}]}"#.utf8))
        let seed = editable.page!.songs[0].asEntry()
        let pick = QueueEntry.youtube(videoId: "pick", title: "Pick", artist: "Artist")
        let other = QueueEntry.youtube(videoId: "other", title: "Other", artist: "Artist")
        let choices = DetailHarness.candidates([seed, pick, pick, other], excluding: [seed.id])
        check("opening recommendations filters existing and repeated songs without writing",
              choices.map(\.id) == ["pick", "other"] && LibraryActionsBridge.shared.additions.isEmpty)
        LibraryActionsBridge.shared.ok = true
        LibraryActionsBridge.shared.message = "new-occurrence"
        let picker = PickerHarness()
        var remoteIDs = Set(["seed", "last-page"])
        picker.readMembers = { remoteIDs }
        picker.add = { song in try await editable.add(song); remoteIDs.insert(song.id) }
        await picker.tap(pick)
        await picker.tap(pick)
        editable.controller.owns = true
        editable.controller.playbackContextEntries = [seed]
        editable.refresh()
        check("only the selected song is saved once, stays editable, and survives a stale playback snapshot",
              LibraryActionsBridge.shared.additions == ["pick"] && editable.page?.songs.map(\.videoId) == ["seed", "pick"]
              && editable.page?.songs.last?.setVideoId == "new-occurrence")
        LibraryActionsBridge.shared.ok = false
        LibraryActionsBridge.shared.message = nil
        do { try await editable.add(other); check("failed add reports an error", false) }
        catch { check("failed add leaves playlist membership intact", editable.page?.songs.count == 2) }
        let reopened = PickerHarness()
        reopened.readMembers = { remoteIDs }
        reopened.add = picker.add
        let beforeReopen = LibraryActionsBridge.shared.additions
        await reopened.tap(pick)
        await reopened.tap(.youtube(videoId: "last-page", title: "Last", artist: "Artist"))
        check("reopen protects recently added and last-page songs",
              LibraryActionsBridge.shared.additions == beforeReopen && reopened.added == ["pick", "last-page"])
        let receiptKey = PlaylistAddReceipts.scope(playlistID: UUID().uuidString) + ".confirmed"
        let receipts = PlaylistAddReceipts.shared
        receipts.begin(receiptKey)
        receipts.confirm(receiptKey)
        receipts.end(receiptKey)
        let afterRestart = PlaylistAddReceipts()
        check("acknowledgement survives process restart before the remote list catches up",
              afterRestart.pending(receiptKey) != nil)
        afterRestart.reconciled(receiptKey)
        check("observed membership clears the durable receipt", afterRestart.pending(receiptKey) == nil)
        let external = QueueEntry.youtube(videoId: "external", title: "External", artist: "Artist")
        remoteIDs.insert(external.id)
        await reopened.tap(external)
        check("another device adding a song while the sheet is open suppresses the write",
              LibraryActionsBridge.shared.additions == beforeReopen && reopened.added.contains(external.id))
        let retry = PickerHarness()
        retry.receiptScope = PlaylistAddReceipts.scope(playlistID: "retry")
        var writes = 0, membershipReads = 0
        var lookupFails = false
        retry.readMembers = {
            membershipReads += 1
            if lookupFails { throw URLError(.notConnectedToInternet) }
            return remoteIDs
        }
        retry.add = { song in
            writes += 1
            remoteIDs.insert(song.id)
            throw URLError(.networkConnectionLost)
        }
        await retry.tap(other)
        lookupFails = true
        await retry.tap(other)
        check("offline retry performs no second write", writes == 1 && retry.added.isEmpty)
        lookupFails = false
        remoteIDs.remove(other.id) // First read temporarily lags a committed write.
        await retry.tap(other)
        check("even a stale negative read after lost acknowledgement only offers reconciliation",
              writes == 1 && retry.uncertainSong != nil)
        let reopenedRetry = PickerHarness()
        reopenedRetry.receiptScope = retry.receiptScope
        reopenedRetry.readMembers = retry.readMembers
        reopenedRetry.add = retry.add
        await reopenedRetry.tap(other)
        check("reopening during replication lag cannot resend the ambiguous edit", writes == 1 && reopenedRetry.uncertainSong != nil)
        remoteIDs.insert(other.id)
        await retry.tap(other)
        check("lost acknowledgement reconciles the committed song without a second write",
              writes == 1 && membershipReads == 5 && retry.added.contains(other.id))
        let missing = QueueEntry.youtube(videoId: "missing", title: "Missing", artist: "Artist")
        retry.add = { _ in
            writes += 1
            throw PlaylistAddError("edit was refused", rejected: true)
        }
        await retry.tap(missing)
        check("definite server rejection clears the recommendation receipt",
              PlaylistAddReceipts.shared.pending(retry.receiptScope! + "." + missing.id) == nil)
        retry.add = { song in writes += 1; remoteIDs.insert(song.id) }
        await retry.tap(missing)
        check("a definitively rejected recommendation can be added again",
              writes == 3 && remoteIDs.contains("missing") && retry.added.contains("missing"))
        let multi = MultiPickerHarness()
        let libraryBridge = LibraryActionsBridge.shared
        let service = InnertubeDetail.shared
        let ids = ["first", "second", "third"]
        multi.playlists = ids.map { UserPlaylistDTO(playlistId: $0, title: $0, subtitle: "", thumbnailUrl: nil) }
        multi.selected = Set(ids)
        libraryBridge.destinations = []
        libraryBridge.responses = ["first": (true, "row-1"), "second": (true, nil), "third": (false, "timeout")]
        service.members = ["VLsecond": [], "VLthird": ["multi-video"]]
        multi.tap()
        multi.tap()
        while multi.adding { await Task.yield() }
        check("all destinations are attempted once even on double tap and a partial failure",
              libraryBridge.destinations == ids && service.reads == ["VLsecond", "VLthird"])
        check("only the unresolved destination stays selected and is named on screen",
              multi.selected == ["second"] && multi.unresolvedNames == ["second"] &&
              multi.showingPartialResult && !multi.dismissed)
        service.members["VLsecond"] = nil
        multi.tap()
        while multi.adding { await Task.yield() }
        check("an offline retry cannot repeat an ambiguous write", libraryBridge.destinations == ids && !multi.dismissed)
        service.members["VLsecond"] = []
        libraryBridge.responses["second"] = (true, "row-2")
        multi.tap()
        while multi.adding { await Task.yield() }
        check("a membership read that still lags cannot resend the ambiguous addition",
              libraryBridge.destinations == ids && multi.selected == ["second"] && !multi.dismissed)
        service.members["VLsecond"] = ["multi-video"]
        multi.tap()
        while multi.adding { await Task.yield() }
        check("late membership confirms the remaining destination without a second write",
              libraryBridge.destinations == ids && multi.selected.isEmpty && multi.dismissed)
        let late = MultiPickerHarness()
        late.playlists = [.init(playlistId: "late", title: "Late", subtitle: "", thumbnailUrl: nil)]
        late.selected = ["late"]
        libraryBridge.responses["late"] = (true, " ")
        late.tap()
        while late.adding { await Task.yield() }
        check("a blank row ID and an unavailable membership read cannot close the picker", !late.dismissed)
        service.members["VLlate"] = ["multi-video"]
        late.tap()
        while late.adding { await Task.yield() }
        check("a later membership confirmation closes the picker without rewriting",
              late.dismissed && libraryBridge.destinations.filter { $0 == "late" }.count == 1)
        let rejected = MultiPickerHarness()
        rejected.playlists = [.init(playlistId: "rejected", title: "Rejected", subtitle: "", thumbnailUrl: nil)]
        rejected.selected = ["rejected"]
        NetworkQuality.shared.connected = false
        rejected.tap()
        while rejected.adding { await Task.yield() }
        check("a device already offline sends no edit and leaves no pending receipt",
              !libraryBridge.destinations.contains("rejected") &&
              PlaylistAddReceipts.shared.pending(PlaylistAddReceipts.scope(playlistID: "rejected") + ".multi-video") == nil)
        NetworkQuality.shared.connected = true
        libraryBridge.responses["rejected"] = (false, "server rejected the edit")
        libraryBridge.rejectedDestinations = ["rejected"]
        service.members["VLrejected"] = []
        rejected.tap()
        while rejected.adding { await Task.yield() }
        libraryBridge.responses["rejected"] = (true, "row-retry")
        libraryBridge.rejectedDestinations = []
        rejected.tap()
        while rejected.adding { await Task.yield() }
        check("a definitively rejected destination can be added again",
              libraryBridge.destinations.filter { $0 == "rejected" }.count == 2 && rejected.dismissed)
        for id in ids + ["late", "rejected"] {
            PlaylistAddReceipts.shared.forget(PlaylistAddReceipts.scope(playlistID: id) + ".multi-video")
        }
        NotificationCenter.default.removeObserver(observer)
        if failures > 0 { exit(1) }
    }
}
