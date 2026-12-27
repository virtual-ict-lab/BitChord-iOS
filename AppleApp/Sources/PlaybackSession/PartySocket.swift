import Foundation
import BitChordShared

/// Per-connection liveness shared by the reader and the ping loop.
final class PartySocketActivity: @unchecked Sendable {
    private let lock = NSLock()
    private var lastFrameMs: Int64
    private var welcomed = false

    init(nowMs: Int64) {
        lastFrameMs = nowMs
    }

    func received(type: String?, at nowMs: Int64) {
        guard let type else { return }
        lock.withLock {
            if type == "welcome" { welcomed = true }
            if welcomed { lastFrameMs = nowMs }
        }
    }

    var hasWelcomed: Bool { lock.withLock { welcomed } }

    func hasTimedOut(at nowMs: Int64) -> Bool {
        // The normal heartbeat and clock-ping interval is five seconds.
        lock.withLock { nowMs - lastFrameMs >= 15_000 }
    }
}

/// `URLSessionWebSocketTask` for a Listen Together party, registered as
/// `PartySocketBridge.Impl` at launch.
///
/// # Why the socket is here and not in Kotlin
///
/// Ktor's `ktor-client-websockets` is an empty shell on Darwin — the artifact
/// resolves, the dependency graph is correct, and the package contains nothing.
/// And `NSURLSessionWebSocketTask` through Kotlin/Native's ObjC interop is a losing
/// fight: `NSMutableURLRequest.setValue(_:forHTTPHeaderField:)` does not resolve
/// under any spelling, and a token has to travel in a header.
///
/// In Swift it is short, native, and gives the two things this protocol needs and
/// that the portable layer cannot have: a close code, and a platform ping answered
/// by `URLSession` without a round trip through the party.
///
/// # What this does not do
///
/// PartySession interprets playback, queue and membership. The socket reads the
/// envelope type to identify a welcome, track liveness, and stop reconnecting
/// when the server ends the session with a bye.
///
/// # Why the loop is written with `async` rather than a callback chain
///
/// Because the previous version of it did not work, and the way it failed is worth
/// recording. Its read loop registered a `receive` callback and returned
/// immediately, and its caller — which assumed the read loop *blocked* until the
/// socket ended — therefore read that return as "the socket is finished". The
/// consequence was a reconnect every half second: the ping timer, scheduled five
/// seconds out, was cancelled before it could ever fire, so the party's clock was
/// never measured and the party never synchronised; and the backoff, which is
/// supposed to be the thing that stops a dead server being hammered, was slept
/// through on the way into the next attempt rather than before it. It compiled, it
/// linked, and it reconnected in a loop for as long as the app was open.
///
/// The shape here is the one that cannot have that bug: `await readLoop` is a
/// suspension that only returns when the socket really has ended, and the backoff
/// happens after it, before the next attempt, and is cancellable.
final class PartySocket: NSObject, PartySocketBridgeImpl, URLSessionTaskDelegate, @unchecked Sendable {

    /// How often to measure the clock. Five seconds is a third of a sync tolerance.
    private static let pingIntervalSeconds: Double = 5

    /// Grows because a server that is down will stay down, and hammering it does not
    /// make it come back sooner; capped because a party somebody is waiting to join
    /// should not stay unreachable for minutes after the server comes back.
    private static let maxBackoffSeconds: Double = 30

    private static let shared = PartySocket()

    // Party credentials belong to a single membership on the selected server.
    // Keep both the upgrade and the fallback membership check out of shared storage.
    private static func makeSession(resourceTimeout: TimeInterval? = nil) -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        if let resourceTimeout { configuration.timeoutIntervalForResource = resourceTimeout }
        return URLSession(configuration: configuration, delegate: shared, delegateQueue: nil)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    /// Guards the fields below.
    ///
    /// Not a hot path — a control, a report and a connect or two a second at most —
    /// so a lock is the honest answer, and it is the only thing that makes
    /// `@unchecked Sendable` true rather than aspirational. `sendRaw` and `stop` are
    /// called from whichever thread the caller happens to be on, including Kotlin's.
    private let lock = NSLock()

    private var task: URLSessionWebSocketTask?
    private var session: URLSession?
    private var loop: Task<Void, Never>?
    private var membershipID: UUID?
    private var readyConnectionID: UUID?
    private var selectionPong: AsyncStream<Bool>.Continuation?

