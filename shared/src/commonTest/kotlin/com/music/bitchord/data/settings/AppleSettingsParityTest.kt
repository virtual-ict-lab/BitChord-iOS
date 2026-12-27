package com.music.bitchord.data.settings

import com.music.bitchord.data.sources.PlaybackCodecCapabilities
import com.music.bitchord.data.remote.WebDavConfig
import com.music.bitchord.data.webdav.WebDavAuth
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlin.test.*

class AppleSettingsParityTest {
    @Test fun restoredPinsRespectTheUiLimitAndLoudnessIgnoresStaleLegacyFlags() {
        val previousPins = AppSettings.pinnedPlaylists.value
        val previousMode = AppSettings.loudnessMode.value
        try {
            assertTrue(AppSettings.importPrefsJson("""{"pinned_playlists":" A,A,B,C,D,E,F ","loudness_mode":"OFF","loudness_normalization":true}"""))
            assertEquals("A,B,C,D,E", AppSettings.pinnedPlaylists.value)
            assertFalse(AppSettings.togglePinnedPlaylist("F"))
            assertEquals(LoudnessMode.OFF, AppSettings.loudnessMode.value)
            assertFalse(AppSettings.loudnessNormalization.value)
            assertTrue(AppSettings.importPrefsJson("""{"loudness_normalization":false,"loudness_mode":"ALBUM"}"""))
            assertEquals(LoudnessMode.ALBUM, AppSettings.loudnessMode.value)
            assertTrue(AppSettings.loudnessNormalization.value)
            assertTrue(AppSettings.importPrefsJson("""{"loudness_normalization":false}"""))
            assertEquals(LoudnessMode.OFF, AppSettings.loudnessMode.value)
        } finally {
            AppSettings.setPinnedPlaylists(previousPins)
            AppSettings.setLoudnessMode(previousMode)
        }
    }

    @Test fun onlyPublicArtistEndpointsAreStoredAndExported() {
        val old = AppSettings.artistSignaturesWikimediaUrl.value
        val publicEndpoint = "https://wiki.example/api?uselang=ja"
        try {
            AppSettings.setArtistSignaturesWikimediaUrl(publicEndpoint)
            assertEquals(publicEndpoint, AppSettings.artistSignaturesWikimediaUrl.value)
            for (invalid in listOf("https://user@wiki.example/api", "https://wiki.example/api?access_token=example",
                "https://wiki.example/api?Api%5FKey=example", "https://wiki.example/api#fragment")) {
                AppSettings.setArtistSignaturesWikimediaUrl(invalid)
                assertEquals(publicEndpoint, AppSettings.artistSignaturesWikimediaUrl.value)
                assertFalse(AppSettings.importPrefsJson("""{"artist_signatures_wikimedia_url":"$invalid"}"""))
                val exported = Json.parseToJsonElement(AppSettings.exportPrefsJson()).jsonObject
                assertEquals(publicEndpoint, exported.getValue("artist_signatures_wikimedia_url").jsonPrimitive.content)
            }
        } finally {
            AppSettings.setArtistSignaturesWikimediaUrl(old)
        }
    }

    @Test fun legacyPcmAndDuplicateLyricsPrioritiesUseTheSameRulesOnRestoreAndLaunch() {
        val previousPcm = AppSettings.outputPcmMode.value
        val previousOrder = AppSettings.lyricsSourceOrder.value
        try {
            assertTrue(AppSettings.importPrefsJson("""{"output_pcm_mode":"PCM_24","lyrics_source_order":"LRCLIB,LRCLIB"}"""))
            assertEquals("FLOAT_32", AppSettings.outputPcmMode.value)
            val order = AppSettings.lyricsSourceOrderList()
            assertEquals("LRCLIB", order.first().name)
            assertEquals(order.distinct(), order)
        } finally {
            AppSettings.setOutputPcmMode(previousPcm)
            AppSettings.setLyricsSourceOrder(previousOrder)
        }
    }

