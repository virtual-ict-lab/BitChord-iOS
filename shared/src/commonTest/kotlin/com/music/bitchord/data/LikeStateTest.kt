package com.music.bitchord.data

import com.music.bitchord.data.model.LikeStatus
import kotlin.test.Test
import kotlin.test.assertEquals

class LikeStateTest {
    @Test fun writeDuringLibrarySeedPreservesBothRatings() {
        val ids = setOf("library")
        val concurrentSeed = object : Set<String> by ids {
            var didWrite = false
            override fun iterator(): Iterator<String> {
                if (!didWrite) {
                    didWrite = true
                    LikeState.set("other", LikeStatus.DISLIKE)
                }
                return ids.iterator()
            }
        }
        try {
            LikeState.clear()
            LikeState.seedLiked(concurrentSeed)
            assertEquals(LikeStatus.DISLIKE, LikeState.get("other"))
            assertEquals(LikeStatus.LIKE, LikeState.get("library"))
        } finally { LikeState.clear() }
    }
}