    /// Registered at launch. See `BitChordApp`.
    static func register() {
        PartySocketBridge.shared.setImpl(value: shared)
    }

    // MARK: - PartySocketBridgeImpl

    func connect(base: String, code: String, token: String, onFrame callback: PartySocketBridgeFrameCallback) {
        stop()
        lock.withLock {
            let id = UUID()
            membershipID = id
            loop = Task.detached(priority: .userInitiated) { [weak self] in
                await self?.run(base: base, code: code, token: token, membership: id, onFrame: callback)
            }
        }
    }

    func sendRaw(json: String) -> Bool {
        let (live, connection) = lock.withLock { (task, readyConnectionID) }
        guard let live, let connection else { return false }

        // Keep controls tied to this connection. A failed write must not leave
        // the socket looking usable or replay an ambiguous queue edit later.
        live.send(.string(json)) { [weak self, weak live] error in
            guard error != nil, let live else { return }
            self?.retire(live, connection: connection)
        }
        return true
    }

    private func retire(_ live: URLSessionWebSocketTask, connection: UUID) {
        let shouldCancel = lock.withLock {
            guard task === live, readyConnectionID == connection else { return false }
            readyConnectionID = nil
            selectionPong?.finish()
            selectionPong = nil
            return true
        }
        if shouldCancel { live.cancel(with: .goingAway, reason: nil) }
    }

    static var readyConnection: UUID? {
        shared.lock.withLock { shared.readyConnectionID }
    }

    static func reconnectIfCurrent(_ connection: UUID) {
        let live = shared.lock.withLock { shared.readyConnectionID == connection ? shared.task : nil }
        if let live { shared.retire(live, connection: connection) }
    }

    /// Send a selection in order on one welcomed connection. A pong confirms
    /// the peer received the preceding frames before the caller drops the selection.
    static func sendSelection(_ frames: [String], connection: UUID) async -> Bool {
        await shared.sendSelection(frames, connection: connection)
    }

    private func sendSelection(_ frames: [String], connection: UUID) async -> Bool {
        guard let live = lock.withLock({ readyConnectionID == connection ? task : nil }) else { return false }
        do {
            for frame in frames {
                guard !Task.isCancelled, lock.withLock({ readyConnectionID == connection }) else { return false }
                try await live.send(.string(frame))
            }
            // The party server reads and handles one message at a time. A transport
            // pong also avoids adding another frame to the party's message budget.
            if await waitForPong(live, connection: connection) { return true }
        } catch {
            // Retain the selection for the next welcomed socket.
        }
        guard !Task.isCancelled else { return false }
        retire(live, connection: connection)
        return false
    }

