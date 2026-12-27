import Foundation
import Observation
import BitChordShared

/// Bounded, latest-only presence scheduling. Heartbeats never use this budget.
struct DiscordPresencePacer {
    private var sentAt: [TimeInterval] = []
    private var lastPayload: String?

    mutating func resetDelivery() { lastPayload = nil }

    /// nil means unchanged; zero means send now. Clears share the rolling budget
    /// but may bypass the normal spacing, so pausing normally clears immediately.
    mutating func delay(for payload: String, at now: TimeInterval) -> TimeInterval? {
        if let lastPayload, Self.equivalent(lastPayload, payload) { return nil }
        sentAt.removeAll { now - $0 >= 20.1 }
        let clear = Self.activities(payload)?.isEmpty == true
        var delay = clear ? 0 : max(0, (sentAt.last ?? (now - 4.1)) + 4.1 - now)
        if sentAt.count >= 5 { delay = max(delay, sentAt[0] + 20.1 - now) }
        return delay
    }

    mutating func record(_ payload: String, at now: TimeInterval) {
        sentAt.removeAll { now - $0 >= 20.1 }
        sentAt.append(now)
        lastPayload = payload
    }

    private static func activities(_ payload: String) -> [[String: Any]]? {
        guard let data = payload.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let d = object["d"] as? [String: Any] else { return nil }
        return d["activities"] as? [[String: Any]]
    }

    private static func signature(_ payload: String) -> (Data, Double?, Double?)? {
        guard let data = payload.data(using: .utf8),
              var object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              var d = object["d"] as? [String: Any],
              var activities = d["activities"] as? [[String: Any]] else { return nil }
        d.removeValue(forKey: "since")
        let timestamps = activities.first?["timestamps"] as? [String: NSNumber]
        if !activities.isEmpty { activities[0].removeValue(forKey: "timestamps") }
        d["activities"] = activities
        object["d"] = d
        guard let body = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else { return nil }
        return (body, timestamps?["start"]?.doubleValue, timestamps?["end"]?.doubleValue)
    }

    static func equivalent(_ lhs: String, _ rhs: String) -> Bool {
        guard let a = signature(lhs), let b = signature(rhs) else { return lhs == rhs }
        func close(_ x: Double?, _ y: Double?) -> Bool {
            switch (x, y) {
            case (nil, nil): return true
            case let (x?, y?): return abs(x - y) <= 1500
            default: return false
            }
        }
        // Load/state callbacks can sample the same playback timeline a little
        // apart. Real seeks, track/cover/settings changes still produce updates.
        return a.0 == b.0 && close(a.1, b.1) && close(a.2, b.2)
    }
}

/// Discord user gateway — IDENTIFY + OP 3 presence, heartbeat from HELLO.
///
/// Discord drops gateway connections as a matter of course: it asks clients to
/// reconnect (op 7), invalidates sessions (op 9), and a Mac that sleeps or changes
/// network loses the socket without either. The connection is therefore treated as
/// something to keep alive during an approved session. Fatal errors terminate
/// that session, while temporary interruptions may reconnect until disabled.
@Observable final class DiscordGateway: NSObject, URLSessionWebSocketDelegate {
    static let shared = DiscordGateway()
    /// Transport state, not proof that another user can see the activity.
    private(set) var connectionStatus = "Disconnected"
    private(set) var lastFailure = "none"
    private(set) var presenceSent = false
    var diagnosticSummary: String {
        "discord=\(connectionStatus) presence_sent=\(presenceSent) last_failure=\(lastFailure)"
    }
    private var session: URLSession?
    private var task: URLSessionWebSocketTask?
    private var heartbeat: Timer?
    private var reconnectTimer: Timer?
    private var seq: Int64?
    private var token: String?
    /// Presence sent before IDENTIFY is answered gets the socket closed with 4003,
    /// so updates wait for READY.
    private var ready = false
    /// No ACK for the previous beat means the connection is a zombie.
    private var awaitingAck = false
    /// The latest presence, re-sent after every READY.
    private var lastPresence: String?
    private struct ArtworkCacheEntry {
        let asset: String?
        let expires: TimeInterval
        let failures: Int
    }
    private var artworkCache: [String: ArtworkCacheEntry] = [:]
    private var artworkURLs: [String] = []
    private var coverStableAt: TimeInterval = 0
    private var artworkRequest: UUID?
    private var artworkNetworkGeneration = 0
    private var nextArtworkRequest: TimeInterval = 0
    private var artworkRateLimitedUntil: TimeInterval = 0
    private var presenceTimer: Timer?
    private var presenceClearAt: TimeInterval?
    private var presencePacer = DiscordPresencePacer()
    @ObservationIgnored var presenceClock: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    // As with the rest of the gateway, this runs on the main delegate queue.
    @ObservationIgnored var onRejection: (() -> Void)?
    private var failures = 0
    /// Bumped on every connect, so callbacks from a socket already replaced are ignored.
    private var generation = 0

