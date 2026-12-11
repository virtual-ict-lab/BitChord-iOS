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
}
