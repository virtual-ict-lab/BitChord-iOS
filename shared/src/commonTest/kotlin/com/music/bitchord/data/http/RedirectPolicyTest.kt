package com.music.bitchord.data.http

import io.ktor.client.request.HttpRequestBuilder
import io.ktor.client.request.header
import io.ktor.http.takeFrom
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertNull

class RedirectPolicyTest {
    private fun request() = HttpRequestBuilder().apply {
        url.takeFrom("https://one.invalid:8443/dir/start?mode=previous")
        header("Range", "bytes=0-1023")
        header("X-Fixture", "opaque")
    }

    @Test fun crossOriginRedirectRetainsOnlyTheTargetQueryAndPublicHeaders() {
        val initial = request()
        val next = initial.redirectRequest("https://two.invalid/target", false)!!
        assertEquals("https://two.invalid/target", next.url.build().toString())
        assertEquals("bytes=0-1023", next.headers["Range"])
        assertNull(next.headers["X-Fixture"])
        val signed = initial.redirectRequest("//two.invalid/target?mode=new&mode=second", false)!!
        assertEquals("https://two.invalid/target?mode=new&mode=second", signed.url.build().toString())
        assertEquals("https://one.invalid:8443/dir/start?mode=previous", initial.url.build().toString())
    }

    @Test fun relativeRedirectReplacesQueryWithoutLosingScope() {
        val initial = request().apply { header("Cookie", "fixture") }
        for ((location, target) in listOf(
            "/target" to "/target",
            "next?mode=fresh" to "/dir/next?mode=fresh",
            "?mode=updated" to "/dir/start?mode=updated",
            "?escaped=a%2Bb%2Fc" to "/dir/start?escaped=a%2Bb%2Fc",
        )) {
            val next = initial.redirectRequest(location, false)!!
            assertEquals("https://one.invalid:8443$target", next.url.build().toString())
            assertEquals("fixture", next.headers["Cookie"])
        }
    }

    @Test fun credentialBoundaryIsAppliedToTheResolvedDestination() {
        val initial = request()
        assertNull(initial.redirectRequest("//two.invalid/target", true))
        assertNull(initial.redirectRequest("http://one.invalid:8443/target", false))
        assertNull(initial.redirectRequest("https://user@two.invalid/target", false))
        assertNull(initial.redirectRequest("https://two.invalid:0/target", false))
        assertNull(initial.redirectRequest("file:///target", false))
        assertNull(initial.redirectRequest("#fragment", false))
    }
}