    @Test fun invalidFieldsNeverClearAShareOrPartiallyApplyTheBackup() {
        val original = AppSettings.webDavConnection
        val speed = AppSettings.playbackSpeed.value
        val percent = AppSettings.scrobbleDelayPercent.value
        val background = AppSettings.stopWhenBackgrounded.value
        try {
            assertTrue(AppSettings.saveWebDav("https://music.example/old", "Alice", "original") { true })
            val malformed = listOf(
                """"playback_speed":"NaN"""",
                """"scrobble_delay_percent":"Infinity"""",
                """"clarity_wet":"1e999"""",
                """"clarity_trims":"1,2,NaN"""",
                """"wifi_only_downloads":"not-a-boolean"""",
                """"audio_quality_cellular":"unknown"""",
                """"crossfade_seconds":"ten"""",
                """"webdav_url":true""",
                """"webdav_url":"https://user@music.example/path"""",
                """"webdav_url":"https://music.example/path?query"""",
                """"webdav_url":"https://music.example/path#fragment"""",
                """"webdav_url":"///"""",
            )
            for (field in malformed) {
                val json = """{"stop_when_backgrounded":${!background},"webdav_username":"Bob",$field}"""
                assertFalse(AppSettings.restorePrefsJson(json) { error("Must validate before detaching the old share") })
                assertEquals("Alice", AppSettings.webDavUsername.value)
                assertEquals(background, AppSettings.stopWhenBackgrounded.value)
                assertEquals(speed, AppSettings.playbackSpeed.value)
                assertEquals(percent, AppSettings.scrobbleDelayPercent.value)
            }
            assertFalse(AppSettings.saveWebDav("https://user@music.example/path", "Bob", "replacement") {
                error("An invalid address cannot replace a credential")
            })
            assertEquals("https://music.example/old", AppSettings.webDavConnection.url)
            assertEquals("original", AppSettings.webDavConnection.password)
        } finally {
            AppSettings.saveWebDav(original.url, original.username, original.password) { true }
            AppSettings.setPlaybackSpeed(speed)
            AppSettings.setScrobbleDelayPercent(percent)
            AppSettings.setStopWhenBackgrounded(background)
        }
    }

    @Test fun secretOnlyAndUnrecognizedPreferenceFilesAreNotSuccessfulRestores() {
        for (invalid in listOf("{}", """{"unrecognized":"value"}""", """{"webdav_password":"ignored"}""",
            """{"custom_source_url":"ignored"}""", """{"autoplay":null}""")) {
            assertFalse(AppSettings.restorePrefsJson(invalid) { error("Unexpected credential mutation") })
        }
        val old = AppSettings.autoplay.value
        try {
            assertTrue(AppSettings.importPrefsJson("""{"autoplay":${!old},"future_option":true}"""))
            assertEquals(!old, AppSettings.autoplay.value)
            assertTrue(AppSettings.importPrefsJson(AppSettings.exportPrefsJson()))
        } finally {
            AppSettings.setAutoplay(old)
        }
    }

    @Test fun missingOrStaleCustomSourceMigratesOnlyAfterDurableStorage() {
        var removed = false
        var written: String? = null
        fun migrate(saved: SecretRead, succeeds: Boolean) = migrateCustomSourceUrl(
            legacy = " https://old.example/source ", saved = saved,
            write = { written = it; succeeds }, removeLegacy = { removed = true },
        )
        assertEquals(SecretRead(null, false), migrate(SecretRead(null, false), true))
        assertFalse(removed)
        assertNull(written)
        assertEquals(SecretRead(null, false), migrate(SecretRead(null, true), false))
        assertFalse(removed)
        assertEquals(SecretRead("https://old.example/source", true), migrate(SecretRead(null, true), true))
        assertTrue(removed)
        assertEquals("https://old.example/source", written)
        removed = false
        written = null
        assertEquals(SecretRead("https://new.example/source", true), migrate(SecretRead("https://new.example/source", true), true))
        assertTrue(removed)
        assertNull(written)
    }

