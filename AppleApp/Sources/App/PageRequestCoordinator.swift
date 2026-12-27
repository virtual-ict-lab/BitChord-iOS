import Foundation
import CryptoKit

/// Request identity contains no credentials.
struct PageContext: Sendable, Equatable {
    let identity: String
    let generation: Int64
    let locale: String
    let region: String

    let partition: String

    init(identity: String, generation: Int64, locale: String, region: String) {
        self.identity = identity
        self.generation = generation
        self.locale = locale
        self.region = region
        partition = PageRequestCoordinator.digest([identity, locale, region].joined(separator: "\u{0}"))
    }
}

/// Shares only requests currently running. Completed page data is never retained.
actor PageRequestCoordinator {
    static let shared = PageRequestCoordinator()
    // A cancelled view can stop waiting even if a bridge ignores cancellation.
    // The shared request remains useful while at least one other view needs it.
    private final class Flight {
        let partition: String
        let forced: Bool
        let task: Task<any Sendable, Error>
        var readers: [UUID: CheckedContinuation<Result<any Sendable, Error>, Never>] = [:]

        init(partition: String, forced: Bool, task: Task<any Sendable, Error>) {
            self.partition = partition
            self.forced = forced
            self.task = task
        }

        func resolve(_ result: Result<any Sendable, Error>) {
            for reader in readers.values { reader.resume(returning: result) }
            readers.removeAll()
        }

        func invalidate() {
            task.cancel()
            resolve(.failure(CancellationError()))
        }
    }
    private var flights: [String: Flight] = [:]
    nonisolated static func digest(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }
    func fetch<T: Sendable>(_ name: String, context: PageContext, force: Bool = false,
               currentGeneration: @escaping @Sendable () -> Int64,
               network: @escaping @Sendable () async throws -> T) async throws -> T {
        let key = context.partition + ":\(context.generation):" + name + ":" + String(reflecting: T.self)
        let reader = UUID()
        let result: Result<any Sendable, Error> = await withTaskCancellationHandler {
            await withCheckedContinuation { pending in
                // Register before yielding actor isolation, including for a bridge
                // that completes immediately or is already being invalidated.
                guard !Task.isCancelled, currentGeneration() == context.generation else {
                    pending.resume(returning: .failure(CancellationError()))
                    return
                }
                if let existing = flights[key], !force || existing.forced {
                    existing.readers[reader] = pending
                    return
                }
                flights[key]?.invalidate()
                let flight = Flight(partition: context.partition, forced: force, task: Task {
                    try Task.checkCancellation()
                    guard currentGeneration() == context.generation else { throw CancellationError() }
                    return try await network()
                })
                flight.readers[reader] = pending
                flights[key] = flight
                Task {
                    let result = await flight.task.result
                    guard flights[key] === flight else { return }
                    flights.removeValue(forKey: key)
                    flight.resolve(result)
                }
            }
        } onCancel: {
            Task { await self.cancelReader(reader, key: key) }
        }
        // Validate the account before propagating failures as well as successes.
        // An expired-session response from a previous account must be discarded.
        try Task.checkCancellation()
        guard currentGeneration() == context.generation else { throw CancellationError() }
        let data = try result.get()
        guard let value = data as? T else { throw URLError(.cannotDecodeContentData) }
        return value
    }
    private func cancelReader(_ reader: UUID, key: String) {
        guard let flight = flights[key], let pending = flight.readers.removeValue(forKey: reader) else { return }
        if flight.readers.isEmpty {
            flights.removeValue(forKey: key)
            flight.invalidate()
        }
        pending.resume(returning: .failure(CancellationError()))
    }
    func invalidate(partition: String? = nil) {
        for (key, flight) in flights where partition == nil || flight.partition == partition {
            flight.invalidate()
            flights.removeValue(forKey: key)
        }
    }
    /// One-time removal of the retired page cache, outside the main actor.
    func removeLegacyCache() {
        let folder = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("BitChord/pages-v1", isDirectory: true)
        try? FileManager.default.removeItem(at: folder)
    }
}
