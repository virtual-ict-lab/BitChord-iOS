import Foundation
import BitChordShared

/// Sends player commands to the party and applies the server's playback to this device.
@MainActor
final class PartySync {
    private static let stateConfirmationTimeoutMs: Int64 = 12_000
    private static let silentHostEndGraceMs: Int64 = 3_000

    enum Command {
        case select([QueueEntry], index: Int)
        case enqueue([QueueEntry], playNext: Bool)
        case play, pause, toggle, next, previous, ended
        case seek(Double)
    }

    private enum Selection {
        case replace([String])
        case queueRow(index: Int, videoIDs: [String])
    }

    private struct PendingSelection {
        let id = UUID()
        let membership: PartyMembership
        let selection: Selection
        let supersededEndSeq: Int64?
    }

    private struct TransportIntent {
        let playing: Bool
        let connection: UUID
        let videoID: String?
        let queueIndex: Int32
        let expectedSeq: Int64
        let deadlineMs: Int64
    }

    private struct TerminalPause {
        let connection: UUID
        let queueIndex: Int32
        let endpoint: Int64?
        var replacementAwaitingPause: UUID?
        var confirmed = false
    }

    private struct EndAdvance {
        let playbackSeq: Int64
        let queueSeq: Int64
        let sourceVideoID: String
        let prefixThroughTarget: [String]
    }

    private struct UpcomingTrack: Equatable {
        let currentVideoID: String
        let index: Int
        let nextVideoID: String
    }

    struct LoadTarget {
        let position: Double?
        let isPlaying: Bool
    }

    private let controller: PlaybackController
    private let toast: ToastCenter
    private let coordinator = PartyCoordinator.shared
    private let judge = PartyDriftJudge()
    private let transitionBackgroundTime = PlaybackLoadBackgroundTime.forApplication()
    private var pendingSelection: PendingSelection?
    private var selectionTask: Task<Void, Never>?
    private var selectionAwaitingState: (playbackSeq: Int64, connection: UUID, deadlineMs: Int64)?
    private var initialSync = true
    private var loadedVideoId: String?
    private var loadedQueueIndex: Int32?
    private var lastPlaybackSeq: Int64?
    private var syncedClockConnection: UUID?
    private var endedPlaybackSeq: Int64?
    private var endWasOverridden = false
    private var endSent: (connection: UUID, deadlineMs: Int64)?
    private var endAdvance: EndAdvance?
    private var terminalPause: TerminalPause?
    private var queueStartSent: (connection: UUID, deadlineMs: Int64)?
    private var transportIntent: TransportIntent?
    private var wasPartyPlaying = false
    private var waitingForPartyResume = false
    private var loadNetworkPath: Int?
    private var loadConnection: UUID?
    private var retryAt: TimeInterval?
    private var retryDelay: TimeInterval = 2
    private var lastReport: (position: Int64, playing: Bool)?
    private var membership: PartyMembership?
    private var task: Task<Void, Never>?
    private var upcomingTrack: UpcomingTrack?
    private var upcomingURLTask: Task<Void, Never>?

    private(set) var isActive = false

    init(controller: PlaybackController, toast: ToastCenter) {
        self.controller = controller
        self.toast = toast
        controller.partyLoadTarget = { [weak self] entry in self?.loadTarget(for: entry) }
    }

