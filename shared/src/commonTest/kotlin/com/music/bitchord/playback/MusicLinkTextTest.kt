package com.music.bitchord.playback

import com.music.bitchord.data.remote.Percent
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertNull

class MusicLinkTextTest {
    @Test fun formQueryPreservesUnicodeAndExcludesTheFragment() {
        assertEquals(LinkRequest.Search("夜 🌙+愛", false),
            MusicLink.parseUrlString("https://music.youtube.com/search?q=夜+🌙%2B%E6%84%9B#tab"))
        assertEquals(LinkRequest.Track("song"), MusicLink.parseUrlString("https://youtu.be/song#t=30"))
        assertEquals("🌙 +%ZZ", Percent.decode("🌙%20+%ZZ"))
    }

    @Test fun controlCharactersSurviveTheSwiftJsonBridge() {
        val query = "曲名\n歌手\t\"ライブ\""
        MusicLink.submitVoiceQuery(query)
        val value = Json.parseToJsonElement(MusicLink.takePendingJson()!!).jsonObject
        assertEquals(query, value.getValue("query").jsonPrimitive.content)
        assertNull(MusicLink.takePendingJson())
    }

    @Test fun catalogIdsAreDistinctFromPathsAndFreeText() {
        assertEquals(LinkRequest.Track("A-b_1"), MusicLink.parseUrlString("HTTPS://YouTu.Be/A-b_1"))
        assertEquals(LinkRequest.Page("VLPL_123"), MusicLink.parseUrlString("music.youtube.com/playlist?list=PL_123"))
        assertNull(MusicLink.parseUrlString("https://music.youtube.com/watch?v=folder%2Fsong"))
        assertNull(MusicLink.parseUrlString("https://music.youtube.com/watch?v=one%0Atwo"))
        assertNull(MusicLink.parseUrlString("https://music.youtube.com/playlist?list=one%23two"))
        assertNull(MusicLink.parseUrlString("https://youtu.be/" + "a".repeat(129)))
        assertNull(MusicLink.parseUrlString("https://http://youtu.be/song"))
    }
}