    /// Close codes after which reconnecting cannot help: a bad token or a
    /// rejected IDENTIFY will be rejected again.
    private static let fatalCloseCodes: Set<Int> = [4004, 4010, 4011, 4012, 4013, 4014]

    func connect(token: String) {
        guard DiscordBridge.shared.isAllowed(), !token.isEmpty else { disconnect(); return }
        // Calling twice in one consented session must not reset pending status.
        guard self.token != token || (task == nil && reconnectTimer == nil) else { return }
        disconnect()
        self.token = token
        failures = 0
        open()
    }

    func disconnect() {
        artworkRequest = nil
        artworkCache.removeAll()
        artworkURLs = []
        artworkRateLimitedUntil = 0
        token = nil
        lastPresence = nil
        presenceClearAt = nil
        tearDown()
        connectionStatus = "Disconnected"
        presenceSent = false
    }

    func updatePresence(title: String, artist: String, album: String?, positionMs: Int64, durationMs: Int64, speed: Float, videoId: String?, artworkUrl: String? = nil, thumbnailUrl: String? = nil,
                        artworkVideoId: String? = nil) {
        guard token != nil else { return }
        guard DiscordBridge.shared.isAllowed() else {
            clearPresence()
            return
        }
        let payload = DiscordBridge.shared.presencePayload(
            title: title, artist: artist, album: album,
            positionMs: positionMs, durationMs: durationMs, speed: speed, videoId: videoId
        )
        let urls = DiscordBridge.shared.artworkCandidates(
            catalogueUrl: artworkUrl, thumbnailUrl: thumbnailUrl, videoId: artworkVideoId ?? videoId
        )
        if urls != artworkURLs {
            artworkURLs = urls
            coverStableAt = presenceClock() + 0.5
        }
        presenceClearAt = nil
        lastPresence = payload
        flushPendingPresence()
    }

    /// Keep the last activity briefly while a party track changes or recovers.
    /// Repeated buffer events must not extend the same period of silence.
    func deferPresenceClearForParty() {
        guard lastPresence != nil, presenceClearAt == nil else { return }
        presenceClearAt = presenceClock() + 8
        flushPendingPresence()
    }

    /// Send an empty activity list, including after READY/reconnect. Simply
    /// suppressing future updates leaves the previous track on Discord.
    func clearPresence() {
        guard token != nil else { return }
        let status = PlatformSettings.shared.getString(key: "discord_status", default: "online")
        let object: [String: Any] = ["op": 3, "d": [
            "since": NSNull(), "status": status, "afk": false, "activities": []
        ] as [String: Any]]
        guard let data = try? JSONSerialization.data(withJSONObject: object),
              let payload = String(data: data, encoding: .utf8) else { return }
        artworkURLs = []
        presenceClearAt = nil
        lastPresence = payload
        flushPendingPresence()
    }

