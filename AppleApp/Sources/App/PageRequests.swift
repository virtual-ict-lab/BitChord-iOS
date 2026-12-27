import Foundation

/// Always fetch fresh data; only simultaneous identical requests are shared.
@MainActor
enum PageRequests {
    static func load<T: Sendable>(
        _ name: String, force: Bool = false,
        network: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        let context = PageSession.capture()
        let value: T
        do {
            value = try await PageRequestCoordinator.shared.fetch(name, context: context, force: force,
                currentGeneration: { PageSession.generation() }, network: network)
        } catch {
            guard PageSession.generation() == context.generation, !Task.isCancelled else { throw CancellationError() }
            throw error
        }
        guard PageSession.generation() == context.generation, !Task.isCancelled else { throw CancellationError() }
        Task { await LaunchReadiness.shared.contentAppeared() }
        return value
    }
}
