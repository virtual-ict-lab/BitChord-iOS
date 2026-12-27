package com.music.bitchord.data.settings

import kotlinx.serialization.json.Json
import kotlinx.serialization.json.jsonObject
import kotlin.test.Test
import kotlin.test.assertFalse

class LastFmSpotifyBackupTest {
    @Test fun backupCannotReadOrReplacePrivateServiceSettings() {
        val snapshot = Json.parseToJsonElement(AppSettings.exportPrefsJson()).jsonObject
        for (key in listOf(
            "lastfm_api_key", "lastfm_secret", "lastfm_session", "lastfm_username", "lastfm_enabled",
            "spotify_spdc_token",
        )) {
            assertFalse(key in snapshot, key)
            assertFalse(AppSettings.restorePrefsJson("""{"$key":"sample"}""") {
                error("Unrelated settings must not change during an invalid import")
            }, key)
        }
    }
}