    private func waitForPong(_ task: URLSessionWebSocketTask, connection: UUID) async -> Bool {
        let (replies, reply) = AsyncStream<Bool>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let watching = lock.withLock {
            guard readyConnectionID == connection else { return false }
            selectionPong = reply
            return true
        }
        guard watching else { return false }
        defer {
            lock.withLock {
                if readyConnectionID == connection { selectionPong = nil }
            }
        }
        task.sendPing { error in
            reply.yield(error == nil)
            reply.finish()
        }
        return await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                var iterator = replies.makeAsyncIterator()
                return await iterator.next() ?? false
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(5))
                return false
            }
            let answered = await group.next() ?? false
            group.cancelAll()
            reply.finish()
            return answered
        }
    }

    func stop() {
        stop(membership: nil)
    }

    private func stop(membership: UUID?) {
        let (live, session, loop) = lock.withLock { () -> (URLSessionWebSocketTask?, URLSession?, Task<Void, Never>?) in
            if let membership, membership != membershipID { return (nil, nil, nil) }
            let taken = (task, self.session, self.loop)
            membershipID = nil
            readyConnectionID = nil
            selectionPong?.finish()
            selectionPong = nil
            task = nil
            self.session = nil
            self.loop = nil
            return taken
        }

        // Cancelling the loop is what actually unblocks the read: a cancelled
        // `receive` throws, and that is the only way out of an await that would
        // otherwise sit there until the server's idle timeout.
        loop?.cancel()
        live?.cancel(with: .goingAway, reason: nil)
        session?.invalidateAndCancel()
    }

    // MARK: - The loop

    private func run(
        base: String, code: String, token: String, membership: UUID, onFrame callback: PartySocketBridgeFrameCallback
    ) async {
        var attempt = 0
        var nextMembershipCheckMs: Int64 = 0
        while !Task.isCancelled {
            guard let url = Self.socketURL(base: base, code: code) else { return }
            var request = URLRequest(url: url)
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")

            let session = Self.makeSession()
            let task = session.webSocketTask(with: request)
            let connection = UUID()
            let activity = PartySocketActivity(nowMs: Self.localNowMs())
            let opening = PartyWelcomeBuffer()
            let installed = lock.withLock {
                guard membershipID == membership else { return false }
                self.session = session
                self.task = task
                return true
            }
            guard installed else { session.invalidateAndCancel(); return }
            task.resume()

            let handshakeStatus = await withTaskGroup(of: Void.self, returning: Int?.self) { group in
                group.addTask {
                    await Self.read(task: task) { [weak self] text in
                        guard let self else { return false }
                        let type = Self.frameType(text)
                        return await self.deliver(text, type: type, task: task, connection: connection,
                                                  membership: membership, activity: activity, opening: opening, callback: callback)
                    }
                }
                group.addTask { await Self.ping(task: task, activity: activity) }
                await group.next()
                let status = (task.response as? HTTPURLResponse)?.statusCode
                group.cancelAll()
                task.cancel(with: .goingAway, reason: nil)
                session.invalidateAndCancel()
                return status
            }

            let terminalFrame: String?
            let now = Self.localNowMs()
            if activity.hasWelcomed {
                terminalFrame = nil
                nextMembershipCheckMs = 0
            } else if Self.shouldConfirmMembership(status: handshakeStatus, attempt: attempt),
                      now >= nextMembershipCheckMs, !Task.isCancelled {
                // A reverse proxy can reject the upgrade while the room and
                // membership remain valid. Confirm with the authenticated API.
                nextMembershipCheckMs = now + 60_000
                terminalFrame = await Self.confirmMembership(base: base, code: code, token: token)
            } else {
                terminalFrame = nil
            }
            let wasReady = await MainActor.run { () -> Bool? in
                let previous = self.lock.withLock { () -> Bool? in
                    guard self.membershipID == membership, self.task === task else { return nil }
                    let wasReady = activity.hasWelcomed
                    self.readyConnectionID = nil
                    self.selectionPong?.finish()
                    self.selectionPong = nil
                    self.task = nil
                    self.session = nil
                    return wasReady
                }
                guard let previous else { return nil }
                if let terminalFrame {
                    callback.onFrame(json: terminalFrame)
                    self.stop(membership: membership)
                    return nil
                }
                callback.onFrame(json: nil)
                return previous
            }
            guard let wasReady else { return }
            attempt = wasReady ? 0 : min(attempt + 1, 6)
            let seconds = min(0.5 * pow(2.0, Double(attempt)), Self.maxBackoffSeconds)
            try? await Task.sleep(for: .milliseconds(Int(seconds * 1_000)))
        }
    }

    @MainActor
    private func deliver(_ text: String, type: String?, task: URLSessionWebSocketTask, connection: UUID,
                         membership: UUID, activity: PartySocketActivity, opening: PartyWelcomeBuffer,
                         callback: PartySocketBridgeFrameCallback) -> Bool {
        let welcomed = activity.hasWelcomed
        guard lock.withLock({
            membershipID == membership && self.task === task && (!welcomed || readyConnectionID == connection)
        }) else { return false }

        var message = text
        if !welcomed {
            switch type {
            case "welcome":
                guard let snapshot = opening.welcome(text: text) else { return true }
                guard lock.withLock({
                    guard membershipID == membership, self.task === task else { return false }
                    readyConnectionID = connection
                    return true
                }) else { return false }
                message = snapshot
            case "state", "queue", "members":
                opening.collect(text: text)
                return true
            case "bye":
                break
            default:
                return true
            }
        } else if type == "welcome" { return true }
        activity.received(type: type, at: Self.localNowMs())
        callback.onFrame(json: message)
        if type == "bye" { stop(membership: membership); return false }
        return true
    }

    private static func confirmMembership(base: String, code: String, token: String) async -> String? {
        guard let url = URL(string: base + "/api/parties/" + code) else { return nil }
        var request = URLRequest(url: url, timeoutInterval: 4)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let client = makeSession(resourceTimeout: 8)
        defer { client.invalidateAndCancel() }
        guard let (bytes, response) = try? await client.bytes(for: request),
              let http = response as? HTTPURLResponse, let responseURL = http.url,
              responseURL.scheme?.lowercased() == url.scheme?.lowercased(),
              responseURL.host?.lowercased() == url.host?.lowercased(),
              responseURL.port == url.port, responseURL.path == url.path,
              [401, 404, 410].contains(http.statusCode) else { return nil }
        // A successful membership lookup can include the entire queue. Only
        // a small, well-formed error response can end the reconnect loop.
        var data = Data()
        do {
            for try await byte in bytes {
                guard data.count < 16_384 else { return nil }
                data.append(byte)
            }
        } catch { return nil }
        return terminalMembershipFrame(status: http.statusCode, data: data)
    }

    private static func shouldConfirmMembership(status: Int?, attempt: Int) -> Bool {
        // URLSession sometimes omits the upgrade response entirely.
        if let status { return [401, 404, 410].contains(status) }
        return attempt >= 2
    }

    private static func terminalMembershipFrame(status: Int, data: Data) -> String? {
        guard let body = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let code = body["error"] as? String else { return nil }
        switch (status, code) {
        case (401, "bad_token"):
            return #"{"type":"bye","reason":"This party membership has expired. Join the party again."}"#
        case (404, "no_such_party"), (410, "no_such_party"):
            return #"{"type":"bye","reason":"This party is no longer available."}"#
        default:
            return nil
        }
    }

    private static func read(
        task: URLSessionWebSocketTask,
        receive: @Sendable (String) async -> Bool
    ) async {
        while !Task.isCancelled {
            guard let message = try? await task.receive() else { return }
            let text: String?
            switch message {
            case .string(let value): text = value
            case .data(let value): text = String(data: value, encoding: .utf8)
            @unknown default: text = nil
            }
            if let text, !text.isEmpty, !(await receive(text)) { return }
        }
    }

    /// Keep the connection measured at both layers.
    ///
    /// Two pings, deliberately, because they answer different questions. The platform
    /// one keeps the transport itself alive and is answered by `URLSession` without
    /// travelling through the party at all; the protocol one is the only thing that
    /// can turn the server's clock into this device's, because the server's reading
    /// has to come back attached to a local one.
    ///
    /// The first one goes out immediately rather than after an interval. The clock is
    /// the thing everything else waits on — until it is measured, every position is a
    /// guess — and a party that spends its first five seconds unsynchronised is five
    /// seconds of every member hearing the wrong bar.
    private static func ping(task: URLSessionWebSocketTask, activity: PartySocketActivity) async {
        while !Task.isCancelled, !activity.hasTimedOut(at: localNowMs()) {
            task.sendPing { error in
                if error != nil { task.cancel(with: .goingAway, reason: nil) }
            }
            task.send(.string(PartyOutgoingJson.shared.ping(clientMs: localNowMs()))) { _ in }
            try? await Task.sleep(for: .seconds(pingIntervalSeconds))
        }
    }

    // MARK: - Clocks and addresses

    /// `ws`/`wss` from the configured `http`/`https` base, with the party's path.
    ///
    /// A party socket is a plain upgrade of the same host, so the scheme follows the
    /// server's rather than being chosen independently: a listener who pointed the
    /// app at `http://` for a LAN party server has already said they want no
    /// transport security, and silently upgrading them to `wss://` would fail to
    /// connect rather than protect them.
    static func socketURL(base: String, code: String) -> URL? {
        let trimmed = base.trimmingCharacters(in: .whitespacesAndNewlines)
        let ws: String
        let lowercased = trimmed.lowercased()
        if lowercased.hasPrefix("https://") {
            ws = "wss://" + trimmed.dropFirst("https://".count)
        } else if lowercased.hasPrefix("http://") {
            ws = "ws://" + trimmed.dropFirst("http://".count)
        } else {
            ws = "wss://" + trimmed
        }
        return URL(string: ws + "/ws/parties/" + code)
    }

    private static func frameType(_ text: String) -> String? {
        guard let data = text.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        guard let type = object["type"] as? String else { return nil }
        // Stopping on a malformed bye would leave the coordinator holding
        // a live membership with no socket and no reconnect task.
        if type == "bye", PartyFrameCodec.shared.decode(text: text) == nil { return nil }
        return type
    }

    private static let localClockStart = ContinuousClock.now

    /// Process-local monotonic milliseconds, including time spent asleep.
    static func localNowMs() -> Int64 {
        let elapsed = localClockStart.duration(to: .now).components
        return elapsed.seconds * 1_000 + elapsed.attoseconds / 1_000_000_000_000_000
    }
}
