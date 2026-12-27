package com.music.bitchord.playback

import com.music.bitchord.data.model.Song
import kotlin.test.Test
import kotlin.test.assertEquals

class QueueShuffleTest {
    @Test fun manualAndAutoplayDuplicatesRestoreIndependently() {
        val manual = Song("same", "fixture", "")
        val next = Song("next", "other", "")
        val automatic = manual.copy(fromAutoplay = true)
        val original = listOf(manual, next, automatic)
        val shuffled = listOf(automatic, next, manual)
        QueueShuffle.shuffleQueue(original, -1)
        assertEquals(original, QueueShuffle.restoreQueue(shuffled, -1))
        QueueShuffle.shuffleQueue(original, -1)
        assertEquals(listOf(automatic, manual, next), QueueShuffle.restoreQueue(shuffled, 0))
    }

    @Test fun restoringKeepsDuplicateRowsAndNewAdditions() {
        val played = Song("same", "first", "", setVideoId = "row1")
        val b = Song("b", "second", "")
        val replay = played.copy(setVideoId = "row2", fromAutoplay = true)
        val added = Song("new", "new", "")
        QueueShuffle.shuffleQueue(listOf(played, b, replay), 0)
        val restored = QueueShuffle.restoreQueue(listOf(played, replay, added, b), 0)
        assertEquals(listOf(played, b, replay, added), restored)
    }

    @Test fun stalePositionsDoNotIndexOutsideTheQueue() {
        val row = listOf(Song("one", "", ""))
        assertEquals(emptyList(), QueueShuffle.isShuffledStart(emptyList(), 0))
        assertEquals(row, QueueShuffle.isShuffledStart(row, 1))
        assertEquals(row, QueueShuffle.shuffleQueue(row, -2))
        assertEquals(emptyList(), QueueShuffle.moves(listOf("one"), -1, listOf("one")))
    }
}
