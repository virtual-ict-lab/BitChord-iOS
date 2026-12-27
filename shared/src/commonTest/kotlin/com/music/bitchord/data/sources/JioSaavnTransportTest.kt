package com.music.bitchord.data.sources

import kotlinx.coroutines.test.runTest
import kotlin.test.*

class JioSaavnTransportTest {
    @Test fun disabledOrReplacedSourceSendsNoSearchProbeOrMediaRequest() = runTest {
        for (configured in listOf(false, true)) {
            var calls = 0
            val source = JioSaavnSource(
                SourceConfig(kind = SourceKind.JIOSAAVN, enabled = configured),
                isCurrent = { !configured },
            ) { _, _ -> calls++; "{}" }
            assertTrue(source.search("Example", 5, false, null).isEmpty())
            assertNull(source.stream("fixture", StreamRequest.Best))
            assertIs<SourceHealth.Rejected>(source.health())
            assertEquals(0, calls)
        }
    }

    @Test fun optingOutDuringSongLookupStopsTheFollowUpRequest() = runTest {
        val calls = mutableListOf<String>()
        var enabled = true
        val source = JioSaavnSource(
            SourceConfig(kind = SourceKind.JIOSAAVN, enabled = true),
            isCurrent = { enabled },
        ) { call, _ ->
            calls += call
            enabled = false
            """{"songs":[{"id":"fixture","title":"Example","more_info":{"encrypted_media_url":"opaque"}}]}"""
        }
        assertNull(source.stream("fixture", StreamRequest.Best))
        assertEquals(listOf("song.getDetails"), calls)
    }

    @Test fun catalogueAndMediaUseProviderProtocol() = runTest {
        val calls = mutableListOf<String>()
        val song = """{"id":"fixture","title":"Example","image":"https://example.test/150x150.jpg","explicit_content":"1","more_info":{"album":"Album","duration":"180","encrypted_media_url":"opaque","artistMap":{"primary_artists":[{"name":"Artist"}]}}}"""
        val source = JioSaavnSource(SourceConfig(kind = SourceKind.JIOSAAVN, enabled = true), isCurrent = { true }) { call, args ->
            calls += call
            when (call) {
                "search.getResults" -> { assertEquals("Example", args["q"]); """{"results":[$song]}""" }
                "song.getDetails" -> { assertEquals("fixture", args["pids"]); """{"songs":[$song]}""" }
                "song.generateAuthToken" -> {
                    assertEquals("opaque", args["url"])
                    assertEquals("320", args["bitrate"])
                    """{"auth_url":"https://example.test/audio.mp4","status":"success"}"""
                }
                else -> error("Unexpected API method")
            }
        }
        val rows = source.search("Example", 5, false, null)
        assertEquals("Example", rows.single().title)
        assertEquals("Artist", rows.single().artist)
        val stream = source.stream("fixture", StreamRequest.Best)
        assertNotNull(stream)
        assertEquals("https://example.test/audio.mp4", stream.url)
        assertEquals(320, stream.format.kbps)
        assertEquals(180, stream.durationSec)
        assertFalse(stream.format.isLossless == true)
        assertEquals(listOf("search.getResults", "song.getDetails", "song.generateAuthToken"), calls)
    }
}
