package com.music.bitchord.data.settings

import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNull
import kotlin.test.assertTrue

class IntegrationCredentialTest {
    @Test fun lockedFirstReadRecoversWithTheSameFlow() {
        var unlocked = false
        var reads = 0
        val credential = IntegrationCredential("fixture", read = {
            reads++
            if (unlocked) SecretRead("old", true) else SecretRead(null, false)
        }, write = { _, _ -> false })
        val observed = credential.state
        assertEquals("", observed.value)
        unlocked = true
        assertEquals("old", credential.state.value)
        assertEquals("old", observed.value)
        assertEquals("old", credential.state.value)
        assertEquals(2, reads)
    }

    @Test fun failedSecretEditsDoNotClearOrChangeTheActiveSession() {
        var storage: String? = "original"
        var writable = false
        val credential = IntegrationCredential("test", read = { SecretRead(storage, true) }, write = { key, next ->
            assertEquals("test", key)
            if (writable) storage = next
            writable
        })
        val observed = credential.state
        assertFalse(credential.save("new") { error("uncommitted replacement") })
        assertFalse(credential.save("") { error("uncommitted sign out") })
        assertEquals("original", observed.value)
        assertEquals("original", storage)
        writable = true
        assertTrue(credential.save(" new ") { assertTrue(it) })
        assertEquals("new", observed.value)
        assertEquals("new", storage)
        assertTrue(credential.save("new") { assertFalse(it) })
        assertTrue(credential.save("  ") { assertTrue(it) })
        assertEquals("", observed.value)
        assertNull(storage)
    }

    @Test fun reentrantWriterCannotPublishAValueOutOfOrder() {
        lateinit var credential: IntegrationCredential
        credential = IntegrationCredential("test", read = { SecretRead("old", true) }, write = { _, _ ->
            assertEquals("old", credential.state.value)
            assertFalse(credential.save("late"))
            true
        })
        assertEquals("old", credential.state.value)
        assertTrue(credential.save("new"))
        assertEquals("new", credential.state.value)
    }
}
