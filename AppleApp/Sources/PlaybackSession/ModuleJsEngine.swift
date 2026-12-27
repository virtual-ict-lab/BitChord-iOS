import Foundation
import BitChordShared

/// Apple host for the legacy source protocol. Modules can persist state
/// between search and playback. Each approved source and script URL has
/// a private pool of serial interpreters and an ephemeral HTTP session.
/// Only the bounded operations in ModuleScriptHost are available to scripts.
final class ModuleJsEngine: NSObject, ModuleEngineImpl {
    static let shared = ModuleJsEngine()

    /// How many modules stay resident.
    ///
    /// Has to cover a whole index, not a working set: a search fans out to every
    /// module at once, so a cap below the index size means each search evicts
    /// engines that same search is still using.
    private static let maxModules = 12

    /// How many callers one module can serve at once.
    ///
    /// Sized against the download queue's own width: enough that workers are not
    /// queueing behind each other on the one slow module in an index, few enough
    /// that a three-module index is nine interpreters and not thirty.
    private static let enginesPerModule = 3
    // Each active runtime has its own memory ceiling. Limit their total as well.
    private let workers = ModuleWorkers(limit: ModuleJsEngine.maxModules)
    // MARK: - Pools

    private final class Pool {
        let fetchBase: String
        let script: String
        let transport = ModuleTransport()
        let lock = NSCondition()
        /// The ones nobody is inside right now.
        var free: [Engine] = []
        var running: [ObjectIdentifier: ModuleScriptRuntime] = [:]
        var revoked = false
        /// Engines made or being made. The claim that stops two callers both growing.
        var started = 0
        /// Monotonic stamp for LRU eviction; the lowest is the coldest.
        var lastUsed: UInt64 = 0

        init(fetchBase: String, script: String) {
            self.fetchBase = fetchBase
            self.script = script
        }
    }

    /// The host never holds its engine. Closing a runtime releases the Kotlin
    /// bindings, even if the Apple side has already dropped its pool.
    private final class Host: NSObject, ModuleScriptHost {
        let base: String
        let transport: ModuleTransport
        var current: ModuleReply?

        init(base: String, transport: ModuleTransport) {
            self.base = base
            self.transport = transport
        }

        func fetchText(url: String, method: String, headersJson: String, body: String?) -> String {
            guard let reply = current, reply.isPending,
                  let request = ModuleRequest.make(
                    url, relativeTo: base, method: method, headersJSON: headersJson, body: body
                  )
            else { return #"{"status":0,"ok":false,"body":""}"# }
            let (status, text) = transport.perform(request, whilePending: reply)
            return "{\"status\":\(status),\"ok\":\(status >= 200 && status < 300),"
                + "\"body\":\(ModuleJsEngine.quote(text))}"
        }

        func pause(milliseconds: Int32) {
            guard let current else { return }
            let delay = min(max(0, Int(milliseconds)), 10_000)
            let end = DispatchTime.now() + .milliseconds(delay)
            while current.isPending {
                let now = DispatchTime.now().uptimeNanoseconds
                guard now < end.uptimeNanoseconds else { return }
                Thread.sleep(forTimeInterval: min(0.2, Double(end.uptimeNanoseconds - now) / 1e9))
            }
        }
    }

    private final class Engine {
        private let queue = DispatchQueue(label: "app.bitchord.BitChord.module.\(UUID().uuidString)")
        let runtime: ModuleScriptRuntime
        private let host: Host
        private(set) var reusable = false

        init?(script: String, fetchBase: String, transport: ModuleTransport = ModuleTransport(),
              starting reply: ModuleReply, runtime: ModuleScriptRuntime = ModuleScriptRuntime()) {
            self.runtime = runtime
            host = Host(base: fetchBase, transport: transport)
            let ready = queue.sync {
                host.current = reply
                defer { host.current = nil }
                let code = ModuleScript.preprocess(script)
                return runtime.initialize(script: code, host: host, budgetMillis: reply.budgetMillis)
            }
            guard ready else { return nil }
        }

        func run(export: String, input: String, quality: String, reply: ModuleReply) -> String? {
            queue.sync {
                host.current = reply
                defer { host.current = nil }
                let value = runtime.runExport(name: export, input: input, quality: quality,
                                              budgetMillis: reply.budgetMillis)
                reusable = reply.isPending && runtime.canReuse()
                return value
            }
        }