    /// Keep a usable thumbnail while a higher-priority cover is cooling down.
    private func artwork(at now: TimeInterval) -> (asset: String?, nextURL: String?, retryAt: TimeInterval?) {
        var nextURL: String?
        var retryAt: TimeInterval?
        for url in artworkURLs {
            if let cached = artworkCache[url], cached.expires > now {
                if let asset = cached.asset { return (asset, nextURL, retryAt) }
                retryAt = min(retryAt ?? .infinity, cached.expires)
            } else if nextURL == nil {
                nextURL = url
            }
        }
        return (nil, nextURL, retryAt)
    }

    private func presence(_ payload: String, with asset: String?) -> String {
        guard let asset, let data = payload.data(using: .utf8),
              var root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              var state = root["d"] as? [String: Any],
              var activities = state["activities"] as? [[String: Any]],
              !activities.isEmpty else { return payload }

        activities[0]["assets"] = ["large_image": asset]
        state["activities"] = activities
        root["d"] = state
        guard let encoded = try? JSONSerialization.data(withJSONObject: root) else { return payload }
        return String(decoding: encoded, as: UTF8.self)
    }

    private func resolveArtwork(_ url: String, token: String, at now: TimeInterval) {
        let request = UUID()
        let networkGeneration = artworkNetworkGeneration
        artworkRequest = request
        nextArtworkRequest = now + 4.1
        DiscordBridge.shared.resolveArtwork(token: token, url: url, callback: ArtworkResult { [weak self] asset, retry in
            guard let self, self.artworkRequest == request, DiscordBridge.shared.isAllowed() else { return }
            self.artworkRequest = nil
            let finished = self.presenceClock()
            if retry > 0 {
                // A 429 applies to the route. Keep the current cover eligible when the wait ends.
                self.artworkRateLimitedUntil = finished + retry
            } else if asset != nil || networkGeneration == self.artworkNetworkGeneration {
                // A failed request started before recovery must not cool down the new network.
                let failures = asset == nil ? min((self.artworkCache[url]?.failures ?? 0) + 1, 3) : 0
                if self.artworkCache[url] == nil, self.artworkCache.count >= 128, let first = self.artworkCache.min(by: { $0.value.expires < $1.value.expires })?.key {
                    self.artworkCache.removeValue(forKey: first)
                }
                let lifetime: TimeInterval = asset == nil ? [30, 120, 600][failures - 1] : 14400
                self.artworkCache[url] = ArtworkCacheEntry(asset: asset, expires: finished + lifetime, failures: failures)
            }
            PlaybackDebugLog.shared.record(asset == nil ? "Discord artwork unavailable" : "Discord artwork resolved")
            // The current song may have changed or paused while the request was in flight.
            self.flushPendingPresence()
        })
    }

    private final class ArtworkResult: DiscordBridgeArtworkCallback {
        private let completion: (String?, Double) -> Void
        init(_ completion: @escaping (String?, Double) -> Void) { self.completion = completion }
        func onResult(asset: String?, retrySeconds: Double) {
            DispatchQueue.main.async { self.completion(asset, retrySeconds) }
        }
    }

    func artworkNetworkChanged() {
        artworkNetworkGeneration &+= 1
        // Keep resolved assets and Discord's retry-after across network changes.
        artworkCache = artworkCache.filter { $0.value.asset != nil }
        flushPendingPresence()
    }