    @Test fun nonFinitePlaybackValuesHaveSafeDefaultsAndCanBeExportedAgain() {
        val oldSpeed = AppSettings.playbackSpeed.value
        val oldPercent = AppSettings.scrobbleDelayPercent.value
        try {
            AppSettings.setPlaybackSpeed(Float.NaN)
            AppSettings.setScrobbleDelayPercent(Float.NEGATIVE_INFINITY)
            assertEquals(1f, AppSettings.playbackSpeed.value)
            assertEquals(0.5f, AppSettings.scrobbleDelayPercent.value)
            assertTrue(AppSettings.importPrefsJson(AppSettings.exportPrefsJson()))
        } finally {
            AppSettings.setPlaybackSpeed(oldSpeed)
            AppSettings.setScrobbleDelayPercent(oldPercent)
        }
    }

    @Test fun invalidBackupDoesNotReachPlatformCodeOrMutatePreferences() {
        val oldBackground = AppSettings.stopWhenBackgrounded.value
        for (invalid in listOf("[", "[]", "null", """{"stop_when_backgrounded":""")) {
            assertFalse(AppSettings.restorePrefsJson(invalid) { error("Must not touch the Keychain") })
            assertEquals(oldBackground, AppSettings.stopWhenBackgrounded.value)
        }
    }

    @Test fun failedCredentialChangesKeepTheOriginalShareAndAccount() {
        val original = AppSettings.webDavConnection
        try {
            assertTrue(AppSettings.saveWebDav("https://old.example/music", "Alice", "original") { true })
            assertFalse(AppSettings.saveWebDav("https://new.example/music", "Bob", "replacement") {
                assertEquals("", PlatformSettings.getString("webdav_url", "missing"))
                assertEquals(WebDavConfig.basicAuthHeader("Alice","original"), WebDavAuth.headerFor("https://old.example/track"))
                assertNull(WebDavAuth.headerFor("https://new.example/track"))
                assertEquals("replacement", it)
                false
            })
            assertEquals("https://old.example/music", AppSettings.webDavUrl.value)
            assertEquals("Alice", AppSettings.webDavUsername.value)
            assertFalse(AppSettings.saveWebDav("", "", "") { assertNull(it); false })
            assertEquals("https://old.example/music", AppSettings.webDavUrl.value)
            assertTrue(AppSettings.saveWebDav("https://old.example/other", "Alice", null) {
                error("A folder change on the same account must not write the Keychain")
            })
            assertEquals("https://old.example/other", AppSettings.webDavUrl.value)
            val prior = AppSettings.webDavConnection
            assertTrue(AppSettings.saveWebDav("https://new.example/music", "Bob", "replacement") { true })
            assertEquals("original", prior.password)
            assertEquals("https://old.example/other", prior.url)
            assertNull(WebDavAuth.headerFor("https://old.example/track"))
            assertEquals(WebDavConfig.basicAuthHeader("Bob","replacement"), WebDavAuth.headerFor("https://new.example/track"))
        } finally {
            AppSettings.saveWebDav(original.url, original.username, original.password) { true }
        }
    }

