package com.music.bitchord.data.canvas

import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue

class SpotifyTokenTest {
    @Test fun aProviderCookieMustRepresentOneValue() {
        assertTrue(validSpotifyCookie("sample-value_12%3D=="))
        for (value in listOf("", " ", "a\rb", "a\nb", "a b", "a;b", "a,b", "a\\b", "a\"b", "é")) {
            assertFalse(validSpotifyCookie(value))
        }
    }

    @Test fun explicitExpiredOrMalformedTokensCannotAcquireAFreshLifetime() {
        for (body in listOf(
            "[]", "{}", """{"accessToken":true}""", """{"accessToken":[]}""",
            """{"accessToken":"a\nb"}""", """{"accessToken":"test","isAnonymous":true}""",
            """{"accessToken":"test","isAnonymous":{}}""",
            """{"accessToken":"test","accessTokenExpirationTimestampMs":99}""",
            """{"accessToken":"test","accessTokenExpirationTimestampMs":100}""",
            """{"accessToken":"test","accessTokenExpirationTimestampMs":"bad"}""",
            """{"accessToken":"test","accessTokenExpirationTimestampMs":null}""",
        )) assertNull(SpotifyToken.parseTokenPayload(body, 100L))
        val issued = assertNotNull(SpotifyToken.parseTokenPayload(
            """{"accessToken":"test","isAnonymous":false,"accessTokenExpirationTimestampMs":"101"}""", 100L,
        ))
        assertEquals(101L, issued.expiresAt)
        val fallback = assertNotNull(SpotifyToken.parseTokenPayload(
            """{"access_token":"test","client_id":"client"}""", 100L,
        ))
        assertEquals(3_600_100L, fallback.expiresAt)
        assertEquals("client", fallback.clientId)
    }
}
