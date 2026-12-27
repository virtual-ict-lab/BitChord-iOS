import Foundation

@main
@MainActor
enum Checks {
    static func main() async {
        let coordinator = PartyCoordinator.shared
        var failed = 0
        func check(_ label: String, _ value: Bool) {
            print(value ? "PASS: \(label)" : "FAIL: \(label)")
            if !value { failed += 1 }
        }
        func fixture(host: Bool = true) -> (PartySync, PlaybackController) {
            coordinator.membership = PartyMembership()
            coordinator.session.current = PartyState(isHost: host)
            coordinator.session.current.queue.items = [PartyTrack(videoId: "first"), PartyTrack(videoId: "second")]
            coordinator.outbox = []
            PartySocket.readyConnection = UUID()
            PartySocket.nowMs = 0
            let controller = PlaybackController()
            let sync = PartySync(controller: controller, toast: ToastCenter())
            sync.start()
            return (sync, controller)
        }

        do {
            let (sync, _) = fixture()
            coordinator.session.current.playback.effectivePositionMs = 10_000
            coordinator.session.current.connection = .connecting
            PartySocket.readyConnection = nil
            _ = sync.handle(.ended)
            check("the host sends no advance on a disconnected socket", coordinator.outbox.isEmpty)
            coordinator.session.current.connection = .live
            PartySocket.readyConnection = UUID()
            sync.reconcile()
            sync.reconcile()
            check("the host advances exactly once when the same ended track reconnects", coordinator.outbox == ["start:1:second"])
            sync.stop()
        }

        do {
            let (sync, _) = fixture()
            coordinator.session.current.playback.seq = .max - 1
            _ = sync.handle(.toggle)
            _ = sync.handle(.toggle)
            coordinator.session.current.playback.seq = .max
            _ = sync.handle(.pause)
            check("extreme server revisions and pending controls never overflow", coordinator.outbox == ["pause", "play", "pause"])
            sync.stop()
        }

        for serverAdvanced in [false, true] {
            let (sync, _) = fixture()
            coordinator.session.current.playback.effectivePositionMs = 10_000
            _ = sync.handle(.ended)
            PartySocket.nowMs = 11_999
            sync.reconcile()
            check("an unconfirmed advance is sent only once on the original socket",
                  coordinator.outbox == ["start:1:second"] && PartySocket.readyConnection != nil)
            PartySocket.nowMs = 12_000
            sync.reconcile()
            check("a missing advance response forces a fresh snapshot before retry",
                  coordinator.outbox == ["start:1:second"] && PartySocket.readyConnection == nil)

            if serverAdvanced {
                coordinator.session.current.playback =
                    PartyPlayback(track: PartyTrack(videoId: "second"), seq: 2, queueIndex: 1)
            }
            PartySocket.readyConnection = UUID()
            sync.reconcile()
            sync.reconcile()
            let expected = serverAdvanced ? ["start:1:second"] : ["start:1:second", "start:1:second"]
            check("the refreshed playhead decides whether to retry advance", coordinator.outbox == expected)
            sync.stop()
        }

        do {
            let (sync, _) = fixture()
            coordinator.session.current.playback.effectivePositionMs = 10_000
            _ = sync.handle(.ended)
            PartySocket.nowMs = 11_000
            _ = sync.handle(.select([QueueEntry(videoId: "chosen")], index: 0))
            for _ in 0..<3 { await Task.yield() }
            PartySocket.nowMs = 12_000
            sync.reconcile()
            check("advance recovery leaves a newly sent track selection time to take effect",
                  coordinator.outbox == ["start:1:second", "track:-1:chosen", "queue"] && PartySocket.readyConnection != nil)
            sync.stop()
        }

        do {
            let (sync, _) = fixture()
            coordinator.session.current.playback.effectivePositionMs = 10_000
            coordinator.session.current.connection = .connecting
            PartySocket.readyConnection = nil
            _ = sync.handle(.ended)
            coordinator.session.current.connection = .live
            coordinator.session.current.playback = PartyPlayback(track: PartyTrack(videoId: "second"), seq: 2, queueIndex: 1)
            PartySocket.readyConnection = UUID()
            sync.reconcile()
            check("the host does not skip a track the server already advanced to", coordinator.outbox.isEmpty)
            sync.stop()
        }

        do {
            let (sync, controller) = fixture()
            controller.partyLoadFailed = true
            coordinator.session.current.playback.effectivePositionMs = 9_000
            sync.reconcile()
            check("a host with a failed source still gives listeners time to finish", coordinator.outbox.isEmpty)
            coordinator.session.current.playback.effectivePositionMs = 10_000
            sync.reconcile()
            sync.reconcile()
            check("a failed host source does not strand the queue after the shared track ends", coordinator.outbox == ["start:1:second"])
            sync.stop()
        }

        do {
            let (sync, controller) = fixture()
            controller.isPlaying = false
            controller.isBuffering = true
            coordinator.session.current.playback.effectivePositionMs = 12_999
            sync.reconcile()
            check("a slow host source gets a grace period after the shared end", coordinator.outbox.isEmpty)
            coordinator.session.current.clockSynced = false
            coordinator.session.current.playback.effectivePositionMs = 13_000
            sync.reconcile()
            check("a stale playhead cannot advance a stalled host", coordinator.outbox.isEmpty)
            coordinator.session.current.clockSynced = true
            sync.reconcile()
            sync.reconcile()
            check("a stalled host advances once after the synced shared end", coordinator.outbox == ["start:1:second"])
            sync.stop()
        }

        do {
            let (sync, controller) = fixture()
            controller.isPlaying = true
            coordinator.session.current.playback.effectivePositionMs = 13_000
            sync.reconcile()
            check("a longer rendition still playing is not cut short by the watchdog", coordinator.outbox.isEmpty)
            sync.stop()
        }

        do {
            let (sync, controller) = fixture(host: false)
            controller.isPlaying = false
            coordinator.session.current.playback.effectivePositionMs = 13_000
            sync.reconcile()
            check("a stalled guest cannot advance the party timeline", coordinator.outbox.isEmpty)
            sync.stop()
        }

        do {
            let (sync, controller) = fixture()
            controller.isPlaying = false
            coordinator.session.current.playback.queueLength = 1
            coordinator.session.current.playback.effectivePositionMs = 13_000
            sync.reconcile()
            sync.reconcile()
            check("the watchdog pauses at the shared endpoint when there is no next song",
                  coordinator.outbox == ["pause:10000"])
            sync.stop()
        }

        do {
            let (sync, _) = fixture()
            let head = PartyTrack(videoId: "head")
            coordinator.session.current.playback = PartyPlayback(
                track: nil, queueSeq: 1, queueIndex: -1, queueLength: 1, isPlaying: false
            )
            coordinator.session.current.queue = PartyQueue(seq: 1, items: [head])
            sync.reconcile()
            PartySocket.nowMs = 11_999
            sync.reconcile()
            check("the initial queued song is only sent once while awaiting confirmation", coordinator.outbox == ["start:0:head"])
            PartySocket.nowMs = 12_000
            sync.reconcile()
            check("an unanswered queue start requests a fresh snapshot", PartySocket.readyConnection == nil)
            PartySocket.readyConnection = UUID()
            sync.reconcile()
            sync.reconcile()
            check("a fresh empty snapshot lets the host retry the same head", coordinator.outbox == ["start:0:head", "start:0:head"])
            sync.stop()
        }

        do {
            let (sync, _) = fixture()
            let head = PartyTrack(videoId: "head")
            coordinator.session.current.playback = PartyPlayback(
                track: nil, queueSeq: 1, queueIndex: -1, queueLength: 1, isPlaying: false
            )
            coordinator.session.current.queue = PartyQueue(seq: 1, items: [head])
            sync.reconcile()
            PartySocket.nowMs = 12_000
            sync.reconcile()
            PartySocket.readyConnection = UUID()
            coordinator.session.current.playback = PartyPlayback(track: head, seq: 2, queueSeq: 1, queueLength: 1)
            sync.reconcile()
            sync.reconcile()
            check("a fresh snapshot showing an accepted start does not restart the first song",
                  coordinator.outbox == ["start:0:head"])
            sync.stop()
        }

        do {
            let (sync, _) = fixture()
            coordinator.session.current.playback = PartyPlayback(
                track: nil, queueSeq: 1, queueIndex: -1, queueLength: 1, isPlaying: false
            )
            coordinator.session.current.queue = PartyQueue(seq: 1, items: [PartyTrack(videoId: "head")])
            _ = sync.handle(.select([QueueEntry(videoId: "chosen")], index: 0))
            for _ in 0..<3 { await Task.yield() }
            sync.reconcile()
            check("the queue head cannot override a manual selection awaiting its state",
                  coordinator.outbox == ["track:-1:chosen", "queue"])
            PartySocket.nowMs = 3_000
            sync.reconcile()
            check("a manual selection missing its state refreshes the socket before starting the head",
                  coordinator.outbox == ["track:-1:chosen", "queue"] && PartySocket.readyConnection == nil)
            PartySocket.readyConnection = UUID()
            sync.reconcile()
            check("a manual selection with no state update does not strand the queue",
                  coordinator.outbox == ["track:-1:chosen", "queue", "start:0:head"])
            sync.stop()
        }

        do {
            let (sync, controller) = fixture(host: false)
            controller.isPlaying = true
            controller.position = 5
            coordinator.session.current.playback.seq += 1
            coordinator.session.current.playback.effectivePositionMs = 5_500
            sync.reconcile()
            sync.reconcile()
            check("an explicit seek within drift tolerance applies once", controller.seeks == [5.5])
            _ = sync.handle(.ended)
            sync.reconcile()
            check("the guest never advances the shared queue after local end", coordinator.outbox.isEmpty)
            sync.stop()
        }

        do {
            let (sync, controller) = fixture(host: false)
            coordinator.session.current.playback.effectivePositionMs = 4_000
            check("a slow load starts at the current shared position",
                  controller.partyLoadTarget?(controller.current!)?.position == 4)
            coordinator.session.current.playback.isPlaying = false
            coordinator.session.current.playback.positionMs = 4_200
            coordinator.session.current.playback.seq += 1
            let paused = controller.partyLoadTarget?(controller.current!)
            check("a remote pause during preparation holds output at the paused position",
                  paused?.isPlaying == false && paused?.position == 4.2)
            coordinator.session.current.playback.seq += 1
            coordinator.session.current.playback.isPlaying = true
            coordinator.session.current.playback.effectivePositionMs = 4_500
            let resumed = controller.partyLoadTarget?(controller.current!)
            check("a resume during preparation releases output at the latest position",
                  resumed?.isPlaying == true && resumed?.position == 4.5)
            coordinator.session.current.playback = PartyPlayback(track: PartyTrack(videoId: "second"), seq: 4, queueIndex: 1)
            check("a superseded load remains silent until the new selection is applied",
                  controller.partyLoadTarget?(controller.current!)?.isPlaying == false)
            sync.reconcile()
            check("the later selection takes over the local player", controller.loads == ["first", "second"])
            sync.stop()
        }

        do {
            let (sync, controller) = fixture()
            coordinator.session.current.playback.effectivePositionMs = 3_000
            _ = sync.handle(.ended)
            sync.reconcile()
            check("a shorter local rendition does not cut off the other listeners", coordinator.outbox.isEmpty)
            coordinator.session.current.playback.queueIndex = 1
            coordinator.session.current.playback.queueLength = 3
            coordinator.session.current.queue.items = ["preceding", "first", "second"].map { PartyTrack(videoId: $0) }
            sync.reconcile()
            check("a queue edit does not reload the same playing occurrence", controller.loads == ["first"])
            coordinator.session.current.playback.effectivePositionMs = 10_000
            sync.reconcile()
            check("the host uses the queue after the edit when advancing", coordinator.outbox == ["start:2:second"])
            sync.stop()
        }

        do {
            let (sync, _) = fixture(host: false)
            coordinator.session.current.playback = PartyPlayback(track: nil, queueIndex: -1, queueLength: 0, isPlaying: false)
            _ = sync.handle(.enqueue([QueueEntry(videoId: "guest-a")], playNext: false))
            _ = sync.handle(.enqueue([QueueEntry(videoId: "guest-b")], playNext: true))
            check("two empty-room additions append without replacing each other",
                  coordinator.outbox == ["add:guest-a", "add:guest-b"])
            sync.stop()
        }

        do {
            let (sync, _) = fixture()
            coordinator.session.current.playback = PartyPlayback(track: nil, queueSeq: 2, queueIndex: -1, queueLength: 2, isPlaying: false)
            coordinator.session.current.queue = PartyQueue(seq: 1, items: [PartyTrack(videoId: "old")])
            sync.reconcile()
            check("the host waits for the matching queue revision before starting", coordinator.outbox.isEmpty)
            coordinator.session.current.queue = PartyQueue(seq: 2, items: [PartyTrack(videoId: "guest-a"), PartyTrack(videoId: "guest-b")])
            sync.reconcile()
            sync.reconcile()
            check("the host starts the first queued track once without replacing the queue",
                  coordinator.outbox == ["start:0:guest-a"])
            sync.stop()
        }

        do {
            // A newly attached host may already have solo playback open.
            let (oldSync, _) = fixture()
            oldSync.stop()
            coordinator.membership = PartyMembership()
            coordinator.session.current.playback = PartyPlayback(track: nil, queueSeq: 1, queueIndex: -1, queueLength: 1, isPlaying: false)
            coordinator.session.current.queue = PartyQueue(seq: 1, items: [PartyTrack(videoId: "guest-first")])
            let controller = PlaybackController()
            controller.current = QueueEntry(videoId: "local-song")
            controller.isPlaying = true
            let sync = PartySync(controller: controller, toast: ToastCenter())
            sync.start()
            _ = sync.handle(.play)
            _ = sync.handle(.next)
            check("a pending queue start stays on the first guest song despite local playback and repeated controls",
                  coordinator.outbox == ["start:0:guest-first"])
            sync.stop()
        }

        func queuedSelection(before: [String], after: [String], tapped: Int) async -> [String] {
            let (sync, _) = fixture(host: false)
            coordinator.session.current.connection = .connecting
            PartySocket.readyConnection = nil
            let displayed = PartyQueue(seq: 1, items: before.map { PartyTrack(videoId: $0) })
            coordinator.session.current.queue = displayed
            coordinator.session.current.playback.queueSeq = 1
            _ = sync.playFromQueue(displayed, at: tapped)
            coordinator.session.current.connection = .live
            PartySocket.readyConnection = UUID()
            coordinator.session.current.playback.queueSeq = 2
            sync.reconcile()
            for _ in 0..<3 { await Task.yield() }
            let sentBeforeQueueRefresh = coordinator.outbox
            coordinator.session.current.queue = PartyQueue(seq: 2, items: after.map { PartyTrack(videoId: $0) })
            sync.reconcile()
            for _ in 0..<3 { await Task.yield() }
            let sentAfterQueueRefresh = coordinator.outbox
            sync.stop()
            check("the queued selection waits for a fresh snapshot", sentBeforeQueueRefresh.isEmpty)
            return sentAfterQueueRefresh
        }

        let rebased = await queuedSelection(before: ["A", "B", "C"], after: ["B", "C"], tapped: 1)
        check("the selected track uses its new index after reconnect", rebased == ["track:0:B"])
        let repeated = await queuedSelection(before: ["A", "B", "A"], after: ["A", "B", "A"], tapped: 2)
        check("an unchanged queue preserves the selected occurrence of a repeated track", repeated == ["track:2:A"])
        let ambiguous = await queuedSelection(before: ["A", "B", "A"], after: ["A", "A", "C"], tapped: 2)
        check("an edited queue with indistinguishable duplicates sends no stale selection", ambiguous.isEmpty)
        let removed = await queuedSelection(before: ["A", "B"], after: ["A"], tapped: 1)
        check("a track removed while disconnected is not started", removed.isEmpty)

        do {
            let (sync, _) = fixture()
            coordinator.session.current.playback.effectivePositionMs = 10_000
            _ = sync.handle(.select([QueueEntry(videoId: "chosen")], index: 0))
            _ = sync.handle(.ended)
            check("automatic advance waits while a manual selection is being sent", coordinator.outbox.isEmpty)
            for _ in 0..<3 { await Task.yield() }
            sync.reconcile()
            check("socket confirmation alone does not advance the old track",
                  coordinator.outbox == ["track:-1:chosen", "queue"])
            coordinator.session.current.playback = PartyPlayback(track: PartyTrack(videoId: "chosen"), seq: 2)
            sync.reconcile()
            check("the new shared selection discards the previous track's pending end",
                  coordinator.outbox == ["track:-1:chosen", "queue"])
            sync.stop()
        }

        do {
            let (sync, _) = fixture()
            coordinator.session.current.playback.effectivePositionMs = 10_000
            _ = sync.handle(.select([QueueEntry(videoId: "rejected")], index: 0))
            _ = sync.handle(.ended)
            for _ in 0..<3 { await Task.yield() }
            PartySocket.nowMs = 10_000
            sync.reconcile()
            sync.reconcile()
            check("a rejected selection cannot strand the ended track",
                  coordinator.outbox == ["track:-1:rejected", "queue", "start:1:second"])
            sync.stop()
        }

        do {
            let (sync, controller) = fixture(host: false)
            check("a listener aligns to the shared clock even with faster solo playback selected",
                  controller.engine.speed == 1 && !controller.engine.skipsSilence)
            PlatformSettings.shared.speed = 0.75
            controller.updateSpeed(0.75)
            controller.updateSkipSilence(enabled: true)
            check("preference changes cannot alter the party's playback timeline",
                  controller.engine.speed == 1 && !controller.engine.skipsSilence)
            controller.regionEdgesBySource["cached"] = (2, 8)
            controller.preparedRegionSources.insert("cached")
            controller.applyPartyTiming()
            let region = controller.engine.regions["cached"]
            check("solo silence trimming does not carry over into an existing party source",
                  region?.audibleStartSeconds == 0 && region?.audibleEndSeconds == nil &&
                  region?.excluded.isEmpty == true && controller.preparedRegionSources.isEmpty)
            coordinator.membership = nil
            sync.stop()
            check("leaving restores the latest solo playback preferences",
                  controller.engine.speed == 0.75 && controller.engine.skipsSilence && controller.regionRefreshes == 1)
        }

        do {
            let (sync, controller) = fixture(host: false)
            controller.partyOutputResumeFailed = true
            coordinator.session.current.playback.effectivePositionMs = 6_000
            coordinator.session.current.playback.isPlaying = false
            coordinator.session.current.playback.positionMs = 6_000
            sync.reconcile()
            check("paused party does not restart an output that failed",
                  !controller.isPlaying && controller.loads == ["first"])
            coordinator.session.current.playback.isPlaying = true
            coordinator.session.current.playback.seq += 1
            sync.reconcile()
            check("a failed output resumes at the shared position using the loaded audio",
                  controller.isPlaying && controller.position == 6 && controller.loads == ["first"])
            sync.stop()
        }

        do {
            let (sync, controller) = fixture(host: false)
            coordinator.session.current.playback.effectivePositionMs = 7_000
            controller.partyOutputResumeFailed = true
            controller.outputFailuresToSimulate = 1
            controller.wasInterrupted = true
            NetworkQuality.shared.connected = false
            sync.reconcile()
            check("the party does not fight a system audio interruption", controller.outputResumeAttempts == 0)
            controller.wasInterrupted = false
            sync.reconcile()
            PartySocket.nowMs = 2_000
            sync.reconcile()
            sync.reconcile()
            check("an unsuccessful output retry is backed off",
                  controller.outputResumeAttempts == 1 && !controller.isPlaying)
            PartySocket.nowMs = 6_000
            sync.reconcile()
            check("loaded audio does not need network availability for an output retry",
                  controller.outputResumeAttempts == 2 && controller.isPlaying)
            NetworkQuality.shared.connected = true
            sync.stop()
        }

        do {
            let (sync, controller) = fixture()
            _ = sync.handle(.pause)
            coordinator.session.current.playback.seq += 1
            coordinator.session.current.playback.isPlaying = false
            _ = sync.handle(.pause)
            _ = sync.handle(.play)
            coordinator.session.current.playback.seq += 1
            coordinator.session.current.playback.isPlaying = true
            _ = sync.handle(.play)
            check("explicit native transport commands follow shared state without toggling it",
                  coordinator.outbox == ["pause", "play"])
            coordinator.session.current.canControl = false
            _ = sync.handle(.pause)
            check("native Pause obeys the host-only permission setting", coordinator.outbox == ["pause", "play"])
            coordinator.session.current.canControl = true
            coordinator.session.current.playback.queueIndex = 1
            coordinator.session.current.playback.effectivePositionMs = 1_000
            controller.position = 15
            _ = sync.handle(.previous)
            _ = sync.handle(.seek(30))
            check("Previous and Seek use the shared position and duration, not the local decoder",
                  coordinator.outbox == ["pause", "play", "previous", "seek:10000"])
            sync.stop()
        }

        do {
            let (sync, _) = fixture()
            _ = sync.handle(.pause)
            _ = sync.handle(.pause)
            _ = sync.handle(.play)
            _ = sync.handle(.play)
            check("rapid Pause then Play sends the last intent and suppresses duplicates",
                  coordinator.outbox == ["pause", "play"])
            coordinator.session.current.playback.seq += 1
            coordinator.session.current.playback.isPlaying = false
            _ = sync.handle(.toggle)
            check("a toggle after the first echo uses the latest outstanding intent",
                  coordinator.outbox == ["pause", "play", "pause"])
            sync.stop()
        }

        do {
            let (sync, _) = fixture()
            coordinator.session.current.playback.effectivePositionMs = 10_000
            _ = sync.handle(.pause)
            _ = sync.handle(.ended)
            check("end of track does not overtake an outstanding pause", coordinator.outbox == ["pause"])
            PartySocket.readyConnection = UUID()
            _ = sync.handle(.pause)
            check("an unconfirmed intent from the old socket cannot suppress the next command",
                  coordinator.outbox == ["pause", "pause"])
            sync.stop()
        }

        do {
            let (sync, _) = fixture()
            _ = sync.handle(.pause)
            PartySocket.nowMs = 3_100
            _ = sync.handle(.pause)
            check("an expired or rejected pause can be requested again on the same socket",
                  coordinator.outbox == ["pause", "pause"])
            coordinator.session.current.playback.track = PartyTrack(videoId: "other")
            _ = sync.handle(.pause)
            check("a pending pause for the previous track does not hide a new request",
                  coordinator.outbox == ["pause", "pause", "pause"])
            sync.stop()
        }

        do {
            let connecting = PartySocketActivity(nowMs: 0)
            connecting.received(type: "pong", at: 12_000)
            check("a pong alone cannot hide a missing welcome", connecting.hasTimedOut(at: 15_000))
            let live = PartySocketActivity(nowMs: 0)
            live.received(type: "welcome", at: 1_000)
            live.received(type: "state", at: 6_000)
            live.received(type: "pong", at: 11_000)
            check("steady server traffic leaves an idle party connected", !live.hasTimedOut(at: 25_999))
            live.received(type: nil, at: 25_999)
            check("a welcomed socket with no valid frames times out", live.hasTimedOut(at: 26_000))
            let replacement = PartySocketActivity(nowMs: 26_000)
            check("a replacement socket has its own welcome deadline", !replacement.hasTimedOut(at: 40_999))
        }

        do {
            let (sync, controller) = fixture(host: false)
            let track = controller.current!
            coordinator.membership = nil
            check("the old load stays silent as soon as the membership ends",
                  controller.partyLoadTarget?(track)?.isPlaying == false)
            sync.stop()
            check("leaving cancels the load owned by the departing room", controller.cancelledPartyLoads == 1)
        }

        do {
            let (sync, controller) = fixture(host: false)
            coordinator.membership = nil
            controller.partyLoadMembership = nil
            sync.stop()
            check("leaving cannot cancel an unrelated load selected after disconnect",
                  controller.cancelledPartyLoads == 0)
        }

        do {
            let (sync, controller) = fixture(host: false)
            controller.isPlaying = true
            controller.partyLoadMembership = nil
            coordinator.membership = PartyMembership()
            coordinator.session.current.isHost = true
            coordinator.session.current.playback = PartyPlayback(track: nil, queueIndex: -1, queueLength: 0, isPlaying: false)
            coordinator.session.current.queue = PartyQueue()
            sync.start()
            for _ in 0..<3 { await Task.yield() }
            check("switching rooms silences the previous room without sharing its audio to the new room",
                  !controller.isPlaying && coordinator.outbox.isEmpty)
            sync.stop()
        }

        do {
            let (sync, controller) = fixture(host: false)
            controller.loadingGeneration = nil
            controller.isPlaying = true
            coordinator.membership = nil
            sync.stop()
            check("leaving does not cancel audio already playing",
                  controller.isPlaying && controller.cancelledPartyLoads == 0)
        }

        do {
            let (sync, _) = fixture(host: false)
            coordinator.session.current.playback.effectivePositionMs = 10_000
            _ = sync.handle(.ended)
            check("an ended guest does not advance before host handoff", coordinator.outbox.isEmpty)
            coordinator.session.current.isHost = true
            sync.reconcile()
            sync.reconcile()
            check("the promoted host advances the already ended track exactly once",
                  coordinator.outbox == ["start:1:second"])
            sync.stop()
        }

        do {
            let (sync, _) = fixture()
            coordinator.session.current.playback.queueLength = 1
            coordinator.session.current.playback.effectivePositionMs = 10_000
            _ = sync.handle(.ended)
            check("finishing the last track stores its endpoint on the server", coordinator.outbox == ["pause:10000"])
            coordinator.session.current.playback.seq += 1
            coordinator.session.current.playback.positionMs = 10_000
            coordinator.session.current.playback.isPlaying = false
            _ = sync.handle(.play)
            check("play at the end of an empty tail restarts the shared track",
                  coordinator.outbox == ["pause:10000", "restart"])
            sync.stop()
        }

        do {
            let (sync, _) = fixture(host: false)
            coordinator.session.current.playback.isPlaying = false
            coordinator.session.current.playback.positionMs = 10_000
            _ = sync.handle(.play)
            check("play at the end advances to a newly available queued track", coordinator.outbox == ["next"])
            sync.stop()
        }

        func finishTail() -> PartySync {
            let (sync, _) = fixture()
            coordinator.session.current.playback.queueLength = 1
            coordinator.session.current.playback.effectivePositionMs = 10_000
            _ = sync.handle(.ended)
            return sync
        }
        func applyTailPause(hadSuccessor: Bool, hasQueue: Bool = true) {
            coordinator.session.current.playback.isPlaying = false
            coordinator.session.current.playback.positionMs = 10_000
            coordinator.session.current.playback.seq += 1
            coordinator.session.current.playback.queueSeq = 1
            coordinator.session.current.playback.queueLength = 2
            coordinator.session.current.pauseHadQueuedSuccessor = hadSuccessor
            if hasQueue {
                coordinator.session.current.queue = PartyQueue(seq: 1, items: [PartyTrack(videoId: "first"), PartyTrack(videoId: "guest")])
            }
        }
        do {
            let sync = finishTail()
            applyTailPause(hadSuccessor: true, hasQueue: false)
            sync.reconcile()
            check("the host waits for the queue that contains the guest addition", coordinator.outbox == ["pause:10000"])
            coordinator.session.current.queue = PartyQueue(seq: 1, items: [PartyTrack(videoId: "first"), PartyTrack(videoId: "guest")])
            sync.reconcile()
            sync.reconcile()
            check("a guest addition accepted before the terminal pause advances exactly once", coordinator.outbox == ["pause:10000", "start:1:guest"])
            sync.stop()
        }
        for reason in ["added after pause", "local pause", "remote pause", "seek", "new occurrence", "new socket"] {
            let sync = finishTail()
            applyTailPause(hadSuccessor: reason != "added after pause")
            switch reason {
            case "local pause": _ = sync.handle(.pause)
            case "remote pause": coordinator.session.current.playback.updatedBy = "guest"
            case "seek": coordinator.session.current.playback.positionMs = 4_000
            case "new occurrence": coordinator.session.current.playback.seq += 1
            case "new socket": PartySocket.readyConnection = UUID()
            default: break
            }
            sync.reconcile()
            check("a terminal pause stays paused on \(reason)", coordinator.outbox == ["pause:10000"])
            sync.stop()
        }
        for terminal in [false, true] {
            let actions = ["pause", "toggle", "previous", "next", "seek", "select", "queue row"] + (terminal ? ["play"] : [])
            for action in actions {
                let sync = terminal ? finishTail() : fixture().0
                if terminal { applyTailPause(hadSuccessor: true) }
                coordinator.session.current.playback.effectivePositionMs = 10_000
                if terminal { sync.reconcile() } else { _ = sync.handle(.ended) }
                switch action {
                case "play": _ = sync.handle(.play)
                case "pause": _ = sync.handle(.pause)
                case "toggle": _ = sync.handle(.toggle)
                case "previous": _ = sync.handle(.previous)
                case "next": _ = sync.handle(.next)
                case "seek": _ = sync.handle(.seek(3))
                case "select": _ = sync.handle(.select([QueueEntry(videoId: "chosen")], index: 0))
                default: _ = sync.playFromQueue(coordinator.session.current.queue, at: 0)
                }
                for _ in 0..<3 { await Task.yield() }
                let afterUserAction = coordinator.outbox
                // The replacement socket still sees the old occurrence before the user's command is applied.
                PartySocket.readyConnection = UUID()
                PartySocket.nowMs = 15_000
                _ = sync.handle(.ended)
                sync.reconcile()
                sync.reconcile()
                check("a manual \(action) prevents an old automatic retry after reconnect (paused: \(terminal))",
                      coordinator.outbox == afterUserAction)
                coordinator.session.current.playback.seq += 1
                coordinator.session.current.playback.isPlaying = true
                coordinator.session.current.playback.effectivePositionMs = 0
                sync.reconcile()
                coordinator.session.current.playback.effectivePositionMs = 10_000
                _ = sync.handle(.ended)
                check("the next occurrence of the same song advances normally after \(action) (paused: \(terminal))",
                      coordinator.outbox == afterUserAction + [terminal ? "start:1:guest" : "start:1:second"])
                sync.stop()
            }
        }
        do {
            let (sync, _) = fixture()
            coordinator.session.current.playback.effectivePositionMs = 10_000
            _ = sync.handle(.ended)
            _ = sync.handle(.play)  // The room is already playing, so no command was sent.
            coordinator.session.current.connection = .connecting
            PartySocket.readyConnection = nil
            _ = sync.handle(.pause)
            coordinator.session.current.connection = .live
            PartySocket.readyConnection = UUID()
            sync.reconcile()
            check("a no-op Play and an unavailable Pause leave normal end recovery intact",
                  coordinator.outbox == ["start:1:second", "start:1:second"])
            sync.stop()
        }
        for alreadyAdvanced in [false, true] {
            let sync = finishTail()
            applyTailPause(hadSuccessor: true)
            sync.reconcile()
            PartySocket.nowMs = 12_000
            sync.reconcile()
            check("the host refreshes an unanswered advance after a terminal pause", PartySocket.readyConnection == nil)
            PartySocket.readyConnection = UUID()
            coordinator.session.current.pauseHadQueuedSuccessor = false  // A welcome is only a baseline.
            if alreadyAdvanced {
                coordinator.session.current.playback = PartyPlayback(track: PartyTrack(videoId: "guest"), seq: 3, queueIndex: 1)
            }
            sync.reconcile()
            check("the host retries only an unapplied advance on its fresh snapshot (advanced: \(alreadyAdvanced))",
                  coordinator.outbox == (alreadyAdvanced ? ["pause:10000", "start:1:guest"] : ["pause:10000", "start:1:guest", "start:1:guest"]))
            sync.stop()
        }
        // The old socket may have handed its request to the server before the newer welcome;
        // the server can take its room lock and execute that request after the retry.
        for paused in [false, true] {
            let sync = paused ? finishTail() : fixture().0
            if paused { applyTailPause(hadSuccessor: true) }
            let tracks = ["first", "guest", "third"].map { PartyTrack(videoId: $0) }
            coordinator.session.current.queue.items = tracks
            coordinator.session.current.playback.queueLength = 3
            coordinator.session.current.playback.effectivePositionMs = 10_000
            if paused { sync.reconcile() } else { _ = sync.handle(.ended) }
            PartySocket.nowMs = 12_000
            sync.reconcile()
            PartySocket.readyConnection = UUID()
            sync.reconcile()
            let advances = coordinator.outbox.filter { $0 == "next" || $0.hasPrefix("start:") }
            for unordered in [advances, Array(advances.reversed())] {
                var serverIndex = 0
                for request in unordered {
                    if request == "next" { serverIndex += 1 }
                    else if request == "start:1:guest" { serverIndex = 1 }
                }
                check("delayed old and retried advances both land on the guest's slot (paused: \(paused))",
                      unordered.count == 2 && serverIndex == 1)
            }
            sync.stop()
        }
        for paused in [false, true] {
            let sync = paused ? finishTail() : fixture().0
            if paused { applyTailPause(hadSuccessor: true) }
            coordinator.session.current.playback.effectivePositionMs = 10_000
            if paused { sync.reconcile() } else { _ = sync.handle(.ended) }
            let firstWrite = coordinator.outbox
            PartySocket.nowMs = 12_000
            sync.reconcile()
            PartySocket.readyConnection = UUID()
            coordinator.session.current.queue.seq += 1
            coordinator.session.current.playback.queueSeq = coordinator.session.current.queue.seq
            coordinator.session.current.queue.items[1] = PartyTrack(videoId: "different")
            sync.reconcile()
            sync.reconcile()
            check("an ambiguous end command is never retargeted after a queue edit (paused: \(paused))",
                  coordinator.outbox == firstWrite)
            sync.stop()
        }
        for (sourceIndex, ids) in [(Int32(-1), ["queued"]), (0, ["first", "first", "last"])] {
            let (sync, _) = fixture()
            coordinator.session.current.queue.items = ids.map { PartyTrack(videoId: $0) }
            coordinator.session.current.playback.queueIndex = sourceIndex
            coordinator.session.current.playback.queueLength = Int32(ids.count)
            coordinator.session.current.playback.effectivePositionMs = 10_000
            _ = sync.handle(.ended)
            let next = Int(sourceIndex) + 1
            check("the host targets the exact occurrence following index \(sourceIndex)",
                  coordinator.outbox == ["start:\(next):\(ids[next])"])
            sync.stop()
        }
        for paused in [false, true] {
            let sync = paused ? finishTail() : fixture().0
            if paused { applyTailPause(hadSuccessor: true) }
            coordinator.session.current.playback.effectivePositionMs = 10_000
            if paused { sync.reconcile() } else { _ = sync.handle(.ended) }
            let target = coordinator.outbox.last
            PartySocket.nowMs = 12_000
            sync.reconcile()
            PartySocket.readyConnection = UUID()
            coordinator.session.current.queue.seq += 1
            coordinator.session.current.playback.queueSeq = coordinator.session.current.queue.seq
            coordinator.session.current.queue.items.append(PartyTrack(videoId: "later"))
            coordinator.session.current.playback.queueLength += 1
            sync.reconcile()
            check("a suffix-only edit still permits the identical absolute retry (paused: \(paused))",
                  coordinator.outbox.suffix(2).allSatisfy { $0 == target } && coordinator.outbox.count == (paused ? 3 : 2))
            sync.stop()
        }
        do {
            let sync = finishTail()
            PartySocket.nowMs = 12_000
            sync.reconcile()
            PartySocket.readyConnection = UUID()
            // The old, unscoped Pause has reached the server but hasn't taken its room lock.
            // The replacement welcome still shows A playing and a new B in the queue.
            coordinator.session.current.queue = PartyQueue(seq: 1, items: [PartyTrack(videoId: "first"), PartyTrack(videoId: "guest")])
            coordinator.session.current.playback.queueSeq = 1
            coordinator.session.current.playback.queueLength = 2
            sync.reconcile()
            sync.reconcile()
            check("a replacement does not start B ahead of a delayed terminal pause for A", coordinator.outbox == ["pause:10000"])
            applyTailPause(hadSuccessor: true)
            sync.reconcile()
            check("an old pause applied after welcome is acknowledged before B starts", coordinator.outbox == ["pause:10000", "start:1:guest"])
            sync.stop()
        }

        do {
            let (sync, controller) = fixture(host: false)
            controller.loadingGeneration = nil
            controller.isPlaying = true
            coordinator.switchingRooms = true
            coordinator.membership = nil
            sync.stop()
            check("switching rooms stops the old playback even before the new join responds", !controller.isPlaying)
            coordinator.switchingRooms = false
        }

        do {
            let (sync, controller) = fixture(host: false)
            controller.isPlaying = true
            controller.position = 6
            PartySocket.readyConnection = UUID()
            coordinator.session.current.clockSynced = false
            coordinator.session.current.playback.effectivePositionMs = 2_500
            PartyDriftJudge.ticks = 0
            sync.reconcile()
            sync.reconcile()
            check("static server snapshots are not used for drift seeking before the clock syncs",
                  PartyDriftJudge.ticks == 0 && controller.seeks.isEmpty)
            coordinator.session.current.clockSynced = true
            coordinator.session.current.playback.effectivePositionMs = 9_000
            sync.reconcile()
            sync.reconcile()
            check("the first synced tick on a new connection corrects drift once without reloading",
                  controller.seeks == [9] && controller.loads == ["first"])
            sync.stop()
        }

        do {
            let (sync, controller) = fixture(host: false)
            controller.isPlaying = true
            coordinator.session.current.playback.queueSeq = 3
            coordinator.session.current.queue = PartyQueue(
                seq: 3, items: [PartyTrack(videoId: "first"), PartyTrack(videoId: "next-song"), PartyTrack(videoId: "later")]
            )
            coordinator.session.current.playback.effectivePositionMs = 1_000
            sync.reconcile()
            check("a party does not warm an expiring URL far before the transition", controller.warmedPartyTracks.isEmpty)
            coordinator.session.current.playback.effectivePositionMs = 6_000
            sync.reconcile()
            sync.reconcile()
            for _ in 0..<3 { await Task.yield() }
            check("only the next shared track is warmed once and playback is unchanged",
                  controller.warmedPartyTracks == ["next-song"] && controller.loads == ["first"])
            coordinator.session.current.playback.queueSeq = 4
            coordinator.session.current.queue = PartyQueue(
                seq: 4, items: [PartyTrack(videoId: "first"), PartyTrack(videoId: "guest-next")]
            )
            sync.reconcile()
            for _ in 0..<3 { await Task.yield() }
            check("a guest play-next edit updates the next track being warmed",
                  controller.warmedPartyTracks == ["next-song", "guest-next"])
            sync.stop()
        }

        do {
            let (sync, controller) = fixture(host: false)
            controller.isPlaying = true
            controller.holdPartyWarmup = true
            let next = PartyTrack(videoId: "next-song")
            coordinator.session.current.queue = PartyQueue(seq: 3, items: [PartyTrack(videoId: "first"), next])
            coordinator.session.current.playback.queueSeq = 3
            coordinator.session.current.playback.effectivePositionMs = 6_000
            sync.reconcile()
            for _ in 0..<3 { await Task.yield() }
            coordinator.session.current.playback = PartyPlayback(track: next, seq: 2, queueSeq: 3, queueIndex: 1)
            sync.reconcile()
            sync.reconcile()
            for _ in 0..<3 { await Task.yield() }
            check("starting the next song preserves its matching in-flight URL lookup",
                  controller.warmedPartyTracks == ["next-song"] && controller.cancelledWarmups.isEmpty)
            sync.stop()
            for _ in 0..<3 { await Task.yield() }
            check("leaving cancels retained speculative URL work", controller.cancelledWarmups == ["next-song"])
        }

        if failed > 0 { exit(1) }
    }
}
