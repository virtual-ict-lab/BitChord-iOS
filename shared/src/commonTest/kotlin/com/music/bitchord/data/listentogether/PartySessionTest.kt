package com.music.bitchord.data.listentogether

import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertIs
import kotlin.test.assertNull
import kotlin.test.assertTrue

/**
 * Turning frames into state.
 *
 * No socket, no server, no timing: every rule is exercised by handing the session a
 * frame. That is the reason the frame handling is separated from the transport, and
 * it is the only reason the rules below could be checked at all.
 */
class PartySessionTest {

    private fun session() = PartySession().apply { begin("https://jam.example", "ABC123") }

    private fun state(seq: Long, queueSeq: Long = 0, isPlaying: Boolean = true) =
        PartyFrame.State(
            playback = PartyPlayback(seq = seq, queueSeq = queueSeq, isPlaying = isPlaying),
            serverMs = 1_000 + seq,
        )

    private fun member(id: String, host: Boolean = false, name: String = "") =
        PartyMember(memberId = id, displayName = name, isHost = host, connected = true)

    @Test
    fun `host and guest clocks agree through a pause a paused seek and a reordered resume`() {
        val host = session()
        val guest = session()
        // The same server time of 10,000 ms corresponds to different device uptimes.
        host.recordPong(995, 10_000, 1_005)
        guest.recordPong(79_995, 10_000, 80_005)

        fun frame(seq: Long, playing: Boolean, position: Long, anchor: Long) =
            requireNotNull(PartyFrameCodec.decode(
                """{"type":"state","serverMs":$anchor,"playback":{"seq":$seq,"track":{"videoId":"song"},"isPlaying":$playing,"positionMs":$position,"anchorMs":$anchor}}"""
            ))

        fun assertPositions(serverMs: Long, expected: Long) {
            assertEquals(expected, host.correctedPosition(host.current.playback, serverMs - 9_000))
            assertEquals(expected, guest.correctedPosition(guest.current.playback, serverMs + 70_000))
        }

        val start = frame(1, true, 0, 10_000)
        val pause = frame(2, false, 2_000, 12_000)
        val seek = frame(3, false, 30_000, 15_000)
        val resume = frame(4, true, 30_000, 20_000)
        host.apply(start)
        guest.apply(start)
        assertPositions(11_500, 1_500)
        host.apply(pause)
        guest.apply(pause)
        guest.apply(start)
        assertPositions(14_000, 2_000)
        guest.socketDisconnected()
        assertPositions(14_500, 2_000)
        guest.recordPong(84_995, 15_000, 85_005)
        host.apply(seek)
        guest.apply(seek)
        assertPositions(18_000, 30_000)
        host.apply(resume)
        guest.apply(resume)
        guest.apply(seek)
        assertPositions(19_900, 30_000)
        assertPositions(21_500, 31_500)
    }

    // ---- The gate ----------------------------------------------------------

    @Test
    fun `a newer state is applied`() {
        val s = session()
        assertEquals(PartySession.Applied.Playback, s.apply(state(seq = 1)))
        assertEquals(1L, s.current.playback.seq)
    }

    @Test
    fun `an equal state is not applied`() {
        // The rule the whole sync rests on. The server re-sends the same state on
        // every heartbeat; an equal frame is not new information, and treating it as
        // one resets the playhead to a position captured when the frame was *first*
        // sent — a drift of one heartbeat per heartbeat.
        val s = session()
        s.apply(state(seq = 5))
        assertEquals(PartySession.Applied.Nothing, s.apply(state(seq = 5)))
    }

    @Test
    fun `an older state is not applied`() {
        // Two people hitting pause at the same moment must settle, not oscillate.
        val s = session()
        s.apply(state(seq = 9))
        assertEquals(PartySession.Applied.Nothing, s.apply(state(seq = 4)))
        assertEquals(9L, s.current.playback.seq)
    }

