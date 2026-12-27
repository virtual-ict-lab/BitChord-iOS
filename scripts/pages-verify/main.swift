import Foundation
final class Generation: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Int64 = 1
    func get() -> Int64 { lock.withLock { value } }
    func advance() { lock.withLock { value += 1 } }
}
actor Counter {
    private(set) var value = 0
    func increment() { value += 1 }
}
// The bridge can be non-cooperative: cancellation must not depend on its callback.
actor DelayedPage {
    private var response: CheckedContinuation<String, Never>?
    var waiting: Bool { response != nil }
    func load() async -> String {
        await withCheckedContinuation { response = $0 }
    }
    func finish() {
        response?.resume(returning: "shared")
        response = nil
    }
}
@main struct Verify {
    static func main() async throws {
        let repository = PageRequestCoordinator()
        let gen = Generation()
        let context = PageContext(identity: "account:channel", generation: 1, locale: "en", region: "US")
        let requests = Counter()
        for _ in 0..<2 {
            let value: String = try await repository.fetch("home", context: context, currentGeneration: { gen.get() }) {
                await requests.increment(); return "fresh"
            }
            precondition(value == "fresh")
        }
        let count = await requests.value
        precondition(count == 2, "Completed pages must never be cached")
        let concurrent = Counter()
        try await withThrowingTaskGroup(of: String.self) { group in
            for _ in 0..<8 {
                group.addTask {
                    try await repository.fetch("explore", context: context, currentGeneration: { gen.get() }) {
                        await concurrent.increment(); try await Task.sleep(for: .milliseconds(100)); return "feed"
                    }
                }
            }
            for try await result in group { precondition(result == "feed") }
        }
        let coalesced = await concurrent.value
        precondition(coalesced == 1, "Concurrent identical reads must coalesce")
        for share in [false, true] {
            let delayed = DelayedPage()
            let cancelled = Counter()
            let first = Task {
                do {
                    _ = try await repository.fetch("pending", context: context, currentGeneration: { gen.get() }) {
                        await delayed.load()
                    }
                    fatalError("Cancelled reader received a result")
                } catch is CancellationError { await cancelled.increment() }
            }
            while !(await delayed.waiting) { await Task.yield() }
            var second: Task<String, Error>?
            if share {
                let joined = Generation()
                second = Task {
                    try await repository.fetch("pending", context: context, currentGeneration: {
                        joined.advance()
                        return gen.get()
                    }) { "unexpected second request" }
                }
                while joined.get() == 1 { await Task.yield() }
            }
            first.cancel()
            for _ in 0..<10_000 {
                if await cancelled.value == 1 { break }
                await Task.yield()
            }
            let count = await cancelled.value
            precondition(count == 1, "A cancelled reader was blocked on the bridge")
            try await first.value
            if let second {
                await delayed.finish()
                let value = try await second.value
                precondition(value == "shared", "Cancelling one reader interrupted another")
            } else {
                let value = try await repository.fetch("pending", context: context, currentGeneration: { gen.get() }) {
                    "new"
                }
                precondition(value == "new", "A new reader joined an abandoned request")
                await delayed.finish()
            }
        }
        do {
            let _: String = try await repository.fetch("home", context: context, currentGeneration: { gen.get() }) {
                throw URLError(.notConnectedToInternet)
            }
            fatalError("Offline read returned retained data")
        } catch let error as URLError { precondition(error.code == .notConnectedToInternet) }
        // An update to a different account must not disrupt this page.
        let other = PageContext(identity: "other", generation: 1, locale: "en", region: "US")
        let kept: String = try await repository.fetch("kept", context: context, currentGeneration: { gen.get() }) {
            await repository.invalidate(partition: other.partition)
            return "current"
        }
        precondition(kept == "current")
        do {
            let _: String = try await repository.fetch("removed", context: context, currentGeneration: { gen.get() }) {
                await repository.invalidate(partition: context.partition)
                return "old"
            }
            fatalError("Invalidated response escaped")
        } catch is CancellationError {}

        let started = Counter()
        let stale = Task {
            try await repository.fetch("refresh", context: context, currentGeneration: { gen.get() }) {
                await started.increment()
                try? await Task.sleep(for: .milliseconds(500))
                return "stale"
            }
        }
        while await started.value == 0 { await Task.yield() }
        let fresh = try await repository.fetch("refresh", context: context, force: true,
                                                currentGeneration: { gen.get() }) { "fresh" }
        precondition(fresh == "fresh", "Forced refresh reused the old request")
        do {
            _ = try await stale.value
            fatalError("Old response overwrote a forced refresh")
        } catch is CancellationError {}

        do {
            let _: String = try await repository.fetch("obsolete", context: context, currentGeneration: { gen.get() }) {
                gen.advance(); return "obsolete"
            }
            fatalError("Old account response escaped")
        } catch is CancellationError {}
        let current = PageContext(identity: "new account", generation: gen.get(), locale: "en", region: "US")
        do {
            let _: String = try await repository.fetch("failure", context: current, currentGeneration: { gen.get() }) {
                gen.advance()
                throw URLError(.userAuthenticationRequired)
            }
            fatalError("Unexpected success")
        } catch is CancellationError {}
        print("PASS fresh visits, deduplication, reader cancellation, errors, partition invalidation, forced refresh and account switches")
    }
}
