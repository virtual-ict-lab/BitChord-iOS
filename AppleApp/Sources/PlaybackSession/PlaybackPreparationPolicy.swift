import Foundation

/// Route notifications can repeat, and the output can be absent between two
/// devices. Only a real return from Bluetooth should restart a provider lookup.
struct PlaybackQualityRoute {
    private var wasBluetooth = false

    mutating func observe(kind: String, carriesLossless: Bool) -> Bool {
        guard !kind.isEmpty else { return false }
        let bluetooth = kind.lowercased().contains("bluetooth")
        defer { wasBluetooth = bluetooth }
        return wasBluetooth && !bluetooth && carriesLossless
    }
}

enum PlaybackPreparationPolicy {
    /// Fetch the selected source while the device opens. Even a cache hit
    /// must wait for a working output before the engine can load the track.
    static func prepareForLoad<Source: Sendable>(
        engineStartup: Task<Void, Error>?, resolve: @Sendable () async throws -> Source
    ) async throws -> Source {
        async let source = resolve()
        try await engineStartup?.value
        return try await source
    }

    static var hasAnalysisHeadroom: Bool {
        #if os(iOS)
        let process = ProcessInfo.processInfo
        return process.thermalState == .nominal && !process.isLowPowerModeEnabled
        #else
        return true
        #endif
    }

    /// Leave time to arm the transition even when quality lookups are still running.
    static func lookupBudget(remainingSeconds: TimeInterval, transitionSeconds: TimeInterval) -> TimeInterval {
        min(12.5, max(0.8, remainingSeconds - max(0, transitionSeconds) - 2))
    }
}

/// A newly completed track is worth analyzing again. Individual network
/// chunks do not justify decoding the same pair of recordings repeatedly.
enum AutomixPlanningInput: Equatable {
    case settled
    case growing

    init?(source: String) {
        let files = FileManager.default
        guard source.hasPrefix("/") else { self = .settled; return }
        guard !files.fileExists(atPath: source + ".failed"),
              !files.fileExists(atPath: source + ".playback-cancelled") else { return nil }
        if files.fileExists(atPath: source + ".grow"), !files.fileExists(atPath: source + ".complete") {
            self = .growing
        } else {
            self = .settled
        }
    }
}

struct AutomixReplanningBudget {
    private var lastCompletedCount = -1
    private var attempts = 0

    mutating func nextAttempt(outgoing: AutomixPlanningInput, incoming: AutomixPlanningInput) -> Int? {
        let completed = (outgoing == .settled ? 1 : 0) + (incoming == .settled ? 1 : 0)
        guard completed > lastCompletedCount else { return nil }
        lastCompletedCount = completed
        defer { attempts += 1 }
        return attempts
    }
}
