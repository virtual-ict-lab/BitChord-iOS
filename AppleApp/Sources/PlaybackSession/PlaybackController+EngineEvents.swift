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

// Engine callbacks: state, handoffs, track ends, durations and errors.
extension PlaybackController {
    func handleState(_ newState: PlaybackState) {
        guard dolbyRenderer == nil, let loaded = engineLoadedId, loaded == current?.id else { return }
        // Stopped is untagged and can arrive after a different selection
        // started. The mixer follows a real EOF with a source-tagged end.
        if newState == .stopped && state == .playing && loadedSourcePath != nil { return }
        guard PlaybackEngineEventPolicy.acceptsState(
            newState, current: state,
            awaitingSelection: loadingGeneration == playGeneration || pendingStartGeneration == playGeneration
                || deferredNetworkRecovery?.generation == playGeneration,
            protectTransportIntent: true
        ) else { return }
        state = newState
        if let current {
            nowPlaying.update(
                id: current.id, title: current.title, artist: current.artist,
                duration: duration, artworkData: current.artworkData,
                thumbnailUrl: current.thumbnailUrl,
                isPlaying: newState == .playing
            )
        }
        widgetPublisher.publish(entry: current, isPlaying: newState == .playing,
                                canNext: canPlayNext, canPrevious: canPlayPrevious)
        if newState == .stopped {
            nowPlaying.stop()
        }
        if newState == .paused { persistSession() }
    }

    func handleHandoff(_ info: TrackInfoRec) {
        guard engineLoadedId != nil, pendingStartGeneration != playGeneration else { return }
        // The engine flipped to the incoming track. Trust-but-verify: the
        // mixer only arms what the gated queueNext asked for, but a manual
        // skip promotes on reply and flips the index itself, so a handoff
        // that follows it (or one from a superseded arm) must not advance
        // the queue a second time.
        if repeatMode != .one {
            if let next = nextEntry, PlaybackEngineEventPolicy.matchesEntry(
                source: info.source, entryID: next.id, preparedEntryIDs: sourceEntryIDsByPath
            ) {
                // The expected advance — fall through to the index logic.
            } else if let current, engineLoadedId == current.id, loadedSourcePath == info.source {
                // Already here: adopt the authoritative path/headers and stop.
                // This is the skip path's own handoff arriving after the reply
                // already flipped the queue, or a duplicate delivery.
                loadedSourcePath = info.source
                adoptSourceQuality(info, for: current.id)
                if let headers = sourceHeadersByPath.removeValue(forKey: info.source) {
                    loadedSourceHeaders = headers
                }
                sourceEntryIDsByPath.removeValue(forKey: info.source)
                let seconds = QueueEntry.playbackSeconds(info.durationSeconds)
                if seconds > 0 { duration = seconds }
                return
            } else {
                // A stale voice from a superseded arm (e.g. a blend abandoned
                // by a manual skip). Acting on it would move or stop the wrong
                // track.
                NSLog("[BitChord] ignoring handoff for untracked voice")
                return
            }
        }
        let previousIndex = playingIndex
        let incomingIndex: Int
        // The engine flipped to the incoming track. Repeat-one with Automix is
        // a self-mix: stay on the same queue item. Repeat-all wrap lands on 0.
        if repeatMode == .one {
            guard PlaybackEngineEventPolicy.matchesEntry(
                source: info.source, entryID: current?.id, preparedEntryIDs: sourceEntryIDsByPath
            ) else { return }
            incomingIndex = playingIndex
        } else if let next = nextPlayableIndex(after: playingIndex) {
            incomingIndex = next
        } else {
            return
        }
        if let failed = rememberFailedOutgoingSource(), state == .playing || state == .stopped {
            // The engine clock already belongs to the incoming voice. Retry
            // from the last published position of the failed outgoing voice.
            if recoverInterruptedStream(source: failed, explanation: "Incomplete audio at the transition; retrying the previous source.",
                                        handoffPosition: position)
                || stopAfterFailedRecovery(source: failed, confirmedStreamFailure: true, at: position) {
                sourceEntryIDsByPath.removeValue(forKey: info.source)
                return
            }
        }
        playingIndex = incomingIndex
        handoffGeneration &+= 1
        let outgoingPosition = position
        let sameSong = current?.id == queue[playingIndex].id
        let sameArtworkSource = sameSong && playingIndex == previousIndex && loadedSourcePath == info.source
        let retainedArtwork = sameArtworkSource ? current?.artworkData : nil
        autoplayRefresh.invalidate()
        current = queue[playingIndex]
        // Local covers need not be copied into the saved queue. Keep an already
        // loaded cover across a repeat of the same file without fetching again.
        if current?.artworkData == nil { current?.artworkData = retainedArtwork }
        if let current { streamRecovery.select(current.id, resetAttempts: true) }
        historyVideoID = current.flatMap(youtubeVideoID)
        duration = QueueEntry.playbackSeconds(info.durationSeconds)
        position = 0
        if let entry = current {
            // Adopt the incoming file before any artwork/cache work. Reading
            // the outgoing file here can attach its cover to the new song.
            engineLoadedId = entry.id
            failedSources.didPlay(entry.id)
            loadedSourcePath = info.source
            adoptSourceQuality(info, for: entry.id)
            loadedSourceHeaders = sourceHeadersByPath.removeValue(forKey: info.source) ?? [:]
            sourceEntryIDsByPath.removeValue(forKey: info.source)
            // A repeat of the same occurrence keeps its in-flight lookup and its
            // connectivity retry. A different queue occurrence owns a new lookup.
            if !sameArtworkSource || (entry.artworkData == nil && artworkRefreshTask == nil) {
                refreshArtwork(entry, sourcePath: info.source)
            }
            if !sameSong {
                fetchLyrics(for: entry)
                fetchCanvas(for: entry)
            }
            nerd = dolbyRenderer?.nerd ?? engine.nerdStats()
            racingLossless = QualityUpgrade.isRacing(entry.id)
            scrobbleArmed = false
            scrobbleSent = false
            PlaybackTrackerBridge.shared.onTrackChanged(positionSeconds: Int64(outgoingPosition))
            if let id = historyVideoID {
                QueueBuilderBridge.shared.rememberPlayed(videoId: id)
                PlaybackTrackerBridge.shared.onPlaying(videoId: id)
            }
            publishPresence()
            nowPlaying.update(
                id: entry.id, title: entry.title, artist: entry.artist,
                duration: duration, artworkData: entry.artworkData,
                thumbnailUrl: entry.thumbnailUrl, isPlaying: isPlaying, position: position
            )
            beginSmartMixIfNeeded()
            if dolbyRenderer == nil { lookForBetterCopy(entry, codec: info.codec, kbps: info.kbps) }
        }
        persistSession()
        syncEngineQueueNext()
        scheduleSequencing()
        maybeAutoplay(lowWaterRefill: true)
    }