    @Test
    fun `a delayed heartbeat cannot move a guest added track back to the previous queue slot`() {
        val s = session()
        val guestTrack = PartyTrack(videoId = "guest")
        val current = PartyPlayback(seq = 9, queueSeq = 7, queueIndex = 2, queueLength = 3, track = guestTrack)
        s.apply(PartyFrame.State(playback = current, serverMs = 1100))
        s.apply(PartyFrame.State(playback = current.copy(seq = 8, queueIndex = 1), serverMs = 1000))
        assertEquals(current, s.current.playback)
        s.apply(PartyFrame.State(
            playback = current.copy(queueSeq = 6, queueLength = 2),
            serverMs = 1050,
        ))
        assertEquals(current, s.current.playback)
    }

    @Test
    fun `an older queue cannot replace the newest shared queue`() {
        val s = session()
        val current = PartyQueue(seq = 7, index = 1, items = listOf(PartyTrack(videoId = "guest")))
        s.apply(PartyFrame.Queue(current))
        s.apply(PartyFrame.Queue(PartyQueue(seq = 6)))
        assertEquals(current, s.current.queue)
    }

    @Test
    fun `an unsynced late join can use the latest effective position without changing the anchor`() {
        val s = session()
        val playback = PartyPlayback(seq = 3, isPlaying = true, positionMs = 5_000, anchorMs = 100, effectivePositionMs = 5_900)
        s.apply(PartyFrame.State(playback = playback, serverMs = 1_000))
        s.apply(PartyFrame.State(playback = playback.copy(effectivePositionMs = 6_900), serverMs = 2_000))
        s.apply(PartyFrame.State(playback = playback, serverMs = 1_000))
        assertEquals(6_900L, s.current.playback.effectivePositionMs)
        assertEquals(5_000L, s.current.playback.positionMs)
        assertEquals(100L, s.current.playback.anchorMs)
    }

    @Test
    fun `a first state always applies`() {
        val s = session()
        assertEquals(PartySession.Applied.Playback, s.apply(state(seq = 0)))
    }

    // ---- The queue, and not too often --------------------------------------

    @Test
    fun queueRefetchRemainsPendingUntilItIsSent() {
        val s = session()
        assertEquals(PartySession.Applied.Queue, s.apply(state(seq = 1, queueSeq = 7).copy(serverMs = 100)))
        // The socket was unable to send on the first state frame.
        assertEquals(PartySession.Applied.Queue, s.apply(state(seq = 1, queueSeq = 7).copy(serverMs = 200)))
        assertTrue(s.current.needsQueueRefetch)

        s.queueRefetchSent()
        assertEquals(PartySession.Applied.Nothing, s.apply(state(seq = 1, queueSeq = 7).copy(serverMs = 300)))
        assertFalse(s.current.needsQueueRefetch)
    }

    @Test
    fun `a stale queue asks to be refetched`() {
        val s = session()
        assertEquals(PartySession.Applied.Queue, s.apply(state(seq = 1, queueSeq = 7)))
        assertTrue(s.current.needsQueueRefetch)
    }

    @Test
    fun `queue refetch waits for a current snapshot before sending again`() {
        val s = session()
        assertEquals(PartySession.Applied.Queue, s.apply(state(seq = 1, queueSeq = 7)))
        s.queueRefetchSent()
        s.apply(PartyFrame.Queue(PartyQueue(seq = 6)))
        assertEquals(PartySession.Applied.Playback, s.apply(state(seq = 2, queueSeq = 7)))
        assertFalse(s.current.needsQueueRefetch)

        // Retry if the first request was lost, then stop once the current queue arrives.
        assertEquals(PartySession.Applied.Queue, s.apply(state(seq = 2, queueSeq = 7).copy(serverMs = 7_000)))
        s.queueRefetchSent()
        s.apply(PartyFrame.Queue(PartyQueue(seq = 7)))
        assertEquals(PartySession.Applied.Playback, s.apply(state(seq = 3, queueSeq = 7)))
        assertFalse(s.current.needsQueueRefetch)
    }

    @Test
    fun `a queue frame clears the request`() {
        val s = session()
        s.apply(state(seq = 1, queueSeq = 7))
        s.apply(PartyFrame.Queue(PartyQueue(seq = 7, index = 0)))
        assertFalse(s.current.needsQueueRefetch)
    }