    @Test fun shareChangesRequireConfirmedSecretRemovalBeforeAnyOtherSettingIsImported() {
        val original = AppSettings.webDavConnection
        val cellular = AppSettings.audioQualityCellular.value
        try {
            AppSettings.saveWebDav("https://music.example/old", "Alice", "original") { true }
            AppSettings.setAudioQualityCellular("LOW")
            val refused = AppSettings.restorePrefsJson("""{
                "audio_quality_cellular":"HIGH","webdav_username":"Bob"
            }""") { false }
            assertFalse(refused)
            assertEquals("Alice", AppSettings.webDavUsername.value)
            assertEquals("LOW", AppSettings.audioQualityCellular.value.name)

            val sameAccount = AppSettings.restorePrefsJson("""{"webdav_url":"https://music.example/new"}""") {
                error("The same account and origin can keep their password")
            }
            assertTrue(sameAccount)
        } finally {
            AppSettings.saveWebDav(original.url, original.username, original.password) { true }
            AppSettings.setAudioQualityCellular(cellular.name)
        }
    }
    @Test fun backupsUseEffectiveSettingsAndPreserveExplicitCellularAndBackgroundChoices() {
        val oldCellular = AppSettings.audioQualityCellular.value
        val oldBackground = AppSettings.stopWhenBackgrounded.value
        try {
            val fresh = Json.parseToJsonElement(AppSettings.exportPrefsJson()).jsonObject
            assertEquals(oldCellular.name, fresh.getValue("audio_quality_cellular").jsonPrimitive.content)
            assertEquals(AppSettings.playbackSpeed.value.toString(), fresh.getValue("playback_speed").jsonPrimitive.content)
            assertEquals(AppSettings.autoplay.value.toString(), fresh.getValue("autoplay").jsonPrimitive.content)
            AppSettings.setAudioQualityCellular("HIGH")
            AppSettings.setStopWhenBackgrounded(true)
            val explicit = AppSettings.exportPrefsJson()
            AppSettings.importPrefsJson("""{"audio_quality_cellular":""}""")
            assertEquals("HIGH", AppSettings.audioQualityCellular.value.name)
            AppSettings.setAudioQualityCellular("LOW")
            AppSettings.setStopWhenBackgrounded(false)
            AppSettings.importPrefsJson(explicit)
            assertEquals("HIGH", AppSettings.audioQualityCellular.value.name)
            assertTrue(AppSettings.stopWhenBackgrounded.value)
        } finally {
            AppSettings.setAudioQualityCellular(oldCellular.name)
            AppSettings.setStopWhenBackgrounded(oldBackground)
        }
    }
    @Test fun addedPreferencesSurviveBackupRestore() {
        val oldBlur = AppSettings.lyricsBlur.value
        val oldLanguage = AppSettings.translationLanguage.value
        val oldDolby = AppSettings.dolbyAtmos.value
        try {
            AppSettings.setLyricsBlur(false)
            AppSettings.setTranslationLanguage("fr")
            AppSettings.setDolbyAtmos(false)
            val backup = AppSettings.exportPrefsJson()
            AppSettings.setLyricsBlur(true)
            AppSettings.setTranslationLanguage("de")
            AppSettings.setDolbyAtmos(true)
            AppSettings.importPrefsJson(backup)
            assertFalse(AppSettings.lyricsBlur.value)
            assertEquals("fr", AppSettings.translationLanguage.value)
            assertFalse(AppSettings.dolbyAtmos.value)
        } finally {
            AppSettings.setLyricsBlur(oldBlur)
            AppSettings.setTranslationLanguage(oldLanguage)
            AppSettings.setDolbyAtmos(oldDolby)
        }
    }
    @Test fun dolbyRequiresHostSupportPreferenceAndCredentialFreeTransport() {
        val old = AppSettings.dolbyAtmos.value
        try {
            AppSettings.setDolbyAtmos(true)
            PlaybackCodecCapabilities.setAppleDolbyAvailable(false)
            assertFalse(PlaybackCodecCapabilities.canRenderDolby("eac3-joc", emptyMap()))
            PlaybackCodecCapabilities.setAppleDolbyAvailable(true)
            assertTrue(PlaybackCodecCapabilities.canRenderDolby("eac3-joc", emptyMap()))
            assertFalse(PlaybackCodecCapabilities.canRenderDolby("eac3-joc", mapOf("Authorization" to "synthetic")))
            assertFalse(PlaybackCodecCapabilities.canRenderDolby("truehd", emptyMap()))
            AppSettings.setDolbyAtmos(false)
            assertFalse(PlaybackCodecCapabilities.canRenderDolby("eac3-joc", emptyMap()))
        } finally {
            PlaybackCodecCapabilities.setAppleDolbyAvailable(false)
            AppSettings.setDolbyAtmos(old)
        }
    }
}
