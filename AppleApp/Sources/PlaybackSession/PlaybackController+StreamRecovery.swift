import Foundation
import BitChordShared

extension PlaybackController {
    var hasDeferredNetworkRecovery: Bool {
        guard let pending = deferredNetworkRecovery else { return false }
        return pending.generation == playGeneration && pending.entryID == current?.id
    }

    func pollStreamRecovery() {
        if let pending = deferredNetworkRecovery {
            if hasDeferredNetworkRecovery {
                guard state == .buffering, NetworkQuality.shared.connected else { return }
                streamRecovery.select(pending.entryID, resetAttempts: false)
                guard streamRecovery.claimRetry(position: pending.position, duration: duration, confirmedFailure: true) else {
                    deferredNetworkRecovery = nil
                    if let source = loadedSourcePath {
                        stopAfterFailedRecovery(source: source, confirmedStreamFailure: true, at: pending.position)
                    }
                    return
                }
                recoveringEntryID = pending.entryID
                loadCurrent(playingIndex, startAt: pending.position, refreshAutoplay: false, freshResolution: true)
                return
            }
            deferredNetworkRecovery = nil
        }
        // The range downloader waits for connectivity at its current offset.
        // An outage must not consume the two source-recovery attempts.
        if streamRecoveryPathChanges != NetworkQuality.shared.pathChanges {
            streamRecoveryPathChanges = NetworkQuality.shared.pathChanges
            if let entry = current { streamRecovery.select(entry.id, resetAttempts: false) }
        }
        if state == .paused {
            _ = streamRecovery.observe(position: playbackPosition, now: ProcessInfo.processInfo.systemUptime, playing: false, bufferedFrames: 0)
            return // Keep source failures queued until the listener resumes.
        }
        // The mixer may already have a successor armed when a progressive
        // download fails. Recover the current voice before that handoff can
        // turn the truncated prefix into an apparently successful track end.
        if state == .playing, let source = loadedSourcePath,
           engineLoadedId == current?.id, source.hasPrefix("/"),
           FileManager.default.fileExists(atPath: source + ".failed") {
            if recoverInterruptedStream(source: source, explanation: "Audio download ended early; fetching the track again at the current position.")
                || stopAfterFailedRecovery(source: source, confirmedStreamFailure: true) { return }
        }
        for failure in engine.drainSourceErrors() {
            if recoverInterruptedStream(source: failure.source, explanation: "The audio stream failed; requesting a fresh stream.") { return }
            if failure.source == loadedSourcePath { stopAfterFailedRecovery(source: failure.source, confirmedStreamFailure: true) }
        }
        guard NetworkQuality.shared.connected else { return }
        let stalled = streamRecovery.observe(
            position: playbackPosition, now: ProcessInfo.processInfo.systemUptime,
            playing: state == .playing && dolbyRenderer == nil,
            bufferedFrames: engine.outputHealth().bufferedFrames
        )
        if stalled, let source = loadedSourcePath {
            if !recoverInterruptedStream(source: source, explanation: "The stream stopped delivering audio; requesting a fresh stream.", confirmedFailure: false) {
                stopAfterFailedRecovery(source: source)
            }
        }
    }

    @discardableResult
    func stopAfterFailedRecovery(source: String, confirmedStreamFailure: Bool = false, at savedPosition: Double? = nil) -> Bool {
        guard let entry = current, source == loadedSourcePath,
              PlaybackRecoveryPolicy.canRecover(entrySource: entry.source, loadedSource: source, origin: resolvedOrigin[entry.id]?.rawValue),
              confirmedStreamFailure || duration <= 0 || playbackPosition < duration - 3 else { return false }
        recordSourceFailure(entry.id)
        wakeGrowingReader(source)
        let at = savedPosition ?? playbackPosition
        pausePlayback(at: at)
        engineLoadedId = nil
        restoredStart = (entry.id, at)
        recoveryNeedsFreshResolution = true
        lastError = "Playback could not be restored automatically. Press Play to retry."
        sourceDecisionNotes[entry.id] = lastError
        return true
    }

    private func wakeGrowingReader(_ source: String) {
        if source.hasPrefix("/"), FileManager.default.fileExists(atPath: source + ".grow") {
            try? Data().write(to: URL(fileURLWithPath: source + ".playback-cancelled"), options: .atomic)
        }
    }

    @discardableResult
    func recoverInterruptedStream(source: String, explanation: String, handoffPosition: Double? = nil, confirmedFailure: Bool = true) -> Bool {
        guard source == loadedSourcePath, let entry = current,
              PlaybackRecoveryPolicy.canRecover(entrySource: entry.source, loadedSource: source, origin: resolvedOrigin[entry.id]?.rawValue),
              engineLoadedId == entry.id,
              state == .playing || state == .stopped,
              queue.indices.contains(playingIndex), queue[playingIndex].id == entry.id,
              dolbyRenderer == nil else { return false }
        let at = handoffPosition ?? playbackPosition
        if !NetworkQuality.shared.connected {
            // Stop and a later reload share the mixer thread with the failed reader.
            wakeGrowingReader(source)
            try? engine.pause()
            deferredNetworkRecovery = (entry.id, at, playGeneration)
            engineLoadedId = nil
            position = at
            state = .buffering
            lastError = "Waiting for the network to return."
            return true
        }
        guard streamRecovery.claimRetry(position: at, duration: duration, confirmedFailure: confirmedFailure) else { return false }
        wakeGrowingReader(source)
        recoveringEntryID = entry.id
        sourceDecisionNotes[entry.id] = explanation
        debugLog.record(explanation, about: entry.id)
        QualityUpgrade.forget(entry.id)
        // A fresh resolution bypasses growing/completed playback caches and clears
        // only issued URLs, preserving local downloads and the user's source order.
        engineLoadedId = nil
        loadCurrent(playingIndex, startAt: max(0, at - 0.25), refreshAutoplay: false, freshResolution: true)
        return true
    }
}