    func start(reconcileImmediately: Bool = true) {
        guard let membership = coordinator.membership, self.membership !== membership else { return }
        stop()
        self.membership = membership
        isActive = true
        initialSync = true
        controller.applyPartyTiming()
        if reconcileImmediately { reconcile() }
        task = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(700))
                guard !Task.isCancelled, let self else { return }
                self.reconcile()
            }
        }
    }

    func stop() {
        guard isActive else { return }
        if let membership {
            controller.cancelPendingPartyLoad(from: membership)
            let hasReplacement = coordinator.membership.map { $0 !== membership } ?? false
            if coordinator.switchingRooms || hasReplacement,
               let loadedVideoId, controller.current?.videoId == loadedVideoId {
                controller.pauseForBackground()
            }
        }
        isActive = false
        membership = nil
        task?.cancel()
        task = nil
        cancelUpcomingURL()
        judge.reset()
        pendingSelection = nil
        selectionTask?.cancel()
        selectionTask = nil
        selectionAwaitingState = nil
        resetTrackRetry()
        loadedVideoId = nil
        loadedQueueIndex = nil
        lastPlaybackSeq = nil
        syncedClockConnection = nil
        queueStartSent = nil
        transportIntent = nil
        resetEndedTrack()
        wasPartyPlaying = false
        waitingForPartyResume = false
        lastReport = nil
        if coordinator.membership == nil {
            controller.applyPartyTiming()
            controller.publishPresence()
        }
    }

    /// True means the command belongs to the party, even if this member cannot send it.
    func handle(_ command: Command) -> Bool {
        guard coordinator.membership != nil else { return false }
        let state = coordinator.session.current
        if case .ended = command {
            // Remember the occurrence that actually finished, even when the
            // socket is down or the next server update has yet to be applied.
            guard coordinator.membership === membership, let loadedVideoId,
                  state.playback.track?.videoId == loadedVideoId,
                  let lastPlaybackSeq, endedPlaybackSeq == nil else { return true }
            endedPlaybackSeq = lastPlaybackSeq
            transitionBackgroundTime.begin()
            sendPendingEnd(state, positionMs: sharedPosition(state))
            return true
        }

        if case let .select(entries, index) = command {
            if state.you != nil, !state.canControl {
                toast.show("Only the host can change the music", kind: .failure)
            } else {
                select(entries, index: index)
            }
            return true
        }

        guard state.connection == .live, let connection = PartySocket.readyConnection else {
            toast.show("Connecting to the party", kind: .info)
            return true
        }
        guard state.canControl else {
            toast.show("Only the host can change the music", kind: .failure)
            return true
        }

        switch command {
        case let .enqueue(entries, playNext):
            let tracks = entries.prefix(25).compactMap { partyTrack($0) }
            guard !tracks.isEmpty else { unavailableTrack(); return true }
            // Adding to an empty room is still an append. A queue replacement can
            // erase another listener's addition before the first track starts.
            if !coordinator.queueAdd(tracks: tracks, playNext: playNext) {
                toast.show("Connecting to the party", kind: .info)
            }
        case .play, .pause, .toggle:
            let currentIntent = outstandingTransportIntent(state, connection: connection)
            let playing = currentIntent?.playing ?? state.playback.isPlaying
            switch command {
            case .play: setPlaying(true, state: state, connection: connection, current: currentIntent)
            case .pause: setPlaying(false, state: state, connection: connection, current: currentIntent)
            default: setPlaying(!playing, state: state, connection: connection, current: currentIntent)
            }
        case .next:
            if state.playback.track == nil { _ = startQueuedTrack(state) }
            else if coordinator.next() { overridePendingEnd() }
        case .previous:
            let goBack = sharedPosition(state) <= milliseconds(PlaybackController.backRestartsAfter) && state.playback.queueIndex > 0
            let sent = goBack ? coordinator.previous() : coordinator.seek(positionMs: 0)
            if sent { overridePendingEnd() }
        case let .seek(seconds):
            let requested = milliseconds(seconds)
            let duration = state.playback.track?.durationMs?.int64Value ?? 0
            if coordinator.seek(positionMs: duration > 0 ? min(requested, duration) : requested) { overridePendingEnd() }
        case .select, .ended:
            break
        }
        return true
    }

    private func outstandingTransportIntent(_ state: PartyState, connection: UUID) -> TransportIntent? {
        guard let intent = transportIntent, intent.connection == connection,
              state.playback.seq < intent.expectedSeq,
              state.playback.track?.videoId == intent.videoID,
              state.playback.queueIndex == intent.queueIndex,
              PartySocket.localNowMs() < intent.deadlineMs else {
            transportIntent = nil
            return nil
        }
        return intent
    }

    private func rememberTransportIntent(_ playing: Bool, state: PartyState, connection: UUID, after revision: Int64) {
        // The revision comes from a remote server. A malformed upper bound must
        // not trap Swift when a control or a second pending toggle increments it.
        guard revision < .max else { transportIntent = nil; return }
        transportIntent = TransportIntent(
            playing: playing, connection: connection, videoID: state.playback.track?.videoId,
            queueIndex: state.playback.queueIndex, expectedSeq: revision + 1,
            deadlineMs: PartySocket.localNowMs() + 3_000
        )
    }

    private func setPlaying(_ playing: Bool, state: PartyState, connection: UUID, current: TransportIntent?) {
        guard playing != (current?.playing ?? state.playback.isPlaying) else {
            // A second Pause can explicitly keep an ended room paused.
            if !playing { overridePendingEnd() }
            return
        }
        if playing, state.playback.track == nil, current == nil {
            if !startQueuedTrack(state) { toast.show("Choose a song to play together", kind: .info) }
            return
        }

        let playback = state.playback
        let atEnd = trackDurationMs(playback).map { playback.positionMs >= $0 } ?? false
        let sent: Bool
        if playing, !playback.isPlaying, atEnd {
            // Resuming an ended playhead would reload at EOF and immediately
            // pause again. Go to an added song or replay the finished one.
            sent = hasTrackAfter(playback) ? coordinator.next() : coordinator.restartTrack()
        } else {
            sent = playing ? coordinator.play() : coordinator.pause()
        }
        if sent {
            overridePendingEnd()
            rememberTransportIntent(playing, state: state, connection: connection, after: current?.expectedSeq ?? state.playback.seq)
        }
    }

    private func startQueuedTrack(_ state: PartyState) -> Bool {
        guard state.playback.track == nil, state.canControl,
              state.queue.seq == state.playback.queueSeq, let first = state.queue.items.first,
              pendingSelection == nil, selectionTask == nil,
              let connection = PartySocket.readyConnection else { return false }
        let now = PartySocket.localNowMs()
        if let selectionAwaitingState, selectionAwaitingState.playbackSeq == state.playback.seq,
           selectionAwaitingState.connection == connection {
            if now >= selectionAwaitingState.deadlineMs { PartySocket.reconnectIfCurrent(connection) }
            return true
        }
        if let queueStartSent, queueStartSent.connection == connection {
            if now >= queueStartSent.deadlineMs { PartySocket.reconnectIfCurrent(connection) }
            return true
        }
        // An absolute selection cannot step past the head if a repeat request
        // arrives during reconnect. Keep the queue that the listeners assembled.
        guard coordinator.setTrack(track: first, positionMs: 0, queueIndex: 0) else { return false }
        queueStartSent = (connection, now + Self.stateConfirmationTimeoutMs)
        rememberTransportIntent(true, state: state, connection: connection, after: state.playback.seq)
        return true
    }

    private func sendPendingEnd(_ state: PartyState, positionMs: Int64) {
        let playback = state.playback
        guard state.connection == .live, state.isHost, playback.isPlaying,
              playback.seq == endedPlaybackSeq, !endWasOverridden, pendingSelection == nil, selectionTask == nil,
              let connection = PartySocket.readyConnection,
              outstandingTransportIntent(state, connection: connection) == nil else { return }
        let now = PartySocket.localNowMs()
        // A pong acknowledges delivery. Wait briefly for the resulting playback
        // state before trying to advance the track that was playing before it.
        if let selectionAwaitingState, selectionAwaitingState.playbackSeq == playback.seq,
           now < selectionAwaitingState.deadlineMs { return }
        if waitingForEndConfirmation(connection, now: now) { return }
        // One device can finish a shorter rendition before the party does.
        let durationMs = trackDurationMs(playback)
        if let durationMs, positionMs < durationMs { return }

        if var pause = terminalPause, pause.connection != connection, hasTrackAfter(playback) {
            // An old pause can still be waiting for the server's room lock. Wait for its
            // live state before starting another track; a welcome alone cannot confirm it.
            pause.replacementAwaitingPause = connection
            terminalPause = pause
            return
        }
        if endAdvance != nil || hasTrackAfter(playback) {
            sendEndAdvance(state, connection: connection, now: now)
            return
        }
        let sent = durationMs.map { coordinator.pauseAt(positionMs: $0) } ?? coordinator.pause()
        if sent {
            terminalPause = TerminalPause(connection: connection, queueIndex: playback.queueIndex, endpoint: durationMs)
            endSent = (connection, now + Self.stateConfirmationTimeoutMs)
        }
    }

    private func sendEndAdvance(_ state: PartyState, connection: UUID, now: Int64) {
        let playback = state.playback
        let index = Int(playback.queueIndex)
        let queue = state.queue
        guard let sourceID = playback.track?.videoId, index >= -1, queue.seq == playback.queueSeq,
              hasTrackAfter(playback), queue.items.indices.contains(index + 1),
              index == -1 || queue.items[index].videoId == sourceID else { return }
        let nextIndex = index + 1
        let next = queue.items[nextIndex]
        let prefix = queue.items.prefix(nextIndex + 1)
        // Either socket's request may run first. Both must select the same occurrence.
        // An edit after that occurrence is safe, including an append during reconnect.
        if let previous = endAdvance {
            guard queue.seq >= previous.queueSeq, playback.seq == previous.playbackSeq,
                  sourceID == previous.sourceVideoID,
                  prefix.elementsEqual(previous.prefixThroughTarget, by: { $0.videoId == $1 }) else {
                transitionBackgroundTime.end()
                return
            }
        }
        if coordinator.setTrack(track: next, positionMs: 0, queueIndex: Int32(nextIndex)) {
            if endAdvance == nil {
                endAdvance = EndAdvance(playbackSeq: playback.seq, queueSeq: queue.seq,
                                        sourceVideoID: sourceID, prefixThroughTarget: prefix.map(\.videoId))
            }
            endSent = (connection, now + Self.stateConfirmationTimeoutMs)
        }
    }

    private func waitingForEndConfirmation(_ connection: UUID, now: Int64) -> Bool {
        guard let endSent, endSent.connection == connection else { return false }
        // Read a fresh snapshot before deciding if the exact end action can be retried.
        if now >= endSent.deadlineMs { PartySocket.reconnectIfCurrent(connection) }
        return true
    }

    private func advanceAfterTerminalPause(_ state: PartyState) {
        guard pendingSelection == nil, selectionTask == nil, var pause = terminalPause,
              let endedPlaybackSeq, let connection = PartySocket.readyConnection else { return }
        let playback = state.playback
        guard state.isHost, playback.seq > endedPlaybackSeq, playback.seq == endedPlaybackSeq + 1,
              playback.track?.videoId == loadedVideoId, playback.queueIndex == pause.queueIndex,
              pause.endpoint.map({ $0 == playback.positionMs }) ?? true, hasTrackAfter(playback) else {
            terminalPause = nil
            return
        }
        if !pause.confirmed {
            guard connection == pause.connection || connection == pause.replacementAwaitingPause,
                  let memberID = state.you?.memberId, playback.updatedBy == memberID,
                  state.pauseHadQueuedSuccessor else {
                terminalPause = nil
                return
            }
            // The server already had a successor when it applied our end-of-queue pause.
            // Later equal-revision queue edits cannot establish that fact.
            pause.confirmed = true
            terminalPause = pause
            endSent = nil
        }
        let now = PartySocket.localNowMs()
        guard !waitingForEndConfirmation(connection, now: now) else { return }
        sendEndAdvance(state, connection: connection, now: now)
    }

    private func trackDurationMs(_ playback: PartyPlayback) -> Int64? {
        guard let track = playback.track else { return nil }
        if let duration = track.durationMs?.int64Value, duration > 0 { return duration }
        guard controller.current?.videoId == track.videoId else { return nil }
        let duration = milliseconds(controller.duration)
        return duration > 0 ? duration : nil
    }

    private func hasTrackAfter(_ playback: PartyPlayback) -> Bool {
        Int(playback.queueIndex) + 1 < Int(playback.queueLength)
    }

    private func overridePendingEnd() {
        guard endedPlaybackSeq != nil else { return }
        // Keep the finished occurrence until the server moves on. Clearing it here would let
        // a delayed decoder callback or the host watchdog start the same transition again.
        endWasOverridden = true
        endSent = nil
        endAdvance = nil
        terminalPause = nil
        transitionBackgroundTime.end()
    }

    private func resetEndedTrack() {
        endedPlaybackSeq = nil
        endWasOverridden = false
        endSent = nil
        endAdvance = nil
        terminalPause = nil
        transitionBackgroundTime.end()
    }

    private func select(_ entries: [QueueEntry], index: Int) {
        guard entries.indices.contains(index), let track = partyTrack(entries[index]) else {
            unavailableTrack()
            return
        }
        let upcoming = entries.dropFirst(index + 1).prefix(25).compactMap { partyTrack($0) }
        play(track, queue: [track] + upcoming)
    }

    private func play(_ track: PartyTrack, queue: [PartyTrack], positionMs: Int64 = 0) {
        let json = PartyOutgoingJson.shared
        // Set the track before replacing the queue so the server accepts the new index.
        retainSelection(.replace([
            json.setTrack(track: track, positionMs: positionMs, queueIndex: -1),
            json.setQueue(items: queue, queueIndex: 0)
        ]))
    }

    func playFromQueue(_ queue: PartyQueue, at index: Int) -> Bool {
        guard coordinator.membership != nil, queue.items.indices.contains(index) else { return false }
        let state = coordinator.session.current
        guard state.you == nil || state.canControl else { return false }
        retainSelection(.queueRow(index: index, videoIDs: queue.items.map(\.videoId)))
        return true
    }

    private func retainSelection(_ selection: Selection) {
        guard let membership = coordinator.membership else { return }
        start(reconcileImmediately: false)
        initialSync = false
        pendingSelection = PendingSelection(membership: membership, selection: selection, supersededEndSeq: endedPlaybackSeq)
        sendPendingSelection()
    }

    private func indexForQueueSelection(_ index: Int, in displayed: [String], current: [PartyTrack]) -> Int? {
        let latest = current.map(\.videoId)
        if displayed == latest { return index }

        // The server exposes video IDs, including duplicates, with no ID for a
        // queue occurrence. Only rebase a track that is unique in both snapshots.
        let videoID = displayed[index]
        guard displayed.filter({ $0 == videoID }).count == 1 else { return nil }
        let matches = latest.indices.filter { latest[$0] == videoID }
        return matches.count == 1 ? matches.first : nil
    }

    private func sendPendingSelection() {
        let state = coordinator.session.current
        guard selectionTask == nil, let selection = pendingSelection,
              coordinator.membership === selection.membership, state.connection == .live,
              let connection = PartySocket.readyConnection else { return }
        guard state.canControl else {
            pendingSelection = nil
            toast.show("Only the host can change the music", kind: .failure)
            return
        }
        if case .queueRow = selection.selection, state.queue.seq != state.playback.queueSeq { return }
        selectionTask = Task { [weak self] in
            guard !Task.isCancelled, let self else { return }
            guard self.pendingSelection?.id == selection.id,
                  self.coordinator.membership === selection.membership,
                  PartySocket.readyConnection == connection else {
                self.selectionTask = nil
                self.sendPendingSelection()
                return
            }

            let latestState = self.coordinator.session.current
            guard latestState.connection == .live, latestState.canControl else {
                self.selectionTask = nil
                self.sendPendingSelection()
                return
            }

            let frames: [String]
            switch selection.selection {
            case let .replace(payload):
                frames = payload
            case let .queueRow(index, videoIDs):
                let queue = latestState.queue
                guard queue.seq == latestState.playback.queueSeq else {
                    self.selectionTask = nil
                    return
                }
                guard let actualIndex = self.indexForQueueSelection(index, in: videoIDs, current: queue.items) else {
                    self.selectionTask = nil
                    self.pendingSelection = nil
                    self.toast.show("The party queue changed. Choose the song again.", kind: .info)
                    return
                }
                let track = queue.items[actualIndex]
                frames = [PartyOutgoingJson.shared.setTrack(track: track, positionMs: 0, queueIndex: Int32(actualIndex))]
            }

            let sent = await PartySocket.sendSelection(frames, connection: connection)
            guard !Task.isCancelled else { return }
            self.selectionTask = nil
            if sent {
                if let ended = selection.supersededEndSeq, ended == self.endedPlaybackSeq {
                    self.overridePendingEnd()
                }
                self.selectionAwaitingState = (latestState.playback.seq, connection, PartySocket.localNowMs() + 3_000)
                if self.pendingSelection?.id == selection.id { self.pendingSelection = nil }
                self.sendPendingSelection()
            }
        }
    }

    private func partyTrack(_ entry: QueueEntry) -> PartyTrack? {
        guard let id = controller.youtubeVideoID(for: entry), !id.isEmpty else { return nil }
        return entry.asPartyTrack(videoId: id)
    }

    private func unavailableTrack() {
        toast.show("This song can’t be shared in a party", kind: .failure)
    }

    private func milliseconds(_ seconds: Double) -> Int64 {
        guard seconds.isFinite else { return 0 }
        return Int64(min(max(seconds, 0), Double(Int32.max)) * 1_000)
    }

    func reconcile() {
        let state = coordinator.session.current
        guard state.inParty else { stop(); return }
        guard coordinator.membership === membership, state.connection == .live else {
            cancelUpcomingURL()
            return
        }
        let playback = state.playback
        sendPendingSelection()

        if initialSync {
            initialSync = false
            if state.isHost, playback.track == nil, playback.queueLength == 0, state.queue.items.isEmpty,
                      controller.isPlaying || controller.isBuffering,
                      let entry = controller.current, let track = partyTrack(entry) {
                let upcoming = controller.queue.dropFirst(max(0, controller.playingIndex + 1))
                    .prefix(25).compactMap { partyTrack($0) }
                play(track, queue: [track] + upcoming, positionMs: milliseconds(controller.position))
                return
            }
        }
        guard let track = playback.track else {
            cancelUpcomingURL()
            if playback.queueLength == 0 { queueStartSent = nil }
            if state.isHost { _ = startQueuedTrack(state) }
            if loadedVideoId != nil { controller.publishPresence() }
            controller.pauseForBackground()
            loadedVideoId = nil
            loadedQueueIndex = nil
            lastPlaybackSeq = nil
            resetEndedTrack()
            wasPartyPlaying = false
            waitingForPartyResume = false
            resetTrackRetry()
            return
        }

        queueStartSent = nil
        let measuredConnection = state.clockSynced ? PartySocket.readyConnection : nil
        let clockJustSynced = measuredConnection != nil && measuredConnection != syncedClockConnection
        syncedClockConnection = measuredConnection
        let positionMs = sharedPosition(state)
        let partyResumed = playback.isPlaying && !wasPartyPlaying
        let partyPaused = !playback.isPlaying && wasPartyPlaying
        wasPartyPlaying = playback.isPlaying
        // The local engine may already be silent when the shared pause arrives.
        if partyPaused { controller.publishPresence() }
        let nextSlot = playback.queueIndex
        let transportChanged = lastPlaybackSeq != nil && lastPlaybackSeq != playback.seq
        lastPlaybackSeq = playback.seq
        let changedSlot = transportChanged && loadedQueueIndex.map { $0 >= 0 && nextSlot >= 0 && $0 != nextSlot } == true
        let playingAgain = endedPlaybackSeq.map { playback.isPlaying && $0 != playback.seq } ?? false
        let shouldLoad = loadedVideoId != track.videoId || controller.current?.videoId != track.videoId
            || changedSlot || playingAgain
        if !shouldLoad, state.isHost, playback.isPlaying, endedPlaybackSeq == nil,
           let durationMs = track.durationMs?.int64Value, durationMs > 0, positionMs >= durationMs {
            // A failed or interrupted host may never receive a decoder end event.
            // Give a still-loading host some time and preserve a longer audible rendition.
            if controller.partyLoadFailed || (state.clockSynced && !controller.isPlaying &&
                positionMs - durationMs >= Self.silentHostEndGraceMs) {
                endedPlaybackSeq = playback.seq
                transitionBackgroundTime.begin()
            }
        }
        let outputFailed = playback.isPlaying && controller.partyOutputResumeFailed && !controller.wasInterrupted
        let retry = !shouldLoad && endedPlaybackSeq == nil &&
            retryFailedPlayback(outputFailed: outputFailed, partyResumed: partyResumed)
        if shouldLoad || retry {
            if retry || upcomingTrack?.nextVideoID != track.videoId { cancelUpcomingURL() }
            judge.reset()
            if shouldLoad { resetTrackRetry() }
            loadNetworkPath = NetworkQuality.shared.pathChanges
            loadConnection = PartySocket.readyConnection
            retryAt = nil
            loadedVideoId = track.videoId
            loadedQueueIndex = nextSlot
            waitingForPartyResume = !playback.isPlaying
            controller.withLocalIntentSuppressed {
                let start = Double(positionMs) / 1_000
                if retry && outputFailed {
                    // The source is still loaded. Recover the audio route without
                    // fetching it again, then carry on from the shared playhead.
                    if abs(positionMs - milliseconds(controller.position)) > 250 { controller.seek(to: start) }
                    controller.togglePlayPause()
                } else if retry {
                    controller.loadCurrent(controller.playingIndex, startAt: start, refreshAutoplay: false, freshResolution: true)
                } else {
                    controller.play([QueueEntry.asPartyTrack(track)], at: 0, startAt: start)
                }
                if !playback.isPlaying, controller.isPlaying || controller.isBuffering {
                    controller.togglePlayPause()
                }
            }
            resetEndedTrack()
            return
        }
        loadedQueueIndex = nextSlot
        if endedPlaybackSeq != nil {
            if playback.isPlaying { sendPendingEnd(state, positionMs: positionMs) }
            else {
                cancelUpcomingURL()
                advanceAfterTerminalPause(state)
                if terminalPause == nil { transitionBackgroundTime.end() }
            }
            return
        }
        reconcileUpcomingURL(state, track: track, positionMs: positionMs)

        controller.withLocalIntentSuppressed {
            if !playback.isPlaying {
                if controller.isPlaying || controller.isBuffering {
                    waitingForPartyResume = true
                    controller.togglePlayPause()
                }
                if abs(positionMs - milliseconds(controller.position)) > 250 {
                    controller.seek(to: Double(positionMs) / 1_000)
                }
                judge.reset()
            } else if partyResumed || waitingForPartyResume, controller.canResumePartyTrack {
                waitingForPartyResume = false
                if abs(positionMs - milliseconds(controller.position)) > 250 {
                    controller.seek(to: Double(positionMs) / 1_000)
                }
                controller.togglePlayPause()
            } else if controller.isPlaying {
                let localMs = milliseconds(controller.position)
                if transportChanged || clockJustSynced {
                    let tolerance: Int64 = transportChanged ? 250 : 1_200
                    if abs(positionMs - localMs) > tolerance { controller.seek(to: Double(positionMs) / 1_000) }
                    judge.reset()
                    return
                }
                // Before a pong, a server position is a snapshot that can be
                // several seconds old, so it must not drive automatic seeks.
                guard state.clockSynced else { return }
                let decision = judge.onTick(
                    partyPositionMs: positionMs, localPositionMs: localMs, localIsPlaying: true,
                    partyIsPlaying: true, nowMs: PartySocket.localNowMs()
                )
                if let seek = decision as? PartyDriftJudgeDecisionSeek {
                    controller.seek(to: Double(seek.seekToMs) / 1_000)
                }
            }
        }

        if state.canControl, controller.current?.videoId == track.videoId {
            report(positionMs: milliseconds(controller.position), playing: controller.isPlaying)
        }
    }

    private func reconcileUpcomingURL(_ state: PartyState, track: PartyTrack, positionMs: Int64) {
        let playback = state.playback
        let index = Int(playback.queueIndex)
        guard NetworkQuality.shared.connected, state.clockSynced, playback.isPlaying, controller.isPlaying,
              index >= 0, state.queue.seq == playback.queueSeq,
              state.queue.items.indices.contains(index + 1), state.queue.items[index].videoId == track.videoId,
              let duration = trackDurationMs(playback), positionMs < duration, duration - positionMs <= 8_000 else {
            // Preserve a matching lookup when that song becomes the active load.
            if upcomingTrack?.nextVideoID != track.videoId { cancelUpcomingURL() }
            return
        }
        let candidate = UpcomingTrack(
            currentVideoID: track.videoId, index: index, nextVideoID: state.queue.items[index + 1].videoId
        )
        guard candidate != upcomingTrack else { return }
        cancelUpcomingURL()
        upcomingTrack = candidate
        upcomingURLTask = Task { [weak self] in
            guard !Task.isCancelled, let self, self.upcomingTrack == candidate else { return }
            await self.controller.warmPartyTrackURL(candidate.nextVideoID)
        }
    }

    private func cancelUpcomingURL() {
        upcomingURLTask?.cancel()
        upcomingURLTask = nil
        upcomingTrack = nil
    }

    private func sharedPosition(_ state: PartyState) -> Int64 {
        let playback = state.playback
        guard playback.isPlaying else { return max(0, playback.positionMs) }
        guard state.clockSynced else { return max(0, playback.effectivePositionMs) }
        return max(0, coordinator.session.correctedPosition(
            playback: playback,
            localNowMs: PartySocket.localNowMs()
        ))
    }

    // A load can outlive several playback frames. Take the target again while
    // the prepared source is still silent, just before releasing it to output.
    private func loadTarget(for entry: QueueEntry) -> LoadTarget? {
        guard isActive, let loadedVideoId, entry.videoId == loadedVideoId else { return nil }
        let state = coordinator.session.current
        let playback = state.playback
        let changedSlot = lastPlaybackSeq != playback.seq &&
            loadedQueueIndex.map { $0 >= 0 && playback.queueIndex >= 0 && $0 != playback.queueIndex } == true
        guard coordinator.membership === membership, state.connection == .live,
              playback.track?.videoId == entry.videoId, !changedSlot else {
            waitingForPartyResume = true
            return LoadTarget(position: nil, isPlaying: false)
        }
        waitingForPartyResume = !playback.isPlaying
        return LoadTarget(position: Double(sharedPosition(state)) / 1_000, isPlaying: playback.isPlaying)
    }

    private func retryFailedPlayback(outputFailed: Bool, partyResumed: Bool) -> Bool {
        let network = NetworkQuality.shared
        guard outputFailed || (controller.partyLoadFailed && network.connected) else { return false }
        if loadNetworkPath != network.pathChanges || loadConnection != PartySocket.readyConnection || partyResumed {
            retryDelay = 2
            return true
        }
        let now = Double(PartySocket.localNowMs()) / 1_000
        guard let retryAt else {
            self.retryAt = now + retryDelay
            return false
        }
        guard now >= retryAt else { return false }
        retryDelay = min(retryDelay * 2, 30)
        return true
    }

    private func resetTrackRetry() {
        loadNetworkPath = nil
        loadConnection = nil
        retryAt = nil
        retryDelay = 2
    }

    private func report(positionMs: Int64, playing: Bool) {
        if let lastReport, lastReport.playing == playing, abs(positionMs - lastReport.position) < 1_000 {
            return
        }
        lastReport = (positionMs, playing)
        coordinator.report(positionMs: positionMs, isPlaying: playing)
    }
}