    @Test
    fun `a state whose queue is current does not ask for a refetch`() {
        val s = session()
        s.apply(PartyFrame.Queue(PartyQueue(seq = 7, index = 0)))
        assertEquals(PartySession.Applied.Playback, s.apply(state(seq = 1, queueSeq = 7)))
        assertFalse(s.current.needsQueueRefetch)
    }

    @Test
    fun `a welcome means the held queue is current`() {
        // It carries a full snapshot, so a first state frame must not trigger a
        // redundant refetch.
        val s = session()
        s.apply(PartyFrame.Welcome(
            you = member("m1", host = true),
            party = PartySnapshot(code = "ABC123", queue = PartyQueue(seq = 4)),
        ))
        assertEquals(PartySession.Applied.Playback, s.apply(state(seq = 1, queueSeq = 4)))
    }

    // ---- Membership --------------------------------------------------------

    @Test
    fun `members arrive in their own frame`() {
        // Membership changes on its own schedule — somebody's phone locking is not a
        // playback event — and folding it into the heartbeat would put a list of
        // people on every device's metered connection every few seconds.
        val s = session()
        s.apply(PartyFrame.Members(listOf(member("m1", host = true), member("m2")), maxMembers = 3))
        assertEquals(2, s.current.members.size)
        assertEquals(3, s.current.maxMembers)
        assertEquals("m1", s.current.host?.memberId)
    }

    @Test
    fun `host handoff updates this devices permissions before reconnecting`() {
        val s = session()
        val formerHost = member("old", host = true)
        val local = member("local")
        val playback = PartyPlayback(seq = 6, isPlaying = true)
        s.apply(PartyFrame.Welcome(
            local,
            PartySnapshot(members = listOf(formerHost, local), hostOnlyControl = true, playback = playback),
            serverMs = 10,
        ))
        assertFalse(s.current.isHost)
        assertFalse(s.current.canControl)

        val newHost = local.copy(isHost = true)
        s.apply(PartyFrame.Members(listOf(newHost), hostOnlyControl = true, serverMs = 20))
        assertEquals(newHost, s.current.you)
        assertTrue(s.current.isHost)
        assertTrue(s.current.canControl)
        assertEquals(playback, s.current.playback)

        assertEquals(PartySession.Applied.Nothing, s.apply(
            PartyFrame.Members(listOf(formerHost, local), hostOnlyControl = false, serverMs = 15),
        ))
        assertTrue(s.current.isHost)
        assertTrue(s.current.hostOnlyControl)
        assertEquals("local", s.current.host?.memberId)
        // A missing timestamp on an older broadcast must not restore old roles.
        assertEquals(PartySession.Applied.Nothing, s.apply(PartyFrame.Members(listOf(formerHost, local))))
        assertTrue(s.current.isHost)
        assertTrue(s.current.hostOnlyControl)
    }

    @Test
    fun controlPermissionsFollowTheLiveRosterEvenInAnUnlockedRoom() {
        val s = session()
        val me = member("me", host = true)
        val other = member("other")
        val admin = listOf(PartyOutgoingCodec.kick("other"), PartyOutgoingCodec.setMaxMembers(4),
            PartyOutgoingCodec.setHostOnlyControl(true))
        s.apply(PartyFrame.Welcome(me, PartySnapshot(members = listOf(me, other)), serverMs = 10))
        assertTrue(admin.all(s.current::canSend))
        s.socketDisconnected()
        assertFalse(s.current.canSend(PartyOutgoingCodec.play()))
        assertTrue(admin.none(s.current::canSend))
        val guest = me.copy(isHost = false)
        val host = other.copy(isHost = true)
        s.apply(PartyFrame.Welcome(guest, PartySnapshot(members = listOf(guest, host)), serverMs = 20))
        assertTrue(s.current.canSend(PartyOutgoingCodec.play()))
        assertTrue(s.current.canSend(PartyOutgoingCodec.setAutoplay(false)))
        assertTrue(admin.none(s.current::canSend))
        s.apply(PartyFrame.Members(listOf(host), serverMs = 30))
        assertFalse(s.current.canControl)
        assertFalse(s.current.canSend(PartyOutgoingCodec.play()))
        s.apply(PartyFrame.Members(listOf(me, other), serverMs = 40))
        assertTrue(admin.all(s.current::canSend))
        s.apply(PartyFrame.Members(emptyList(), serverMs = 45))
        assertFalse(s.current.canControl)
        assertTrue(admin.none(s.current::canSend))
        s.apply(PartyFrame.Members(listOf(host), serverMs = 50))
        assertFalse(s.current.isHost)
        assertTrue(admin.none(s.current::canSend))
    }

