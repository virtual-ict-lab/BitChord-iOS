package com.music.bitchord.data.settings

import com.music.bitchord.data.sources.PlaybackCodecCapabilities
import com.music.bitchord.data.remote.WebDavConfig
import com.music.bitchord.data.webdav.WebDavAuth
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlin.test.*

class AppleSettingsParityTest {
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
