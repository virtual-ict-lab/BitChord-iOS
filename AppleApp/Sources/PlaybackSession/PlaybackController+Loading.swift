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

// Loading a queue entry into the engine, including Dolby Atmos.
extension PlaybackController {
    func loadCurrent(_ index: Int, startAt: Double? = nil, refreshAutoplay: Bool = true, freshResolution: Bool = false, reuseCurrentSource: Bool = false, automatic: Bool = false) {
        guard queue.indices.contains(index) else { return }
        leaveLiveSearchEndWaitForLoad()
        startEngineIfNeeded()
        let startAt = startAt.map(QueueEntry.playbackSeconds)
        let engineStartupTask = self.engineStartupTask
        let entry = queue[index]
        let failedOutgoing = rememberFailedOutgoingSource()
        let retryCurrentSource = current?.id == entry.id && (recoveryNeedsFreshResolution || hasDeferredNetworkRecovery)
        let recoveringCurrent = freshResolution || retryCurrentSource
        deferredNetworkRecovery = nil
        let sourceMode = failedSources.sourceReadMode(entry.id, isLocal: entry.isLocal,
                                                      connected: NetworkQuality.shared.connected, recovering: recoveringCurrent)
        let repeatedSource = reuseCurrentSource && (sourceMode.allowsGrowing || sourceMode == .recovery) && current?.id == entry.id ? repeatableCurrentSource() : nil
        if matchesCurrentOccurrence(entry, order: entry.contextOrder), playingIndex == index {
            if failedOutgoing == nil, engineLoadedId == entry.id, state == .buffering || state == .playing { return }
            // Another tap while this replacement is resolving should share it.
            if state == .buffering, loadingGeneration == playGeneration, startAt == nil, !recoveringCurrent { return }
        }
        restoredStart = nil
        let retryPosition = recoveringCurrent ? startAt : nil
        // The next track may need a new URL and decoder after the old output
        // stops. While locked, iOS can suspend us in this otherwise silent gap.
        loadBackgroundTime.begin()
        let latencyStartedAt = ProcessInfo.processInfo.systemUptime
        pendingPlaybackLatency = PlaybackLatencySample(
            entryID: entry.id, startedAt: latencyStartedAt, initialPosition: startAt ?? 0
        )
        PlaybackLatencySignposts.record("tap", elapsed: 0)
        let latencyRecorder: PlaybackLatencyRecorder = { [weak self] resolvedAt, cacheState, client in
            await MainActor.run { [weak self] in
                guard let self, var sample = self.pendingPlaybackLatency,
                      sample.entryID == entry.id, sample.startedAt == latencyStartedAt else { return }
                sample.resolvedAt = resolvedAt
                sample.cacheState = cacheState
                sample.client = client
                self.pendingPlaybackLatency = sample
                PlaybackLatencySignposts.record(
                    "resolved", elapsed: resolvedAt - sample.startedAt
                )
            }
        }
        durationRepairTask?.cancel()
        if !automatic { automaticSkips = 0 }
        if sourceMode == .playbackRetry {
            QualityUpgrade.forget(entry.id)
            debugLog.record("retrying previously failed playback with a fresh source", about: entry.id)
        }
        recoveryNeedsFreshResolution = false
        if !freshResolution { recoveringEntryID = nil }
        streamRecovery.select(entry.id, resetAttempts: !freshResolution)
        nextPreparationTask?.cancel()
        nextPreparationTask = nil
        let wasAudible = pendingFirstListenGeneration != playGeneration
            && (state == .playing || (state == .paused && engineLoadedId != nil))
        playGeneration += 1
        let generation = playGeneration
        wasInterrupted = false
        partyLoadMembership = PartyCoordinator.shared.membership
        ProgressivePlaybackCancellation.cancelSuperseded(
            source: loadedSourcePath, currentID: current?.id, selectedID: entry.id
        )
        Self.releaseObsoleteStreams(keeping: [entry.id])
        resumeGeneration &+= 1
        // A manual selection stops the outgoing voice at once: the listener
        // asked for a different song, not a few more seconds of this one.
        // (Automatic advances never come through here — they ride the
        // engine's armed blend via handoff.) The replacement then loads on
        // the expedited path below: resolve, probe and open, but no Automix
        // analysis — planning a DJ blend for a tap would hold the cut for
        // seconds, and a tap means now.
        dolbyRenderer?.stop()
        dolbyRenderer = nil
        try? engine.pause()
        let stoppingEngine = engine
        loadSubmissionGate.advance(to: generation) { try? stoppingEngine.stop() }
        qualityUpgradeTask?.cancel()
        qualityUpgradeTask = nil
        upgradeFor = nil
        racingLossless = false
        smartMixInProgress = false
        smartTransitionWindow = nil
        pendingAutomixPlan = nil
        mixFadeUntil = nil
        analysisTier = nil
        analysisConfidence = nil
        analysisSources = nil
        automixCueSeconds = nil
        playingIndex = index
        current = entry
        historyVideoID = youtubeVideoID(for: entry)
        let outgoingPosition = position
        position = startAt ?? 0
        duration = 0
        lastError = nil
        partyOutputResumeFailed = false
        state = .buffering
        holdAfterLoad = false
        loadingGeneration = generation
        if refreshAutoplay {
            maybeAutoplay(force: true)
        } else {
            maybeAutoplay(lowWaterRefill: true)
        }
        nowPlaying.updateCommands(canNext: playingIndex + 1 < queue.count || repeatMode == .all, canPrevious: true, canSeek: false)
        dolbyRenderer?.stop()
        dolbyRenderer = nil
        engineLoadedId = nil
        loadedSourcePath = nil
        loadedSourceHeaders = [:]
        sourceHeadersByPath.removeAll(keepingCapacity: true)
        sourceEntryIDsByPath.removeAll(keepingCapacity: true)
        nowPlaying.update(
            id: entry.id, title: entry.title, artist: entry.artist,
            duration: 0, artworkData: entry.artworkData,
            thumbnailUrl: entry.thumbnailUrl, isPlaying: false, position: position
        )
        widgetPublisher.publish(entry: entry, isPlaying: false,
                                canNext: canPlayNext, canPrevious: canPlayPrevious)
        persistSession()
        // Start read-ahead after this selection has loaded (syncEngineQueueNext).
        // Rapid Next taps must not start four speculative resolver walks ahead
        // of the track the listener is actually waiting for.
        if wasAudible && !recoveringCurrent {
            PlaybackTrackerBridge.shared.onTrackChanged(positionSeconds: Int64(outgoingPosition))
        }
        let engine = self.engine
        let loadSubmissionGate = self.loadSubmissionGate
        let prefs = ResolvePrefs.current()
        let resume = startAt ?? 0
        let task = Task.detached(priority: automatic ? .utility : .userInitiated) {
            var failureReason = PlaybackFailureHistory.Reason.preparation
            do {
                let outcome = try await PlaybackPreparationPolicy.prepareForLoad(engineStartup: engineStartupTask) {
                    if let repeatedSource {
                        await latencyRecorder(ProcessInfo.processInfo.systemUptime, "cached", "repeat")
                        return ResolveOutcome(source: repeatedSource, leftover: nil)
                    }
                    let selected = try await Self.resolveSource(
                        entry, prefs: prefs, mode: sourceMode, latencyResolved: latencyRecorder
                    )
                    return try await Self.bufferPreparedSource(selected, mediaId: entry.id)
                }
                failureReason = .playback
                let stillCurrent = await MainActor.run { [weak self] in
                    self?.playGeneration == generation
                }
                guard stillCurrent else { return }
                await MainActor.run { [weak self] in
                    guard let self, self.playGeneration == generation else { return }
                    self.noteResolved(entry, outcome: outcome, prefs: prefs)
                }
                let resolved = outcome.source
                if PlaybackCodecCapabilities.shared.canRenderDolby(codec: resolved.codec, headers: resolved.headers) {
                    _ = try await AudioSessionManager.activate(preferredSampleRate: nil)
                    try await self.loadDolby(resolved, entry: entry, start: resume, generation: generation)
                    return
                }
                // Manual loads cut: no Automix planning on this path. The
                // blend machinery (safety overlap, analysis, re-plan) belongs
                // to the background prefetcher, whose armed track a manual
                // Next promotes directly via trySkipToArmed. Planning here as
                // well would hold an explicit tap for the seconds analysis
                // costs — and a tap means now.
                // Inspect the resolved source before loading it so the output
                // can request its native clock family (44.1 or 48 kHz) and, on
                // eligible macOS routes, open an exact integer stream before
                // the first decoded samples reach the mixer. Probe failures do
                // not prevent ordinary playback.
                let sourceFormat = try? engine.probeAudioSource(
                    source: resolved.source,
                    headers: resolved.headers
                )
                let currentAfterProbe = await MainActor.run { [weak self] in
                    self?.playGeneration == generation
                }
                guard currentAfterProbe else { return }
                let matchRate = PlatformSettings.shared.getBoolean(
                    key: "match_source_sample_rate", default: true
                )
                let sessionFormat = try await AudioSessionManager.activate(
                    preferredSampleRate: matchRate
                        ? sourceFormat.map { Double($0.sampleRate) }
                        : nil
                )
                let start = await MainActor.run { [weak self] () -> Double? in
                    guard let self, self.playGeneration == generation else { return nil }
                    return QueueEntry.playbackSeconds(self.partyLoadTarget?(entry)?.position ?? resume)
                }
                guard let start else { return }
                let loadRequest = LoadRequest(
                    source: resolved.source,
                    title: entry.title,
                    artist: entry.artist,
                    startSeconds: start,
                    plan: nil,
                    headers: resolved.headers,
                    claimedKbps: PlayingSourceQuality.advertisedBitrate(resolved.kbps),
                    loudnessDb: resolved.loudnessDb,
                    // Not bookkeeping: the mixer schedules a transition against
                    // the end of the outgoing track, and a container that
                    // declares no length gives it nothing to schedule against —
                    // the incoming is then never armed and the queue advances by
                    // a cut. We already know the length.
                    durationSeconds: entry.durationSeconds > 0 ? entry.durationSeconds : resolved.durationSec.map(Double.init)
                )
                // Engine setup and the command submission share one serial
                // lane. If another selection arrives after this request passes
                // the gate, its load is submitted after this one; if it arrives
                // first, this older generation is discarded here.
                guard let info = try loadSubmissionGate.performIfCurrent(generation: generation, {
                    do {
                        try engine.prepareTrackOutput(
                            sourceRate: sourceFormat?.sampleRate ?? 0,
                            sourceChannels: sourceFormat?.channels ?? 0,
                            sourceBitDepth: sourceFormat?.bitDepth ?? 0,
                            codec: sourceFormat?.codec ?? "",
                            losslessPcm: sourceFormat?.losslessPcm ?? false,
                            matchSourceRate: matchRate,
                            sessionRate: sessionFormat?.rate,
                            sessionChannels: sessionFormat?.channels
                        )
                    } catch {
                        NSLog("[BitChord] track output preparation failed; continuing with current output")
                    }
                    guard loadSubmissionGate.isCurrent(generation) else { return nil as TrackInfoRec? }
                    return try engine.loadTrackPaused(request: loadRequest)
                }), let info else { return }
                await MainActor.run { [weak self] in
                    guard let self, self.playGeneration == generation else { return }
                    do {
                        let target = self.partyLoadTarget?(entry)
                        var position = start
                        if let desired = target?.position, abs(desired - start) > 0.1 {
                            position = self.clampedLoadPosition(desired, duration: info.durationSeconds)
                            engine.seek(seconds: position)
                        }
                        let hold = target.map { !$0.isPlaying } ?? self.holdAfterLoad
                        if !hold {
                            self.prepareNowPlayingForPlayback(entry: entry, duration: info.durationSeconds, position: position)
                            try engine.play()
                        }
                        self.currentLoudnessDb = resolved.loudnessDb
                        self.loadDidSucceed(
                            entry: entry, info: info,
                            startAt: position, headers: resolved.headers, held: hold
                        )
                    } catch {
                        self.loadDidFail(entry: entry, error: error, automatic: automatic, retryPosition: retryPosition)
                    }
                }
            } catch {
                let reason = failureReason
                await MainActor.run { [weak self] in
                    guard let self, self.playGeneration == generation else { return }
                    self.loadDidFail(entry: entry, error: error, automatic: automatic, reason: reason, retryPosition: retryPosition)
                }
            }
        }
#if os(iOS)
        playbackStartTask = task
#else
        _ = task
#endif
    }