    @Test
    fun `the host only setting comes from the server`() {
        // A device that disagrees with the server about this is a device whose
        // controls appear to work and do nothing.
        val s = session()
        s.apply(PartyFrame.Welcome(member("m1"), PartySnapshot(hostOnlyControl = true)))
        assertFalse(s.current.canControl)

        s.apply(PartyFrame.Welcome(member("m1", host = true), PartySnapshot(hostOnlyControl = true)))
        assertTrue(s.current.canControl)
    }

    @Test
    fun `room is counted over members and not over connected members`() {
        // Somebody whose socket dropped is still holding their slot, and letting a
        // sixth person in would push somebody out of a party they never left.
        val s = session()
        val dropped = PartyMember(memberId = "m2", connected = false)
        s.apply(PartyFrame.Members(listOf(member("m1"), member("m2"), member("m3"), dropped, member("m5")), maxMembers = 5))
        assertTrue(s.current.isFull)
        assertFalse(s.current.hasRoom)
    }

    @Test
    fun `a socket drop keeps membership and a fresh welcome restores live playback`() {
        val s = session()
        val host = member("m1", host = true)
        s.apply(PartyFrame.Welcome(host, PartySnapshot(playback = PartyPlayback(seq = 4, isPlaying = true))))
        s.recordPong(sentAtLocalMs = 100, serverMs = 150, receivedAtLocalMs = 200)
        assertTrue(s.current.clockSynced)

        s.socketDisconnected()

        assertEquals(PartyConnection.CONNECTING, s.current.connection)
        assertTrue(s.current.inParty)
        assertTrue(s.current.canControl)
        assertEquals(4L, s.current.playback.seq)
        assertFalse(s.current.clockSynced)

        val paused = PartyPlayback(seq = 6, positionMs = 8_000, isPlaying = false)
        s.apply(PartyFrame.Welcome(host, PartySnapshot(playback = paused)))
        assertEquals(PartyConnection.LIVE, s.current.connection)
        assertEquals(paused, s.current.playback)
    }

    // ---- Leaving -----------------------------------------------------------

    @Test
    fun `a bye ends the session and keeps the reason`() {
        // A decision, not a disconnection — so the screen can say what happened
        // instead of showing a generic failure.
        val s = session()
        assertEquals(PartySession.Applied.Left, s.apply(PartyFrame.Bye(reason = "kicked")))
        assertFalse(s.current.inParty)
        assertEquals("left", s.current.error?.code)
        assertEquals("kicked", s.current.error?.message)
    }

    @Test
    fun aTerminalByeDiscardsRoomDataAndTheNextRoomMeasuresItsOwnClock() {
        val s = session()
        s.apply(PartyFrame.Welcome(member("a", host = true), PartySnapshot(members = listOf(member("a")))))
        s.apply(PartyFrame.Activity(action = "next", by = "a"))
        s.recordPong(100, 5_000, 110)
        s.apply(PartyFrame.Bye(reason = "ended"))
        assertEquals(PartyState(error = PartyError("left", "ended")), s.current)
        assertEquals("", s.code)
        assertEquals("", s.serverBase)
        assertFalse(s.serverClock().synced)
        s.begin("https://new.example", "XYZ123")
        s.recordPong(200, 10_000, 250)
        assertEquals(9_775L, s.serverClock().offsetMs)
    }

    @Test
    fun aFutureEchoCannotWinTheClockWindow() {
        val s = session()
        s.recordPong(50, 9_000, 30)
        assertFalse(s.current.clockSynced)
        s.recordPong(100, 5_000, 110)
        s.recordPong(200, 12_000, 160)
        assertEquals(4_895L, s.serverClock().offsetMs)
    }