        // Last reference only. No evaluation can still be using this runtime.
        deinit { runtime.dispose() }
    }
    private let poolsLock = NSLock()
    private var pools: [ModuleIdentity: Pool] = [:]
    // Eviction must not make a still-running worker invisible to revoke().
    // The worker, never this registry, retains such a pool until it returns.
    private struct Evicted {
        let id: String
        weak var pool: Pool?
    }
    private var evicted: [Evicted] = []
    private var clock: UInt64 = 0

    // MARK: - ModuleEngineImpl

    func revoke(namespace: String) {
        // Remove only the replaced source. Each new grant has a new namespace,
        // even if its address and module ID are unchanged.
        let retired = poolsLock.withLock {
            let matches = pools.keys.filter { $0.moduleID.hasPrefix(namespace + ":") }
            var removed = matches.compactMap { pools.removeValue(forKey: $0) }
            evicted.removeAll { entry in
                guard let pool = entry.pool else { return true }
                guard entry.id.hasPrefix(namespace + ":") else { return false }
                removed.append(pool)
                return true
            }
            return removed
        }
        for pool in retired {
            pool.lock.lock()
            pool.revoked = true
            let running = Array(pool.running.values)
            let idle = pool.free
            pool.free.removeAll()
            pool.started -= idle.count
            pool.lock.broadcast()
            pool.lock.unlock()
            pool.transport.invalidate()
            running.forEach { $0.interrupt() }
            // Let idle interpreters close outside both pool locks.
            withExtendedLifetime(idle) {}
        }
    }

    func search(
        moduleId: String,
        scriptUrl: String,
        query: String,
        tier: String?,
        owner: ModuleSource,
        callback: ModuleEngineRowsCallback
    ) {
        answer(moduleId: moduleId, scriptUrl: scriptUrl, export: "searchTracks",
               input: query, tier: tier, owner: owner) { json, error in
            callback.onResult(json: json, error: error)
        }
    }

    func stream(
        moduleId: String,
        scriptUrl: String,
        trackId: String,
        tier: String?,
        owner: ModuleSource,
        callback: ModuleEngineStreamCallback
    ) {
        answer(moduleId: moduleId, scriptUrl: scriptUrl, export: "getTrackStreamUrl",
               input: trackId, tier: tier, owner: owner) { json, error in
            callback.onResult(json: json, error: error)
        }
    }

    private func answer(
        moduleId: String,
        scriptUrl: String,
        export: String,
        input: String,
        tier: String?,
        owner: ModuleSource,
        then: @escaping @Sendable (String?, String?) -> Void
    ) {
        let trimmed = scriptUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let identity = ModuleIdentity(moduleID: moduleId, scriptURL: trimmed) else {
            then(nil, "Invalid module script URL")
            return
        }
        let quality = Self.moduleQuality(tier)
        let reply = ModuleReply(authorized: { owner.allowsExecution() }, handler: then)
        Task.detached(priority: .utility) { [self] in
            guard reply.isPending else { return }
            let pool: Pool
            if let loaded = existingPool(identity) {
                pool = loaded
            } else {
                guard let script = try? await Self.downloadScript(trimmed, owner: owner) else {
                    reply.finish(nil, "Could not download the module script")
                    return
                }
                guard reply.isPending else { return }
                guard let loaded = loadPool(identity: identity, script: script, owner: owner) else {
                    reply.finish(nil, "Module permission withdrawn")
                    return
                }
                pool = loaded
            }
            // Blocking fetch and pool waits must not occupy a Kotlin dispatcher
            // or a Swift cooperative worker.
            workers.submit(reply) { [self] in
                guard let engine = acquire(pool: pool, reply: reply) else {
                    reply.finish(nil, "No module engine available")
                    return
                }
                let result = engine.run(export: export, input: input, quality: quality, reply: reply)
                release(engine, pool: pool)
                guard reply.isPending else { return }
                guard let result, result.utf8.count <= ModuleRequest.byteLimit else {
                    reply.finish(nil, "Module execution failed")
                    return
                }
                if Self.envelopeError(result) != nil {
                    // Provider errors can echo credentials, URLs or a response body.
                    reply.finish(nil, "Module rejected request")
                } else {
                    reply.finish(result, nil)
                }
            }
        }
    }
    private static func envelopeError(_ json: String) -> String? {
        guard let data = json.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let error = object["error"] as? String, !error.isEmpty,
              // Only a bare envelope counts. A module that answers with rows that
              // happen to carry an `error` field is answering, not refusing.
              object.count <= 2
        else { return nil }
        return error
    }

