import Foundation

enum PlaybackSourceReadMode: Equatable {
    case normal, preparationRetry, playbackRetry, recovery

    var allowsDownload: Bool { self != .playbackRetry }
    var allowsCache: Bool { self == .normal || self == .preparationRetry }
    var allowsGrowing: Bool { self == .normal }
    var refreshesSource: Bool { self != .normal }
}

struct PlaybackFailureHistory {
    enum Reason: Sendable { case preparation, playback }

    private struct Failure {
        let reason: Reason
        var skipUntil: Date
    }
    private var failures: [String: Failure] = [:]

    mutating func record(_ id: String, inQueue ids: Set<String>, skipUntil deadline: Date? = nil,
                         reason: Reason = .playback) {
        failures = failures.filter { ids.contains($0.key) }
        let previous = failures[id]
        // A failed prefetch cannot make a source that already failed usable.
        let effectiveReason = previous?.reason == .playback ? .playback : reason
        failures[id] = Failure(reason: effectiveReason, skipUntil: deadline ?? previous?.skipUntil ?? .distantPast)
    }

    func needsRetry(_ id: String) -> Bool { failures[id] != nil }

    func sourceReadMode(_ id: String, isLocal: Bool, connected: Bool, recovering: Bool) -> PlaybackSourceReadMode {
        if !isLocal, connected, failures[id]?.reason == .playback { return .playbackRetry }
        if recovering { return .recovery }
        if !isLocal, failures[id]?.reason == .preparation { return .preparationRetry }
        return .normal
    }

    func allowsAutomaticPlay(_ id: String, now: Date) -> Bool {
        (failures[id]?.skipUntil ?? .distantPast) <= now
    }

    mutating func retryOnAdvance(_ id: String) { failures[id]?.skipUntil = .distantPast }

    /// Release skip cooldowns for the portion of the queue the listener is replaying.
    /// Keep the source failure so an automatic advance still asks for fresh audio.
    mutating func retryAfterRewind(to target: Int, from current: Int, count: Int,
                                   wrapping: Bool, idAt: (Int) -> String) {
        guard (0..<count).contains(target), (0..<count).contains(current), target != current else { return }
        if target < current {
            for index in (target + 1)...current { retryOnAdvance(idAt(index)) }
        } else if wrapping {
            for index in (target + 1)..<count { retryOnAdvance(idAt(index)) }
            for index in 0...current { retryOnAdvance(idAt(index)) }
        }
    }

    func nextPlayableIndex(after index: Int, count: Int, wrapping: Bool, now: Date = Date(), idAt: (Int) -> String) -> Int? {
        guard (0..<count).contains(index) else { return nil }
        func playable(_ i: Int) -> Bool { allowsAutomaticPlay(idAt(i), now: now) }
        if let next = ((index + 1)..<count).first(where: playable) { return next }
        return wrapping ? (0...index).first(where: playable) : nil
    }

    mutating func didPlay(_ id: String) { failures.removeValue(forKey: id) }
}

/// A stopped hardware callback can leave playable frames in the output ring.
/// Count consumed PCM frames so quiet passages count as progress and callbacks
/// that only emit padding cannot conceal a stopped output.
struct PlaybackOutputWatchdog {
    private var lastConsumedFrames: UInt64?
    private var since: TimeInterval?
    private enum Recovery { case idle, requested, submitted }
    private var recovery = Recovery.idle

    mutating func needsRebuild(consumedFrames: UInt64, bufferedFrames: UInt64, now: TimeInterval) -> Bool {
        if consumedFrames != lastConsumedFrames {
            lastConsumedFrames = consumedFrames
            since = nil
            recovery = .idle
        }
        guard bufferedFrames > 0 else {
            // Rebuilding can empty the ring before the new route starts consuming.
            if recovery == .idle { since = nil }
            return false
        }
        guard let since else { self.since = now; return false }
        guard recovery == .idle, now - since >= 8 else { return false }
        recovery = .requested
        return true
    }

    // A newer route notification can take ownership while activation awaits.
    // That task must still rebuild a unit whose format matches but is silent.
    func hasPendingRequest(consumedFrames: UInt64) -> Bool {
        recovery == .requested && consumedFrames == lastConsumedFrames
    }

    mutating func didSubmitRebuild() { recovery = .submitted }

    func recoveryTimedOut(now: TimeInterval) -> Bool {
        guard recovery != .idle, let since else { return false }
        return now - since >= 24
    }
}

/// One bounded retry budget per selected track; pauses and seeks reset observation.
struct PlaybackRecoveryPolicy {
    private var trackID: String?
    private var attempts = 0
    private var lastPosition: Double?
    private var lastProgressAt: TimeInterval?

    static func canRecover(entrySource: String, loadedSource: String, origin: String?) -> Bool {
        if loadedSource.hasPrefix("https://") || loadedSource.hasPrefix("http://") { return true }
        guard origin != "local" else { return false }
        return entrySource.hasPrefix("yt:") || entrySource.hasPrefix("src:") || entrySource.hasPrefix("saavn:")
    }

    mutating func select(_ id: String, resetAttempts: Bool) {
        if trackID != id || resetAttempts { attempts = 0 }
        trackID = id
        lastPosition = nil
        lastProgressAt = nil
    }

    mutating func observe(position: Double, now: TimeInterval, playing: Bool, bufferedFrames: UInt64) -> Bool {
        guard playing else { lastPosition = nil; lastProgressAt = nil; return false }
        if lastPosition == nil || abs(position - (lastPosition ?? position)) > 0.02 {
            lastPosition = position
            lastProgressAt = now
            return false
        }
        // A full output ring points at the output route rather than an empty stream.
        return bufferedFrames == 0 && now - (lastProgressAt ?? now) >= 12
    }

    mutating func claimRetry(position: Double, duration: Double, confirmedFailure: Bool = false) -> Bool {
        guard attempts < 2, confirmedFailure || duration <= 0 || position < duration - 3 else { return false }
        attempts += 1
        lastPosition = nil
        lastProgressAt = nil
        return true
    }
}