    @Test
    fun aBadAnchorFallsBackToTheAdvertisedPositionWithinPlayerBounds() {
        val s = session()
        val playing = PartyPlayback(isPlaying = true, effectivePositionMs = 5_000)
        s.recordPong(0, 1_800_000_000_000L, 0)
        assertEquals(5_000L, s.correctedPosition(playing, localNowMs = 100))
        s.begin("https://new.example", "XYZ123")
        s.recordPong(0, 3_000_000_000_000L, 0)
        assertEquals(5_000L, s.correctedPosition(playing.copy(anchorMs = 100), localNowMs = 100))
    }

    @Test
    fun delayedHeartbeatCannotUndoAutoplayAndPongsCannotBlockFreshState() {
        val s = session()
        val current = PartyPlayback(seq = 4, queueSeq = 3, autoplayEnabled = true)
        s.apply(PartyFrame.State(current, serverMs = 2_000))
        s.apply(PartyFrame.Pong(clientMs = 50, serverMs = 3_000))
        s.apply(PartyFrame.State(current.copy(autoplayEnabled = false)))
        assertTrue(s.current.playback.autoplayEnabled)
        s.apply(PartyFrame.State(current.copy(autoplayEnabled = false), serverMs = 1_000))
        assertTrue(s.current.playback.autoplayEnabled)
        s.apply(PartyFrame.State(current.copy(autoplayEnabled = false), serverMs = 2_500))
        assertFalse(s.current.playback.autoplayEnabled)
    }

    @Test
    fun retryingAQueueAfterAnUnrelatedPongUsesThePlaybackTimestamp() {
        val s = session()
        val current = PartyPlayback(seq = 4, queueSeq = 3)
        s.apply(PartyFrame.State(current, serverMs = 1_000))
        s.apply(PartyFrame.Pong(clientMs = 50, serverMs = 3_000))
        s.queueRefetchSent()
        assertEquals(PartySession.Applied.Queue, s.apply(PartyFrame.State(current, serverMs = 6_000)))
    }

    @Test
    fun `a refusal is recorded without ending the session`() {
        val s = session()
        s.apply(PartyFrame.Failure(error = "host_only", message = "Only the host can do that."))
        assertTrue(s.current.inParty)
        assertEquals("host_only", s.current.error?.code)
    }

    @Test
    fun `a later good frame clears a refusal`() {
        val s = session()
        s.apply(PartyFrame.Failure("host_only", "no"))
        s.apply(PartyFrame.State(PartyPlayback(seq = 1)))
        assertNull(s.current.error)
    }

    @Test
    fun `an activity frame is kept for display and does not disturb the rest`() {
        val s = session()
        s.apply(state(seq = 3))
        s.apply(PartyFrame.Activity(action = "setTrack", by = "Ada", detail = "Changed the song", atMs = 500))
        assertEquals(3L, s.current.playback.seq)
        assertEquals("Ada", s.current.activity?.by)
    }

    @Test
    fun `a pong records the server clock without touching playback`() {
        val s = session()
        s.apply(state(seq = 3, isPlaying = true))
        s.apply(PartyFrame.Pong(clientMs = 1, serverMs = 9_999))
        assertEquals(9_999L, s.current.lastServerMs)
        assertTrue(s.current.playback.isPlaying)
    }

    // ---- Starting and stopping --------------------------------------------

    @Test
    fun `a refusal is answered by the party's next word and not only by a change`() {
        // The bug this pins: the `seq` gate exists so a repeated heartbeat cannot
        // rewind the playhead, and gating the refusal on it as well meant that tapping
        // next at the end of a queue left "Already at the end of the queue" on screen
        // until the music happened to move — which, at the end of a queue, is never.
        val s = session()
        s.apply(state(seq = 7))
        s.apply(PartyFrame.Failure(error = "end_of_queue", message = "Already at the end of the queue."))
        assertEquals("end_of_queue", s.current.error?.code)

        // The same `seq`, which is the heartbeat re-sending what we already have.
        assertEquals(PartySession.Applied.Nothing, s.apply(state(seq = 7)))
        assertNull(s.current.error)
    }

