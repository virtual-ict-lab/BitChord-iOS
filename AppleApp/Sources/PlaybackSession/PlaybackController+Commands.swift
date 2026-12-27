import Foundation
import BitChordShared
import os
#if os(iOS)
import UIKit
#if DEBUG
import AVFoundation
#endif
#else
import AppKit
#endif

// Sleep timer, downloads, AutoMix and Autoplay toggles, and Last.fm.
extension PlaybackController {
    func sleepRemaining(_ deadline: ContinuousClock.Instant) -> Double {
        let parts = ContinuousClock.now.duration(to: deadline).components
        return Double(parts.seconds) + Double(parts.attoseconds) / 1e18
    }

    func startSleep(minutes: Int) { armSleep(seconds: Double(max(0, minutes)) * 60) }

    func armSleep(seconds: Double) {
        guard seconds.isFinite, seconds >= 0, seconds <= Double(Int32.max) else { return }
        cancelSleep()
        let deadline = ContinuousClock.now.advanced(by: .seconds(max(0, seconds)))
        sleepDeadline = deadline; sleepSecondsRemaining = Int(seconds.rounded(.up))
        let engine = self.engine
        sleepTask = Task.detached(priority: .userInitiated) { [weak self, engine] in
            var displayedSeconds = -1
            while !Task.isCancelled {
                let parts = ContinuousClock.now.duration(to: deadline).components
                let remaining = Double(parts.seconds) + Double(parts.attoseconds) / 1e18
                guard !Task.isCancelled else { return }
                if remaining <= 0 {
                    // Output muting does not wait behind a busy UI actor.
                    try? engine.pause()
                    try? engine.setSleepGain(gain: 1)
                    await MainActor.run { [weak self] in
                        guard let self, self.sleepDeadline == deadline else { return }
                        self.sleepDeadline = nil; self.sleepSecondsRemaining = nil; self.sleepTask = nil
                        self.pausePlayback(releaseAudioSession: true)
                        self.dolbyRenderer?.volume = self.targetOutputGain
                        self.debugLog.record("sleep deadline expired; output paused and gain restored")
                    }
                    return
                }
                try? engine.setSleepGain(gain: Float(min(1, remaining / 6)))
                await MainActor.run { [weak self] in
                    guard let self, self.sleepDeadline == deadline else { return }
                    self.dolbyRenderer?.volume = self.targetOutputGain * Float(min(1, remaining / 6))
                }
                let whole = Int(remaining.rounded(.up))
                if whole != displayedSeconds {
                    displayedSeconds = whole
                    Task { @MainActor [weak self] in
                        guard let self, self.sleepDeadline == deadline else { return }
                        self.sleepSecondsRemaining = whole
                    }
                }
                try? await Task.sleep(for: .milliseconds(100), clock: .continuous)
            }
        }
    }

    func startSleepAfterTrack() {
        cancelSleep()
        sleepAfterTrack = true
        nextPreparationTask?.cancel()
        nextPreparationTask = nil
        queueNextRevision &+= 1
        loadSubmissionGate.setQueueRevision(queueNextRevision)
        try? engine.holdTrackEnd(hold: true)
        debugLog.record("sleep armed after effective track end")
    }

    func cancelSleep() {
        sleepTask?.cancel(); sleepTask = nil
        sleepDeadline = nil; sleepSecondsRemaining = nil
        sleepAfterTrack = false
        try? engine.setSleepGain(gain: 1)
        dolbyRenderer?.volume = targetOutputGain
        try? engine.holdTrackEnd(hold: false)
        syncEngineQueueNext()
    }

    func downloadCurrent() -> DownloadStore.RequestResult? {
        guard let current else { return nil }
        return DownloadStore.shared.download(current)
    }

    func playQueueItem(at index: Int) {
        if routePartyCommand(.select(queue, index: index)) { return }
        if index < playingIndex {
            replayQueueHistory(at: index)
        } else {
            loadCurrent(index)
        }
    }

