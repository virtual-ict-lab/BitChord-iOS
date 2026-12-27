package com.music.bitchord.data.model

import kotlin.test.Test
import kotlin.test.assertEquals

class DurationMillisTest {
    @Test fun handlesLongMinuteCountsAndRejectsMalformedAndOverflowingFields() {
        assertEquals(3_723_000L, "1:02:03".durationMillis())
        assertEquals(3_723_000L, "62:03".durationMillis())
        for (bad in listOf("0:-1", "2:-5", "1:60", "1:60:00", "1:00:60", "1:2:3:4",
            "9223372036854775807:59", "10000000000000:00:00")) {
            assertEquals(0L, bad.durationMillis(), bad)
        }
    }
}