    func flushPendingPresence() {
        presenceTimer?.invalidate()
        presenceTimer = nil
        guard DiscordBridge.shared.isAllowed() else { disconnect(); return }
        guard ready, let token, let payload = lastPresence else { return }
        let now = presenceClock()
        if let presenceClearAt, now >= presenceClearAt {
            clearPresence()
            return
        }

        let artwork = artwork(at: now)
        let wire = presence(payload, with: artwork.asset)
        var nextWake = presenceClearAt.map { $0 - now }
        if let delay = presencePacer.delay(for: wire, at: now) {
            if delay == 0 {
                presencePacer.record(wire, at: now)
                send(wire)
            } else {
                nextWake = min(nextWake ?? .infinity, delay)
            }
        }

        // Only the latest track uses the single in-flight lookup. A failed
        // lookup wakes this timer again even when playback emits no updates.
        if artworkRequest == nil, artwork.nextURL != nil || artwork.retryAt != nil {
            let availableAt = artwork.nextURL == nil ? (artwork.retryAt ?? now) : now
            let eligibleAt = max(coverStableAt, nextArtworkRequest, artworkRateLimitedUntil, availableAt)
            if let url = artwork.nextURL, now >= eligibleAt {
                resolveArtwork(url, token: token, at: now)
            } else {
                nextWake = min(nextWake ?? .infinity, eligibleAt - now)
            }
        }

        if let nextWake {
            let expectedGeneration = generation
            let timer = Timer(fire: Date(timeIntervalSinceNow: max(0.01, nextWake)), interval: 0, repeats: false) { [weak self] _ in
                guard let self, self.generation == expectedGeneration else { return }
                self.flushPendingPresence()
            }
            presenceTimer = timer
            RunLoop.main.add(timer, forMode: .common)
        }
    }

    private func open() {
        tearDown()
        guard token != nil, DiscordBridge.shared.isAllowed() else { return }
        generation &+= 1
        connectionStatus = "Connecting to Discord"
        PlaybackDebugLog.shared.record("Discord connecting")
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        let session = URLSession(configuration: configuration, delegate: self, delegateQueue: .main)
        let url = URL(string: "wss://gateway.discord.gg/?v=9&encoding=json")!
        let t = session.webSocketTask(with: url)
        // An uncompressed user READY can exceed Foundation's default receive
        // limit. Set a bounded allowance before starting every replacement socket.
        t.maximumMessageSize = 16 * 1024 * 1024
        self.session = session
        task = t
        t.resume()
        listen(generation)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    private func tearDown() {
        generation &+= 1
        presenceTimer?.invalidate()
        presenceTimer = nil
        presencePacer.resetDelivery()
        heartbeat?.invalidate()
        heartbeat = nil
        reconnectTimer?.invalidate()
        reconnectTimer = nil
        ready = false
        presenceSent = false
        awaitingAck = false
        seq = nil
        task?.cancel(with: .goingAway, reason: nil)
        task = nil
        session?.finishTasksAndInvalidate()
        session = nil
    }

    /// Reconnects after a growing pause — 2s, 4s, 8s… up to a minute — so an outage
    /// is not met with a connection attempt every heartbeat.
    private func scheduleReconnect(closeCode: Int? = nil) {
        if let closeCode, Self.fatalCloseCodes.contains(closeCode) {
            DebugLog.shared.w(message: "Discord closed the gateway with \(closeCode); not reconnecting")
            disconnect()
            lastFailure = "gateway_close_\(closeCode)"
            connectionStatus = closeCode == 4004 ? "Discord login expired - sign in again" : "Discord rejected connection (\(closeCode))"
            PlaybackDebugLog.shared.record("Discord fatal close=\(closeCode)")
            onRejection?()
            return
        }
        guard token != nil, DiscordBridge.shared.isAllowed(), reconnectTimer == nil else { return }
        tearDown()
        failures += 1
        connectionStatus = "Reconnecting to Discord"
        if let closeCode, closeCode != 0 { lastFailure = "gateway_close_\(closeCode)" }
        PlaybackDebugLog.shared.record("Discord reconnect attempt=\(failures) close=\(closeCode ?? 0)")
        let delay = min(60, pow(2, Double(min(failures, 6))))
        let scheduled = generation
        reconnectTimer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
            guard let self, self.generation == scheduled, DiscordBridge.shared.isAllowed() else { return }
            self.reconnectTimer = nil
            self.open()
        }
    }