    func clearUpcoming() {
        discardLiveSearch()
        // Cancel every producer of the old tail, including a pending first
        // page and radio rows temporarily hidden by Repeat All.
        autoplayRefresh.invalidate()
        repeatAllStash = []
        repeatAllStashSeed = nil
        if !playbackContextEntries.isEmpty || playbackContextContinuation != nil {
            contextContinuationTask?.cancel()
            contextContinuationTask = nil
            contextWindowGeneration &+= 1
            playbackContextContinuation = nil
            playbackContextEntries = []
            // Previous may still need rows before the rolling window. The
            // detail page now owns pagination again.
            contextWindowEntries = Array(contextWindowEntries.prefix(contextWindowBaseIndex))
            contextWindowCursor = contextWindowEntries.count
            playbackContextRevision &+= 1
        }
        guard playingIndex + 1 < queue.count else {
            persistSession()
            return
        }
        let removed = queue[(playingIndex + 1)...]
        removed.forEach { QualityUpgrade.forget($0.id) }
        queue.removeSubrange((playingIndex + 1)...)
        queueEditRevision &+= 1
        persistSession()
        syncEngineQueueNext()
    }

    func toggleAutoplay() {
        autoplayEnabled.toggle()
        AppSettings.shared.setAutoplay(value: autoplayEnabled)
        if !autoplayEnabled {
            autoplayRefresh.invalidate()
            // Upstream clears the stash when AutoPlay is switched off mid-loop
            // so ending ALL later does not resurrect dropped suggestions.
            repeatAllStash = []
            repeatAllStashSeed = nil
        } else if repeatMode != .all {
            maybeAutoplay(force: true)
        }
    }

    func toggleAutomix() {
        setAutomixEnabled(!automixEnabled)
    }

    func setAutomixEnabled(_ enabled: Bool) {
        guard automixEnabled != enabled else { return }
        automixEnabled = enabled
        AppSettings.shared.setSmartFadeEnabled(value: enabled)
        Task { [weak self] in
            guard let self else { return }
            await reloadAutomixModels(playbackStarted: self.started)
            if self.automixEnabled { self.syncEngineQueueNext() }
        }
        if !enabled {
            try? engine.cancelAutomixProcessing()
        }
        syncSkipMixEnabled()
        refreshPlaybackRegions()
        syncEngineQueueNext()
        applyListOrder()
    }

    /// Updated by Settings' "Mix on Skip" control.
    func setAutomixOnSkipEnabled(_ enabled: Bool) {
        guard automixOnSkipEnabled != enabled else { return }
        automixOnSkipEnabled = enabled
        PlatformSettings.shared.putBoolean(key: "automix_on_skip", value: enabled)
        syncSkipMixEnabled()
    }

    func syncSkipMixEnabled() {
        let enabled = automixEnabled
            && automixOnSkipEnabled
            && !PartyStore.shared.inParty
            && repeatMode != .one
        engine.setSkipMixEnabled(enabled: enabled)
    }

    func authoriseLastFm(completion: @escaping @MainActor (String?) -> Void) {
        ScrobbleBridge.shared.lastFmAuthUrl(callback: AuthAdapter { ok, message in
            // Kotlin callbacks arrive on a worker. Opening a browser and
            // updating the settings screen both belong to the main actor.
            Task { @MainActor in
                let bridge = ScrobbleBridge.shared
                let failed = "Could not authorise Last.fm. Please try again."
                guard ok, let message else { completion(message ?? failed); return }
                let parts = message.split(separator: "\n", maxSplits: 1).map(String.init)
                guard parts.count == 2, let url = URL(string: parts[0]),
                      bridge.lastFmAuthorizationPending(requestId: parts[1]) else {
                    completion(failed)
                    return
                }
                let requestID = parts[1]
                #if os(macOS)
                let opened = NSWorkspace.shared.open(url)
                #else
                let opened = await UIApplication.shared.open(url)
                #endif
                guard opened else {
                    bridge.cancelLastFmAuthorization(requestId: requestID)
                    completion(failed)
                    return
                }
                try? await Task.sleep(for: .seconds(8))
                // The browser may still be asking for approval. Do not spend
                // the session request until the listener returns to the app.
                #if os(macOS)
                if !NSApplication.shared.isActive {
                    for await _ in NotificationCenter.default.notifications(named: NSApplication.didBecomeActiveNotification) { break }
                }
                #else
                if UIApplication.shared.applicationState != .active {
                    for await _ in NotificationCenter.default.notifications(named: UIApplication.didBecomeActiveNotification) { break }
                }
                #endif
                guard bridge.lastFmAuthorizationPending(requestId: requestID) else { completion(failed); return }
                bridge.lastFmComplete(requestId: requestID, callback: AuthAdapter { ok, result in
                    Task { @MainActor in completion(ok ? nil : result ?? failed) }
                })
            }
        })
    }

    // ---- Engine bridge ------------------------------------------------------
}
