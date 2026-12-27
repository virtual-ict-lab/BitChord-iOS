import Foundation

/// Hold the simulated bridge callback until the screen or permissions change.
@MainActor private final class PendingHealth {
    private var reply: CheckedContinuation<SourceHealthSnapshot?, Never>?

    func start(_ state: SourceListState, _ config: ConfigDocument) async -> Task<Void, Never> {
        let task = Task { @MainActor in
            await state.checkHealth(config) {
                await withCheckedContinuation { self.reply = $0 }
            }
        }
        for _ in 0..<1000 where reply == nil { await Task.yield() }
        precondition(reply != nil, "The bridge request must have started")
        return task
    }

    func respond(_ detail: String) {
        precondition(reply != nil)
        reply?.resume(returning: SourceHealthSnapshot(name: "ok", detail: detail))
        reply = nil
    }
}

@main struct VerifySourceListState {
    @MainActor static func main() async throws {
        let state = SourceListState()
        func source(_ id: String, enabled: Bool = true, url: String = "https://example.invalid") -> ConfigDocument {
            ConfigDocument(id: id, kind: "ADDON", label: id, displayName: id, baseUrl: url,
                           enabled: enabled, isComplete: true, needsServer: true, canServeLossless: true, labels: [])
        }
        func document(_ configs: [ConfigDocument]) throws -> String {
            struct Listing: Encodable { let sources: [ConfigDocument] }
            return String(decoding: try JSONEncoder().encode(Listing(sources: configs)), as: UTF8.self)
        }
        func load(_ configs: [ConfigDocument]) throws {
            let revision = state.beginLoad()
            let payload = try document(configs)
            precondition(state.finishLoad(payload, revision: revision))
        }
        let a = source("a"), b = source("b"), c = source("c")
        try load([a, b, c])
        for bad in [nil, "broken", "{}", try document([a, a])] {
            let revision = state.beginLoad()
            precondition(!state.finishLoad(bad, revision: revision))
            precondition(state.configs == [a,b,c] && state.loadError != nil && !state.loading)
        }
        let staleLoad = state.beginLoad(), currentLoad = state.beginLoad()
        let empty = try document([]), full = try document([a,b,c])
        precondition(!state.finishLoad(empty, revision: staleLoad) && state.loading)
        precondition(state.finishLoad(full, revision: currentLoad))
        let probe = state.beginProbe(a)!
        precondition(state.beginProbe(a) == nil)
        state.finishProbe(probe, result: SourceHealthSnapshot(name: "ok", detail: "Ready"))
        precondition(state.health["a"] != nil && state.probing.isEmpty)
        let staleProbe = state.beginProbe(a)!
        let edited = source("a", url: "https://changed.invalid")
        try load([edited,b,c])
        state.finishProbe(staleProbe, result: SourceHealthSnapshot(name: "ok", detail: "Old"))
        precondition(state.health["a"] == nil && !state.probing.contains("a"))
        let newProbe = state.beginProbe(edited)!
        state.finishProbe(staleProbe, result: nil)
        precondition(state.probing.contains("a"), "An obsolete request cannot clear a newer request")
        state.finishProbe(newProbe, result: nil)
        precondition(state.beginChange("b") && !state.beginChange("c"))
        precondition(state.configs[1].enabled, "Changes must wait for acknowledgement")
        state.acceptEnabled("b", false)
        state.finishChange()
        precondition(state.beginProbe(state.configs[1]) == nil)
        state.acceptOrder(["c", "a", "b"])
        precondition(state.configs.map(\.id) == ["c", "a", "b"])
        state.acceptOrder(["c", "a", "c", "b"])
        precondition(state.configs.map(\.id) == ["c", "a", "b"])
        let removedProbe = state.beginProbe(c)!
        state.acceptRemoved("c")
        state.finishProbe(removedProbe, result: SourceHealthSnapshot(name: "ok", detail: "Old"))
        precondition(state.health["c"] == nil && state.configs.map(\.id) == ["a", "b"])
        let cancel = state.beginLoad()
        state.cancelLoad(cancel)
        precondition(!state.loading)
        precondition(!state.finishLoad(full, revision: cancel))
        precondition(state.configs.map(\.id) == ["a", "b"])
        try load([])
        precondition(state.configs.isEmpty && state.hasLoaded && state.loadError == nil)
        print("PASS retained lists, stale loads/probes, edited/deleted source health, mutation acknowledgement, disabled probes, ordering and valid empty lists")

        try load([a])
        let inFlight = PendingHealth()
        let previousScreen = await inFlight.start(state, a)
        previousScreen.cancel()
        try load([a])
        // The response runs on this actor once the new screen awaits the request.
        let response = Task { @MainActor in inFlight.respond("Shared") }
        await state.checkHealth(a) { preconditionFailure("Reentry must reuse the active request") }
        await response.value
        await previousScreen.value
        precondition(state.health["a"]?.detail == "Shared" && state.probing.isEmpty)

        let cancelled = PendingHealth()
        let abandoned = await cancelled.start(state, a)
        abandoned.cancel()
        cancelled.respond("Cancelled")
        await abandoned.value
        precondition(state.health["a"]?.detail == "Shared" && state.probing.isEmpty)

        let original = PendingHealth()
        let oldAddress = await original.start(state, a)
        try load([edited])
        original.respond("Old address")
        await oldAddress.value
        precondition(state.health["a"] == nil && state.probing.isEmpty)

        let module = ConfigDocument(id: "module", kind: "CUSTOM_MODULE", label: "module", displayName: "module",
                                    baseUrl: "https://example.invalid/index", enabled: true, isComplete: true,
                                    needsServer: true, canServeLossless: true, labels: [], moduleOrigin: "https://example.invalid")
        try load([module])
        let oldAccess = PendingHealth()
        let revoked = await oldAccess.start(state, module)
        state.acceptEnabled(module.id, false)
        await state.checkHealth(module) { preconditionFailure("Revoked access must not start another request") }
        state.acceptEnabled(module.id, true)
        let newAccess = PendingHealth()
        let approved = await newAccess.start(state, module)
        oldAccess.respond("Revoked")
        await revoked.value
        precondition(state.health[module.id] == nil && state.probing.contains(module.id))
        newAccess.respond("Approved")
        await approved.value
        precondition(state.health[module.id]?.detail == "Approved" && state.probing.isEmpty)
        print("PASS shared health on reentry, cancelled checks, edited addresses and revoked/reapproved module access")
    }
}