    @Test
    fun `a repeated heartbeat with nothing to clear changes nothing`() {
        val s = session()
        s.apply(state(seq = 3))
        val before = s.current
        s.apply(state(seq = 3))
        assertEquals(before, s.current)
    }

    @Test
    fun `a setting the server does not version with seq still lands`() {
        // The bug this pins, found against the live server: `SetAutoplay` on the Go
        // side increments neither `seq` nor `queueSeq`, so the state frame carrying it
        // has the *same* seq as the one already held. Gating the whole struct on seq
        // dropped it, and a host who switched AutoPlay off watched every other device
        // go on showing it on until the song changed.
        val s = session()
        s.apply(PartyFrame.State(playback = PartyPlayback(seq = 4, isPlaying = true, autoplayEnabled = true), serverMs = 1_000))
        assertTrue(s.current.playback.autoplayEnabled)
        s.apply(
            PartyFrame.State(
                playback = PartyPlayback(seq = 4, isPlaying = true, autoplayEnabled = false),
                serverMs = 2_000,
            ),
        )
        assertFalse(s.current.playback.autoplayEnabled)
    }

    @Test
    fun `queue counters move without moving the playhead`() {
        // `touchQueue` bumps `queueSeq` and not `seq`, so a queue growing is the same
        // situation: same playhead version, different queue.
        val s = session()
        s.apply(state(seq = 4, queueSeq = 0))
        assertEquals(0, s.current.playback.queueLength)
        s.apply(
            PartyFrame.State(
                playback = PartyPlayback(seq = 4, isPlaying = true, queueSeq = 2, queueLength = 2),
                serverMs = 2_000,
            ),
        )
        assertEquals(2, s.current.playback.queueLength)
        assertEquals(2L, s.current.playback.queueSeq)
    }

    @Test
    fun `the activity log is kept and not just the latest`() {
        // Upstream keeps a hundred and the screen shows them. A single latest value
        // cannot be looked back over, which is the entire reason the log is a log.
        val s = session()
        s.apply(PartyFrame.Activity(action = "play", by = "Sam", atMs = 1_000, serverMs = 1_000))
        s.apply(PartyFrame.Activity(action = "pause", by = "Alex", atMs = 2_000, serverMs = 2_000))
        assertEquals(2, s.current.activities.size)
        // Newest first, because that is the order anybody reads it in.
        assertEquals("pause", s.current.activities.first().action)
        assertEquals("pause", s.current.activity?.action)
    }

    @Test
    fun laterQueueEditsDoNotChangeTheQueueObservedAtPause() {
        for (lengthAtPause in listOf(1, 2)) {
            val s = session()
            s.apply(state(seq = 1))
            val paused = PartyPlayback(seq = 2, queueIndex = 0, queueLength = lengthAtPause, isPlaying = false)
            s.apply(PartyFrame.State(paused, serverMs = 1_000))
            s.apply(PartyFrame.State(paused.copy(queueLength = 2, queueSeq = 2), serverMs = 2_000))
            assertEquals(lengthAtPause == 2, s.current.pauseHadQueuedSuccessor)
            s.apply(PartyFrame.State(paused.copy(seq = 3, isPlaying = true), serverMs = 3_000))
            assertFalse(s.current.pauseHadQueuedSuccessor)
        }
    }

    @Test
    fun `the activity log is bounded`() {
        val s = session()
        repeat(PartySession.ACTIVITY_LIMIT + 25) { index ->
            s.apply(PartyFrame.Activity(action = "seek", by = "Sam", atMs = index.toLong(), serverMs = 0))
        }
        assertEquals(PartySession.ACTIVITY_LIMIT, s.current.activities.size)
    }

    @Test
    fun `a replayed activity is not logged twice`() {
        // A reconnect re-broadcasts what the socket missed on the way up, and a log
        // that repeats itself after every tunnel is worse than a short one.
        val s = session()
        val frame = PartyFrame.Activity(action = "next", by = "Sam", atMs = 5_000, detail = "Skipped ahead")
        s.apply(frame)
        s.apply(frame)
        assertEquals(1, s.current.activities.size)
    }

