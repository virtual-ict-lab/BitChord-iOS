package com.music.bitchord.data.scrobbling

import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue

class LastFmAuthorizationTest {
    @Test fun signOutOrCredentialReplacementRejectsBothLateCallbacks() {
        val auth = LastFmAuthorization()
        val browser = assertNotNull(auth.begin())
        assertTrue(auth.edit { true })
        assertFalse(auth.issued(browser, "late"))
        val session = assertNotNull(auth.begin())
        assertTrue(auth.issued(session, "pending"))
        assertTrue(auth.edit { true })
        assertNull(auth.providerToken(session))
        assertFalse(auth.finish(session) { error("A completed removal cannot be undone by an old request") })
    }

    @Test fun latestBrowserOwnsTheCommitEvenIfTheProviderReturnsTheSameToken() {
        val auth = LastFmAuthorization()
        val first = assertNotNull(auth.begin())
        assertTrue(auth.issued(first, "same"))
        val current = assertNotNull(auth.begin())
        assertTrue(auth.issued(current, "same"))
        auth.cancel(first)
        assertFalse(auth.finish(first) { error("Stale response") })
        assertNull(auth.providerToken(first))
        assertEquals("same", auth.providerToken(current))
        assertTrue(auth.finish(current) {
            assertFalse(auth.edit { error("Nested edit") })
            assertNull(auth.begin())
            true
        })
        assertFalse(auth.finish(current) { error("Duplicate callback") })
        assertNull(auth.providerToken(current))
    }

    @Test fun failedEditsPreservePendingAuthorizationAndFailedCompletionCannotBeReplayed() {
        val auth = LastFmAuthorization()
        val owner = assertNotNull(auth.begin())
        assertFalse(auth.finish(owner) { error("No token issued") })
        assertTrue(auth.issued(owner, "pending"))
        assertFalse(auth.edit { false })
        assertEquals("pending", auth.providerToken(owner))
        assertFalse(auth.finish(owner) { false })
        assertNull(auth.providerToken(owner))
        val later = assertNotNull(auth.begin())
        auth.cancel()
        assertFalse(auth.issued(later, "cancelled"))
    }

    @Test fun malformedSessionFieldsNeverReachStorage() {
        assertNull(LastFM.parseSession("""{"session":{"key":"a\nb","name":"sample"}}"""))
        assertNull(LastFM.parseSession("""{"session":{"key":"test","name":"a\rb"}}"""))
        assertEquals("sample" to "test", LastFM.parseSession("""{"session":{"key":"test","name":"sample"}}"""))
    }
}
