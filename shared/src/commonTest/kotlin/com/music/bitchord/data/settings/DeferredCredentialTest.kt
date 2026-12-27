package com.music.bitchord.data.settings

import com.music.bitchord.data.remote.WebDavConfig
import com.music.bitchord.data.remote.WebDavException
import com.music.bitchord.data.webdav.WebDavAuth
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertFalse
import kotlin.test.assertNotSame
import kotlin.test.assertNull
import kotlin.test.assertSame
import kotlin.test.assertTrue

class DeferredCredentialTest {
    private val address = "https://music.example/library"

    @Test fun lockedWebDavPasswordIsNeitherAnonymousNorAnEmptyPassword() {
        var saved = SecretRead(null, false)
        val share = WebDavSettings(address, "Alice", { saved }, {}, {})
        val locked = share.connection
        assertFalse(locked.credentialAvailable)
        assertNull(WebDavAuth.headerFor(address, locked))
        assertFailsWith<WebDavException> { WebDavAuth.passwordFor(locked, address, "Alice", null) }
        assertEquals("", WebDavAuth.passwordFor(locked, address, "Bob", null))
        assertEquals("entered", WebDavAuth.passwordFor(locked, address, "Alice", "entered"))
        assertFalse(share.save(address, "Alice", null) { error("Blank fields must not delete a locked credential") })
        assertSame(locked, share.connection)

        saved = SecretRead("saved", true)
        val restored = share.connection
        assertTrue(restored.credentialAvailable)
        assertNotSame(locked.artworkScope, restored.artworkScope)
        assertSame(restored, share.connection)
        assertEquals("saved", share.password.value)
        assertEquals(WebDavConfig.basicAuthHeader("Alice", "saved"), WebDavAuth.headerFor(address, restored))
        assertTrue(share.save("https://music.example/other", "Alice", null) { error("Unchanged password") })
        assertEquals("saved", share.connection.password)
        assertNull(WebDavAuth.headerFor("https://other.example/library", share.connection))
    }

    @Test fun aBlankSaveRetriesTheReadEvenWhenNoViewHasRefreshedYet() {
        var available = false
        val share = WebDavSettings(address, "", { SecretRead(if (available) "saved" else null, available) }, {}, {})
        available = true
        assertTrue(share.save(address, "", null) { error("An unedited field cannot delete a recovered secret") })
        assertEquals("saved", share.connection.password)
        assertTrue(share.save("https://other.example", "", null) { assertNull(it); true })
        assertTrue(share.connection.credentialAvailable)
        assertEquals("", share.connection.password)
        assertNull(WebDavAuth.headerFor(address, share.connection))
    }

    @Test fun explicitReplacementOrRemovalSupersedesPendingReads() {
        for (newValue in listOf("", "new")) {
            var locked = true
            val share = WebDavSettings(address, "Alice", { SecretRead("old", !locked) }, {}, {})
            assertFalse(share.save(address, "Alice", newValue) { false })
            assertFalse(share.connection.credentialAvailable)
            assertTrue(share.save(address, "Alice", newValue) { value ->
                assertEquals(newValue.ifEmpty { null }, value)
                locked = false
                // No late read of the old account mid-write.
                assertFalse(share.connection.credentialAvailable)
                assertFalse(share.save(address, "Bob", null) { error("Overlapping edit") })
                true
            })
            assertEquals(newValue, share.connection.password)
            assertTrue(share.connection.credentialAvailable)
        }
    }

    @Test fun failedCustomSourceReadsAndWritesAreRetriedAfterUnlock() {
        var legacy = " https://old.example/source "
        var saved = SecretRead(null, false)
        var writable = false
        var writes = 0
        val source = CustomSourceSetting(
            key = "source",
            readLegacy = { legacy }, readSecret = { saved },
            writeSecret = { _, value ->
                writes++
                if (writable) saved = SecretRead(value, true)
                writable
            },
            removeLegacy = { legacy = "" },
        )
        assertEquals("", source.url.value)
        assertEquals(0, writes)
        saved = SecretRead(null, true)
        val observed = source.url
        assertEquals("", observed.value)
        assertTrue(legacy.isNotBlank())
        writable = true
        assertEquals("https://old.example/source", source.url.value)
        assertEquals(saved.value, observed.value)
        assertEquals("", legacy)
        assertEquals(2, writes)
        assertSame(observed, source.url)
        assertEquals(2, writes)
    }

    @Test fun pendingCustomSourceMigrationNeverWinsOverAStoredOrDeletedValue() {
        var legacy = "https://old.example/source"
        var saved = SecretRead(null, false)
        fun setting() = CustomSourceSetting(
            key = "source", readLegacy = { legacy }, removeLegacy = { legacy = "" },
            readSecret = { saved }, writeSecret = { _, value -> saved = SecretRead(value, true); true },
        )
        val source = setting()
        saved = SecretRead("https://current.example", true)
        assertEquals("https://current.example", source.url.value)
        assertEquals("", legacy)

        legacy = "https://old.example/source"
        saved = SecretRead(null, false)
        val pending = setting()
        assertTrue(pending.save(""))
        assertEquals("", pending.url.value)
        assertEquals("", legacy)
        assertEquals(SecretRead(null, true), saved)
    }
}