    private func clampedLoadPosition(_ position: Double, duration: Double) -> Double {
        let seconds = QueueEntry.playbackSeconds(position)
        return duration.isFinite && duration > 0 ? min(seconds, duration) : seconds
    }

    private func loadDolby(_ source: ResolvedSource, entry: QueueEntry, start: Double, generation: UInt64) async throws {
        guard playGeneration == generation else { return }
        let renderer = AppleDolbyRenderer()
        renderer.volume = targetOutputGain
        renderer.rate = Float(playbackRate)
        dolbyRenderer = renderer
        applySpatialPreference()
        do {
            let initialPosition = QueueEntry.playbackSeconds(partyLoadTarget?(entry)?.position ?? start)
            let info = try await renderer.prepare(source: source.source, title: entry.title, artist: entry.artist,
                codec: source.codec, headers: source.headers, startAt: initialPosition, claimedKbps: PlayingSourceQuality.advertisedBitrate(source.kbps))
            guard playGeneration == generation, dolbyRenderer === renderer else { renderer.stop(); return }
            renderer.onEnd = { [weak self, weak renderer] in
                guard let self, self.playGeneration == generation, self.dolbyRenderer === renderer else { return }
                self.handleTrackEnded(.natural, source: source.source)
            }
            renderer.onFailure = { [weak self, weak renderer] in
                guard let self, self.playGeneration == generation, self.dolbyRenderer === renderer else { return }
                self.pausePlayback()
                if self.partyPlaybackActive {
                    self.loadingGeneration = nil
                    self.engineLoadedId = nil
                    self.recordSourceFailure(entry.id)
                }
                self.lastError = "The Dolby source stopped serving playable audio."
            }
            var position = initialPosition
            // The AVPlayer seek completes asynchronously. Recheck the party after it
            // completes in case the host paused or resumed while it was seeking.
            for _ in 0..<2 {
                guard let desired = partyLoadTarget?(entry)?.position else { break }
                let target = clampedLoadPosition(desired, duration: info.durationSeconds)
                guard abs(target - position) > 0.1 else { break }
                let reachedTarget = await renderer.seekForPartyStart(target)
                guard playGeneration == generation, dolbyRenderer === renderer else { renderer.stop(); return }
                guard reachedTarget else { break }
                position = target
            }
            let target = partyLoadTarget?(entry)
            let hold = target.map { !$0.isPlaying } ?? holdAfterLoad
            if !hold {
                prepareNowPlayingForPlayback(entry: entry, duration: info.durationSeconds, position: position)
                renderer.play()
            }
            loadDidSucceed(entry: entry, info: info, startAt: position, headers: [:], held: hold)
        } catch {
            renderer.stop()
            if dolbyRenderer === renderer { dolbyRenderer = nil }
            throw error
        }
    }
}