    func handleTrackEnded(_ reason: TrackEndReason, source: String) {
        guard liveSearchQueue?.waitingAtNaturalEnd != true else { return }
        guard state != .paused, !hasDeferredNetworkRecovery, pendingStartGeneration != playGeneration else { return }
        if state == .stopped, engineLoadedId == nil { return }
        // A drained mixer can emit an end with no source after the failed voice
        // was stopped. The pending selection has no voice of its own to end yet.
        if loadingGeneration != nil && loadedSourcePath == nil { return }
        if reason == .error {
            if !recoverInterruptedStream(source: source, explanation: "The audio decoder stopped; requesting a fresh stream at the same position.") {
                stopAfterFailedRecovery(source: source, confirmedStreamFailure: true)
            }
            return
        }
        guard reason == .natural else { return }
        // A natural end for a voice the transport already left (manual skip,
        // or a blend that already handed off) must not move or stop the new
        // selection. Empty source keeps backward compatibility with callers
        // that do not report one.
        guard PlaybackEngineEventPolicy.acceptsEnd(source: source, loadedSource: loadedSourcePath) else { return }
        if resumeAfterFailedDownload(source: source.isEmpty ? loadedSourcePath : source) { return }
        if historyVideoID != nil {
            PlaybackTrackerBridge.shared.onPlaybackFinished(positionSeconds: Int64(position))
        }
        if sleepAfterTrack {
            pauseAtSleepBoundary()
            return
        }
        if let current, !scrobbleSent {
            ScrobbleBridge.shared.scrobble(
                artist: scrobbleArtist(for: current), title: current.title, album: current.albumName,
                durationSec: Swift.Int32(duration)
            )
            scrobbleSent = true
        }
        // Source validation above excludes the outgoing voice after a handoff.
        // If the current voice reaches EOS, prefetch may have failed or not
        // finished. Advance with a fresh load instead of assuming it was armed.
        PlaybackDebugLog.shared.record("natural end without handoff; index=\(playingIndex) count=\(queue.count)", about: current?.id)
        dolbyRenderer?.stop()
        dolbyRenderer = nil
        engineLoadedId = nil
        if routePartyCommand(.ended) {
            state = .stopped
            nowPlaying.updateRate(0, position: position)
            deactivateAudioSessionIfIdle()
            return
        }
        switch repeatMode {
        case .one:
            // Automix self-mix should have handed off before EOS. A natural end
            // here means the blend never armed — reopen rather than sit stopped
            // (the previous seek-after-EOF path left the decoder finished).
            restartCurrentAfterNaturalEnd()
        case .all, .off:
            if let next = nextPlayableIndex(after: playingIndex) {
                if repeatMode == .all, trySkipToArmed(next, automatic: true) {
                    maybeAutoplay(lowWaterRefill: true)
                    return
                }
                loadCurrent(next, refreshAutoplay: false, automatic: true)
                return
            }
            if !waitForLiveSearchAtNaturalEnd() { finishNaturalRun() }
        }
    }

