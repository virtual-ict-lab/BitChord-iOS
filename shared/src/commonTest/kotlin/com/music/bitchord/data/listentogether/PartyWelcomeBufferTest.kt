package com.music.bitchord.data.listentogether

import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertIs
import kotlin.test.assertNull
import kotlin.test.assertTrue

class PartyWelcomeBufferTest {
    private val welcome = """{"type":"welcome","serverMs":1000,"you":{"memberId":"me"},"party":{
        "playback":{"seq":11,"queueSeq":7,"queueLength":1,"queueIndex":0},
        "queue":{"seq":7,"items":[{"videoId":"old"}]},"members":[{"memberId":"me"}]}}"""
    private val queue = """{"type":"queue","serverMs":1101,"queue":{"seq":8,"index":1,
        "items":[{"videoId":"old"},{"videoId":"guest"}]}}"""
    private fun state(seq: Int, queueSeq: Int, video: String, playing: Boolean, position: Int, at: Int) =
        """{"type":"state","serverMs":$at,"playback":{"seq":$seq,"queueSeq":$queueSeq,"queueIndex":1,
            "track":{"videoId":"$video"},"isPlaying":$playing,"positionMs":$position,"effectivePositionMs":$position,
            "anchorMs":900,"queueLength":2,"updatedAtMs":$at}}"""

    private fun join(vararg early: String): PartyState {
        val buffer = PartyWelcomeBuffer()
        early.forEach(buffer::collect)
        val frame = assertIs<PartyFrame.Welcome>(PartyFrameCodec.decode(buffer.welcome(welcome)!!))
        val session = PartySession()
        session.begin("https://party.example", "ROOM")
        session.apply(frame)
        return session.current
    }

    @Test fun newerGuestSelectionAndSeekAreInTheFirstLiveSnapshot() {
        val playing = state(12, 8, "guest", true, 3_000, 1101)
        val paused = state(13, 8, "guest", false, 19_000, 1103)
        for (early in listOf(listOf(queue, playing, paused), listOf(paused, queue, playing))) {
            val live = join(*early.toTypedArray())
            assertEquals("guest", live.playback.track?.videoId)
            assertEquals(19_000L, live.playback.positionMs)
            assertFalse(live.playback.isPlaying)
            assertEquals(1, live.playback.queueIndex)
            assertEquals(listOf("old", "guest"), live.queue.items.map { it.videoId })
            assertFalse(live.needsQueueRefetch)
        }
    }

    @Test fun aStaleBroadcastCannotRollbackWelcomeAndMissingQueueRequestsARefresh() {
        val live = join(state(10, 6, "old", true, 12_000, 900),
            """{"type":"queue","queue":{"seq":6}}""")
        assertNull(live.playback.track)
        assertEquals(7L, live.queue.seq)
        val missing = join(state(12, 8, "guest", true, 3_000, 1101))
        assertEquals(7L, missing.queue.seq)
        assertTrue(missing.needsQueueRefetch)
    }

    @Test fun aNewerQueueEditAtTheSameTransportRevisionKeepsTheWelcomePlayhead() {
        val edited = join(queue, state(11, 8, "guest", true, 100, 1102))
        assertNull(edited.playback.track)
        assertFalse(edited.playback.isPlaying)
        assertEquals(0L, edited.playback.positionMs)
        assertEquals(8L, edited.playback.queueSeq)
        assertFalse(edited.needsQueueRefetch)
    }

    @Test fun aNewerMembersFrameRestoresControlPermissions() {
        val live = join("""{"type":"members","serverMs":1104,"hostOnlyControl":true,
            "members":[{"memberId":"me","isHost":true}]}""")
        assertTrue(live.isHost)
        assertTrue(live.hostOnlyControl)
    }

    @Test fun earlyAutoplayAndHostUpdatesKeepIndependentTimestamps() {
        fun open(playbackAt: Int, membersAt: Int): PartySession {
            val buffer = PartyWelcomeBuffer()
            buffer.collect("""{"type":"state","serverMs":$playbackAt,"playback":{
                "seq":11,"queueSeq":7,"autoplayEnabled":true}}""")
            buffer.collect("""{"type":"members","serverMs":$membersAt,"hostOnlyControl":true,
                "members":[{"memberId":"me","isHost":true}]}""")
            return PartySession().apply {
                begin("https://party.example", "ABC123")
                apply(assertIs<PartyFrame.Welcome>(PartyFrameCodec.decode(buffer.welcome(welcome)!!)))
            }
        }
        for (playbackFirst in listOf(true, false)) {
            val session = if (playbackFirst) open(1100, 1300) else open(1300, 1100)
            assertTrue(session.current.isHost)
            assertTrue(session.current.playback.autoplayEnabled)
            session.apply(PartyFrame.State(session.current.playback.copy(autoplayEnabled = false), serverMs = 1200))
            session.apply(PartyFrame.Members(listOf(PartyMember("me")), hostOnlyControl = true, serverMs = 1200))
            assertEquals(!playbackFirst, session.current.playback.autoplayEnabled)
            assertEquals(playbackFirst, session.current.isHost)
        }
    }

    @Test fun aNewConnectionDoesNotInheritBufferedDataOrAcceptAMalformedWelcome() {
        val old = PartyWelcomeBuffer()
        old.collect(queue)
        assertNull(old.welcome("""{"type":"welcome"}"""))
        val fresh = PartyWelcomeBuffer()
        assertEquals(welcome, fresh.welcome(welcome))
        assertEquals(8L, assertIs<PartyFrame.Welcome>(PartyFrameCodec.decode(old.welcome(welcome)!!)).party.queue.seq)
    }

    @Test fun aNewerRemovalCannotRestoreTheOldRoleWhenWelcomeArrives() {
        val buffer = PartyWelcomeBuffer()
        buffer.collect("""{"type":"members","serverMs":1200,"members":[]}""")
        assertNull(buffer.welcome(welcome))
        buffer.collect("""{"type":"members","serverMs":1300,"members":[{"memberId":"me"}]}""")
        assertIs<PartyFrame.Welcome>(PartyFrameCodec.decode(buffer.welcome(welcome)!!))
    }
}