    @Test
    fun `a stale queue is noticed from a repeated heartbeat and not only a new song`() {
        // The queue frame is the server's own answer and normally arrives; asking again
        // off the state frame is what covers the case where it did not.
        val s = session()
        s.apply(state(seq = 4, queueSeq = 0))
        val applied = s.apply(
            PartyFrame.State(
                playback = PartyPlayback(seq = 4, isPlaying = true, queueSeq = 5),
                serverMs = 2_000,
            ),
        )
        assertEquals(PartySession.Applied.Queue, applied)
        assertTrue(s.current.needsQueueRefetch)
    }

    @Test
    fun `a repeated heartbeat does not rewind the playhead but does not lose the rest`() {
        // Both halves of the rule at once, because they are the same decision.
        val s = session()
        s.apply(PartyFrame.State(playback = PartyPlayback(seq = 9, positionMs = 5_000, isPlaying = true), serverMs = 1_000))
        s.apply(
            PartyFrame.State(
                playback = PartyPlayback(
                    seq = 9, positionMs = 5_000, isPlaying = true,
                    autoplayEnabled = false, queueLength = 3, queueIndex = 1,
                ),
                serverMs = 6_000,
            ),
        )
        assertEquals(5_000L, s.current.playback.positionMs)
        assertFalse(s.current.playback.autoplayEnabled)
        assertEquals(3, s.current.playback.queueLength)
    }

    @Test
    fun `a paused heartbeat cannot move the fallback position`() {
        val s = session()
        s.apply(PartyFrame.State(playback = PartyPlayback(seq = 9, positionMs = 5_000, effectivePositionMs = 5_000), serverMs = 1_000))
        s.apply(
            PartyFrame.State(
                playback = PartyPlayback(seq = 9, positionMs = 5_000, effectivePositionMs = 99_000),
                serverMs = 6_000,
            ),
        )
        assertEquals(5_000L, s.current.playback.effectivePositionMs)
    }

    @Test
    fun `beginning a session starts empty and in the party`() {
        val s = PartySession()
        assertFalse(s.current.inParty)
        s.begin("https://jam.example", "ABC123")
        assertTrue(s.current.inParty)
        assertEquals("ABC123", s.code)
        assertEquals("https://jam.example", s.serverBase)
    }

    @Test
    fun `resetting clears everything including the bound server`() {
        val s = session()
        s.apply(state(seq = 3))
        s.reset()
        assertFalse(s.current.inParty)
        assertEquals(0L, s.current.playback.seq)
        assertEquals("", s.serverBase)
    }

    @Test
    fun `the bound server has no public setter`() {
        // Idle health checks must never be able to move a live session to a different
        // server, and the reason they cannot is that there is nothing to call:
        // `begin` sets it and `reset` clears it, and nothing in between writes it.
        val s = session()
        assertEquals("https://jam.example", s.serverBase)
        s.apply(state(seq = 1))
        s.apply(PartyFrame.Members(listOf(member("m1", host = true))))
        assertEquals("https://jam.example", s.serverBase)
        s.reset()
        assertEquals("", s.serverBase)
    }

    @Test
    fun `a new party rebinds the server`() {
        // Leaving and joining somewhere else is legitimate; what must not happen is
        // the server moving *under* a live session.
        val s = session()
        s.reset()
        s.begin("https://other.example", "XYZ789")
        assertEquals("https://other.example", s.serverBase)
        assertEquals("XYZ789", s.code)
    }

    // ---- Names -------------------------------------------------------------

    @Test
    fun `a member with no name falls back to a shortened id`() {
        // A nameless member renders as a blank row, and a blank row in a list of
        // people reads as a bug rather than as somebody who has not set a name.
        assertEquals("ABC123", PartyMember(memberId = "abc123def456").name)
    }

    @Test
    fun `a member with a name uses it`() {
        assertEquals("Ada", PartyMember(memberId = "abc123", displayName = "Ada").name)
    }
}