    func pauseAtSleepBoundary() {
        // Both players have reached EOF. A later Play must reopen the selected
        // track instead of resuming the exhausted decoder and ending immediately.
        sleepAfterTrack = false
        pausePlayback(releaseAudioSession: true, at: 0)
        dolbyRenderer?.stop()
        dolbyRenderer = nil
        engineLoadedId = nil
        loadedSourcePath = nil
        restoredStart = nil
        playGeneration &+= 1
        let engine = self.engine
        loadSubmissionGate.advance(to: playGeneration) { try? engine.stop() }
        try? engine.holdTrackEnd(hold: false)
        try? engine.setSleepGain(gain: 1)
    }

    func finishNaturalRun() {
        state = .stopped
        position = 0
        nowPlaying.updateRate(0.0, position: 0)
        nowPlaying.stop()
        deactivateAudioSessionIfIdle()
    }

    /// A "natural end" that is really a download that gave up part-way (the
    /// bridge leaves `.failed` beside the file). Reload the same track at the
    /// same position — a fresh resolve, so a fresh URL — instead of moving on
    /// as if the song had finished. If retries are exhausted after playback
    /// advanced, keep the current position available for another try.
    private func resumeAfterFailedDownload(source: String?) -> Bool {
        guard let source else { return false }
        let failures = engine.drainSourceErrors()
        let failed = FileManager.default.fileExists(atPath: source + ".failed") || failures.contains { $0.source == source }
        guard failed else { return false }
        if recoverInterruptedStream(source: source, explanation: "Playback was interrupted; requesting a fresh stream at the same position.") {
            return true
        }
        if playbackPosition > 0 || partyPlaybackActive,
           stopAfterFailedRecovery(source: source, confirmedStreamFailure: true) {
            return true
        }
        if let entry = current, loadedSourcePath == source {
            recordSourceFailure(entry.id)
        }
        return false
    }

    /// Reopen the current queue item after a natural end. Seeking a finished
    /// voice after the mixer has drained often fails to produce audio again;
    /// a fresh load is what actually loops without Automix.
    private func restartCurrentAfterNaturalEnd() {
        guard queue.indices.contains(playingIndex) else { return }
        let index = playingIndex
        scrobbleArmed = false
        scrobbleSent = false
        dolbyRenderer?.stop()
        dolbyRenderer = nil
        engineLoadedId = nil
        loadCurrent(index, refreshAutoplay: false, reuseCurrentSource: true)
    }

    /// Reuse the selected recording rather than resolving a new rendition at EOS.
    func repeatableCurrentSource() -> ResolvedSource? {
        guard let source = loadedSourcePath, source.hasPrefix("/"),
              FileManager.default.fileExists(atPath: source),
              !FileManager.default.fileExists(atPath: source + ".failed"),
              !FileManager.default.fileExists(atPath: source + ".playback-cancelled") else { return nil }
        return ResolvedSource(source: source, headers: loadedSourceHeaders,
            kbps: Int(nerd?.kbps ?? 0), lossless: QualityUpgrade.Format.isLosslessCodec(nerd?.codec), codec: nerd?.codec,
            durationSec: duration > 0 ? Int(duration.rounded()) : nil,
            loudnessDb: currentLoudnessDb, origin: resolvedOrigin[current?.id ?? ""] ?? .cache,
            youtubeVideoId: historyVideoID)
    }

