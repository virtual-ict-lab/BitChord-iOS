package com.music.bitchord.data.discord

import kotlinx.serialization.json.Json
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.long
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertNull
import kotlin.test.assertFalse
import com.music.bitchord.data.settings.AppSettings
import kotlin.test.assertTrue

class DiscordBridgeTest {
    @Test fun noAccountRequestsBeforeConsentOrAfterDisconnect() {
        DiscordBridge.endSession()
        for (pass in 1..2) {
            assertFalse(DiscordBridge.isAllowed())
            var rejected = 0
            DiscordBridge.validateToken("fixture") { ok, name ->
                if (!ok && name == null) rejected++
            }
            DiscordBridge.resolveArtwork("fixture", "https://example.invalid/image") { result, retry ->
                if (result == null && retry == 0.0) rejected++
            }
            assertEquals(2, rejected)
            DiscordBridge.beginSession()
            assertTrue(DiscordBridge.isAllowed())
            DiscordBridge.endSession()
        }
    }

    @Test fun oldBackupsCannotReactivateUserAccountAutomation() {
        val legacy = """{"discord_rpc_enabled":true,"discord_token":"fixture","discord_avatar":"fixture","discord_name":"fixture","discord_local_removal_pending":false}"""
        assertFalse(AppSettings.importPrefsJson(legacy))
        val exported = AppSettings.exportPrefsJson()
        for (key in listOf("discord_rpc_enabled", "discord_token", "discord_username", "discord_avatar", "discord_name", "discord_local_removal_pending")) {
            assertFalse(Json.parseToJsonElement(exported).jsonObject.containsKey(key))
        }
    }
    @Test fun onlyNonemptyStringNamesAreAccepted() {
        for (raw in listOf("null", "42", "true", "[]", "{}", "\"\"", "\" \"")) {
            assertNull(DiscordBridge.validatedUsername("""{"username":$raw}"""))
        }
        assertEquals("user", DiscordBridge.validatedUsername("""{"username":"user"}"""))
    }

    @Test fun nonfiniteSpeedAndExtremeTimesDoNotWrapTimestamps() {
        val raw = DiscordBridge.presencePayload("title", "artist", null, -1, Long.MAX_VALUE, Float.NaN, null)
        val activity = Json.parseToJsonElement(raw).jsonObject.getValue("d").jsonObject
            .getValue("activities").jsonArray.single().jsonObject
        val times = activity.getValue("timestamps").jsonObject
        assertTrue(times.getValue("end").jsonPrimitive.long > times.getValue("start").jsonPrimitive.long)
        assertTrue("NaN" !in activity.getValue("details").jsonPrimitive.content)
    }
}