    // MARK: - Pool management

    private func existingPool(_ identity: ModuleIdentity) -> Pool? {
        poolsLock.lock()
        clock &+= 1
        let pool = pools[identity]
        if let pool { pool.lastUsed = clock }
        poolsLock.unlock()
        return pool
    }

    private func loadPool(identity: ModuleIdentity, script: String, owner: ModuleSource) -> Pool? {
        poolsLock.lock()
        defer { poolsLock.unlock() }
        guard owner.allowsExecution() else { return nil }
        clock &+= 1
        if let existing = pools[identity] {
            existing.lastUsed = clock
            return existing
        }
        if pools.count >= Self.maxModules,
           let coldest = pools.min(by: { $0.value.lastUsed < $1.value.lastUsed })?.key {
            // Existing callers retain the pool until they finish. Clearing its
            // free list here could strand waiters or tear down a running context.
            evicted.removeAll { $0.pool == nil }
            if let old = pools.removeValue(forKey: coldest) {
                evicted.append(Evicted(id: coldest.moduleID, pool: old))
            }
        }
        let pool = Pool(fetchBase: identity.scriptURL, script: script)
        pool.lastUsed = clock
        pools[identity] = pool
        return pool
    }

    private func acquire(pool: Pool, reply: ModuleReply) -> Engine? {
        let deadline = Date().addingTimeInterval(min(ModuleRequest.timeout, Double(reply.budgetMillis) / 1000))
        pool.lock.lock()
        while !pool.revoked && pool.free.isEmpty && pool.started >= Self.enginesPerModule {
            guard pool.lock.wait(until: deadline) else {
                pool.lock.unlock()
                return nil
            }
        }
        guard !pool.revoked else {
            pool.lock.unlock()
            return nil
        }
        if let engine = pool.free.popLast() {
            pool.running[ObjectIdentifier(engine.runtime)] = engine.runtime
            pool.lock.unlock()
            return engine
        }
        let runtime = ModuleScriptRuntime()
        pool.running[ObjectIdentifier(runtime)] = runtime
        pool.started += 1
        pool.lock.unlock()
        let engine = reply.isPending ? Engine(
            script: pool.script, fetchBase: pool.fetchBase, transport: pool.transport,
            starting: reply, runtime: runtime
        ) : nil
        if engine == nil {
            pool.lock.lock()
            pool.running.removeValue(forKey: ObjectIdentifier(runtime))
            pool.started -= 1
            pool.lock.signal()
            pool.lock.unlock()
        }
        return engine
    }

    private func release(_ engine: Engine, pool: Pool) {
        pool.lock.lock()
        pool.running.removeValue(forKey: ObjectIdentifier(engine.runtime))
        if !pool.revoked && engine.reusable { pool.free.append(engine) }
        else { pool.started -= 1 }
        pool.lock.signal()
        pool.lock.unlock()
    }

    // MARK: - Engine construction

    private struct ModuleError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    private static func downloadScript(_ url: String, owner: ModuleSource) async throws -> String {
        try await withCheckedThrowingContinuation { continuation in
            SourceBridge.shared.downloadScript(url: url, owner: owner, callback: ScriptResult { body, message in
                if let body {
                    continuation.resume(returning: body)
                } else {
                    continuation.resume(
                        throwing: ModuleError(message: message ?? "script download failed")
                    )
                }
            })
        }
    }

    /// Encode the response body as a single JSON string for the fetch shim.
    private static func quote(_ value: String) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: [value]))
            ?? Data(#"[""]"#.utf8)
        let array = String(data: data, encoding: .utf8) ?? #"[""]"#
        return String(array.dropFirst().dropLast())
    }

    /// Translate resolver tiers into the legacy module protocol's names.
    private static func moduleQuality(_ tier: String?) -> String {
        switch tier {
        case "LOSSLESS": return "LOSSLESS"
        case "HIGH", "BEST": return "HIGH"
        case "MEDIUM": return "LOW"
        default: return ""
        }
    }

}

// MARK: - Wiring

enum ModuleEngineWiring {
    static func install() {
        ModuleEngine.shared.setImpl(value: ModuleJsEngine.shared)
    }
}

/// The shared bridge's callback, which is a protocol rather than a closure.
private final class ScriptResult: SourceBridgeStreamCallback {
    private let handler: (String?, String?) -> Void
    init(_ handler: @escaping (String?, String?) -> Void) { self.handler = handler }
    func onResult(json: String?, message: String?) { handler(json, message) }
}