    func handleDuration(_ seconds: Double) {
        guard let loaded = engineLoadedId, loaded == current?.id,
              loadingGeneration != playGeneration, QueueEntry.supportedDuration.contains(seconds) else { return }
        duration = seconds
        publishSmartWindow()
        // The lyric lookup may have gone out before the container said how long
        // the track is — the one field that lets most of these providers choose
        // between takes — and a lookup made blind is not evidence that there are
        // no lyrics. Upstream defers and re-runs on the length; so does this.
        if lyricsNeedsDurationRefresh, seconds > 0, let entry = current {
            lyricsNeedsDurationRefresh = false
            fetchLyrics(for: entry)
        }
    }

    /// Look again for the track that is playing.
    ///
    /// The "Change" sheet edits *which* sources are enabled and in what order,
    /// and those settings only ever applied to the next track: nothing re-ran
    /// the lookup for the one on screen, so a wrong or missing lyric could not
    /// be fixed from the player at all — the only way was to disable sources
    /// globally and play the track again. Upstream has a per-track provider
    /// picker for this; re-running with the settings the listener just changed
    /// is the part that makes those settings mean something.
    func refetchLyrics() {
        guard let entry = current else { return }
        fetchLyrics(for: entry)
    }

    func handleError(_ message: String) {
        // Untagged errors can concern the upcoming voice, a seek or even
        // diagnostics. A confirmed failure of the active source is handled
        // separately in recordSourceFailure.
        lastError = message
    }

    /// The track that plays after this one, for work done ahead of it (the
    /// music video is found and lined up while this track plays).
    var upNextEntry: QueueEntry? { nextEntry }

    /// The first index after [index] whose track has not just failed every way
    /// of playing it, or nil past the end of the queue.
    func nextPlayableIndex(after index: Int, allowWrap: Bool = true) -> Int? {
        failedSources.nextPlayableIndex(after: index, count: queue.count, wrapping: allowWrap && repeatMode == .all) { queue[$0].id }
    }

    /// A prepared voice can take over before the outgoing decoder reports EOF.
    /// Preserve the failure before changing the owner of loadedSourcePath.
    @discardableResult
    func rememberFailedOutgoingSource() -> String? {
        guard let entry = current, let path = loadedSourcePath, path.hasPrefix("/"),
              FileManager.default.fileExists(atPath: path + ".failed") else { return nil }
        recordSourceFailure(entry.id)
        return path
    }

    func recordSourceFailure(_ id: String, skipUntil: Date? = nil, reason: PlaybackFailureHistory.Reason = .playback) {
        if reason == .playback, engineLoadedId == id, current?.id == id,
           resolvedOrigin[id] == .substitute, QualityUpgrade.forcedStream(id) != nil {
            QualityUpgrade.refuseUpgrades(id)
            debugLog.record("broke on its upgrade; no more swaps", about: id)
        }
        // Previous can bring back tracks outside the current rolling window.
        let reachable = Set(playbackContextEntries.lazy.map(\.id)).union(queue.lazy.map(\.id))
        failedSources.record(id, inQueue: reachable, skipUntil: skipUntil, reason: reason)
    }

    /// Steps the queue over [entry] for ten minutes, upstream's window for a
    /// track that refused every ask. A failure while offline, or behind
    /// YouTube's bot check, says nothing about the track, so it is not held
    /// against it.
    @discardableResult
    func markUnplayable(_ entry: QueueEntry, after error: Error, reason: PlaybackFailureHistory.Reason) -> Bool {
        guard NetworkQuality.shared.connected else { return false }
        let nsError = error as NSError
        let message = error.localizedDescription
        guard nsError.domain != NSURLErrorDomain,
              !InnertubeStreamResolver.StreamError.isBotCheck(error),
              !message.localizedCaseInsensitiveContains("offline"),
              !message.localizedCaseInsensitiveContains("network connection") else { return false }
        recordSourceFailure(entry.id, skipUntil: Date().addingTimeInterval(600), reason: reason)
        return true
    }

    var nextEntry: QueueEntry? {
        if repeatMode == .one {
            // Automix: blend the track into itself. Without Automix there is no
            // engine next — EOS reopens the same item.
            return automixEnabled ? current : nil
        }
        if let next = nextPlayableIndex(after: playingIndex) { return queue[next] }
        return nil
    }
}
