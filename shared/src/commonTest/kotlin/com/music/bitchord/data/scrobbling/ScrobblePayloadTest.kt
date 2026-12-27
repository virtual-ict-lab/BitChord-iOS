package com.music.bitchord.data.scrobbling

import kotlinx.serialization.json.Json
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.long
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertNull

class ScrobblePayloadTest {
    @Test fun malformedAuthorizationResponsesFailCleanly() {
        for (body in listOf("", "<html>offline</html>", "[]", "null", """{"token":1}""",
            """{"token":"a\nb"}""", """{"session":{"key":false,"name":"user"}}""",
            """{"session":{"key":"value","name":" "}}""")) {
            assertNull(LastFM.parseToken(body))
            assertNull(LastFM.parseSession(body))
        }
        assertEquals("sample", LastFM.parseToken("""{"token":"sample"}"""))
        assertEquals("user" to "sample", LastFM.parseSession("""{"session":{"key":"sample","name":"user"}}"""))
    }

    @Test fun controlCharactersAndQuotesInLocalTagsRoundTrip() {
        val artist = "a\tb"
        val title = "仮\n\"quoted\"\\"
        val album = "c\u0000d"
        val body = ListenBrainz.payload("single", artist, title, album, 1200L, 300L, 42L)
        val entry = Json.parseToJsonElement(body).jsonObject.getValue("payload").jsonArray.single().jsonObject
        val tags = entry.getValue("track_metadata").jsonObject
        assertEquals(42L, entry.getValue("listened_at").jsonPrimitive.long)
        assertEquals(artist, tags.getValue("artist_name").jsonPrimitive.content)
        assertEquals(title, tags.getValue("track_name").jsonPrimitive.content)
        assertEquals(album, tags.getValue("release_name").jsonPrimitive.content)
        val info = tags.getValue("additional_info").jsonObject
        assertEquals(1200L, info.getValue("duration_ms").jsonPrimitive.long)
        assertEquals(300L, info.getValue("position_ms").jsonPrimitive.long)
    }
}