    private func listen(_ generation: Int) {
        task?.receive { [weak self] result in
            guard let self, generation == self.generation else { return }
            switch result {
            case .failure(let error):
                self.recordFailure("receive", error)
                self.scheduleReconnect(closeCode: self.task?.closeCode.rawValue)
            case .success(let message):
                switch message {
                case .string(let text):
                    self.handle(text)
                case .data(let data):
                    if let text = String(data: data, encoding: .utf8) { self.handle(text) }
                @unknown default: break
                }
                if generation == self.generation { self.listen(generation) }
            }
        }
    }

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask,
                    didCloseWith closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        guard webSocketTask === task else { return }
        scheduleReconnect(closeCode: closeCode.rawValue)
    }

    private func handle(_ text: String) {
        guard let data = text.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        if let s = obj["s"] as? Int { seq = Swift.Int64(s) }
        switch obj["op"] as? Int {
        case 10:
            guard let d = obj["d"] as? [String: Any], let interval = d["heartbeat_interval"] as? Double,
                  let token else { return }
            guard interval.isFinite, interval > 0, interval <= 3_600_000 else { scheduleReconnect(); return }
            startHeartbeat(interval / 1000)
            connectionStatus = "Authenticating with Discord"
            PlaybackDebugLog.shared.record("Discord HELLO received")
            send(DiscordBridge.shared.identifyPayload(token: token))
        case 0 where obj["t"] as? String == "READY":
            // Check the setting again: it may have changed while connecting.
            if !DiscordBridge.shared.isAllowed() {
                clearPresence()
            }
            ready = true
            failures = 0
            connectionStatus = "Connected to Discord"
            PlaybackDebugLog.shared.record("Discord READY received bytes=\(data.count)")
            flushPendingPresence()
        case 1:
            beat()
        case 11:
            awaitingAck = false
        case 7, 9:
            // Reconnect (7) or invalid session (9). This client never resumes, so
            // both mean a fresh IDENTIFY on a new socket.
            scheduleReconnect()
        default:
            break
        }
    }

    private func startHeartbeat(_ seconds: Double) {
        heartbeat?.invalidate()
        awaitingAck = false
        let scheduled = generation
        heartbeat = Timer.scheduledTimer(withTimeInterval: max(5, seconds), repeats: true) { [weak self] _ in
            guard let self, self.generation == scheduled, DiscordBridge.shared.isAllowed() else { return }
            if self.awaitingAck {
                self.scheduleReconnect()
                return
            }
            self.beat()
        }
    }

    private func beat() {
        awaitingAck = true
        send(DiscordBridge.shared.heartbeatPayload(seq: seq ?? 0))
    }

    private func send(_ text: String) {
        guard DiscordBridge.shared.isAllowed() else { return }
        let currentGeneration = generation
        // Never record the payload: IDENTIFY contains the account credential.
        let isPresence = text.data(using: .utf8).flatMap {
            try? JSONSerialization.jsonObject(with: $0) as? [String: Any]
        }?["op"] as? Int == 3
        task?.send(.string(text)) { [weak self] error in
            guard let self, self.generation == currentGeneration else { return }
            if let error {
                self.recordFailure("send", error)
                self.scheduleReconnect(closeCode: self.task?.closeCode.rawValue)
            } else if isPresence {
                self.presenceSent = true
                PlaybackDebugLog.shared.record("Discord presence transport send completed")
            }
        }
    }

    private func recordFailure(_ operation: String, _ error: Error) {
        // Only known domain names and numeric metadata. Descriptions, userInfo,
        // custom domains and gateway payloads may contain private account data.
        let failure = error as NSError
        let domain: String
        switch failure.domain {
        case NSPOSIXErrorDomain: domain = "POSIX"
        case NSURLErrorDomain: domain = "URL"
        default: domain = "other"
        }
        lastFailure = "\(operation)_error_\(failure.code)"
        PlaybackDebugLog.shared.record("Discord \(lastFailure) domain=\(domain) receive_limit=\(task?.maximumMessageSize ?? 0)")
    }
}
