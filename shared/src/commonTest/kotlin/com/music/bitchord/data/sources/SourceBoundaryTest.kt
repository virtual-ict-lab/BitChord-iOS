package com.music.bitchord.data.sources

import com.music.bitchord.data.sources.addon.AddonClient
import com.music.bitchord.data.sources.addon.AddonStream
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitCancellation
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNotEquals
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue
import kotlin.time.Duration
import kotlin.time.Duration.Companion.seconds
import kotlin.time.TestTimeSource

class SourceBoundaryTest {
    @Test fun documentRequestsStopWhenTheirSourceIsReleased() = runBlocking {
        withTimeout(5_000) {
            val source = ModuleSource(SourceConfig(id = "one", kind = SourceKind.CUSTOM_MODULE))
            val other = ModuleSource(source.config)
            val entered = List(2) { CompletableDeferred<Unit>() }
            val stopped = List(2) { CompletableDeferred<Unit>() }
            val calls = entered.mapIndexed { i, start ->
                async {
                    source.download<String> {
                        start.complete(Unit)
                        try { awaitCancellation() } finally { stopped[i].complete(Unit) }
                    }
                }
            }
            entered.forEach { it.await() }
            source.release()
            source.release()
            calls.forEach { assertNull(it.await()) }
            stopped.forEach { assertTrue(it.isCompleted) }
            assertNull(source.download<String> { error("released source made another request") })
            assertEquals("ok", other.download { "ok" })
            other.release()
        }
    }

    @Test fun cancellingADocumentCallerDoesNotRevokeTheSource() = runBlocking {
        withTimeout(5_000) {
            val source = ModuleSource(SourceConfig(id = "one", kind = SourceKind.CUSTOM_MODULE))
            val start = CompletableDeferred<Unit>()
            val request = async { source.download<String> { start.complete(Unit); awaitCancellation() } }
            start.await()
            request.cancelAndJoin()
            assertTrue(request.isCancelled)
            assertEquals("ok", source.download { "ok" })
            source.release()
        }
    }

    @Test fun distinctHostsAndPortsRemainDistinctWithoutRewritingOpaquePaths() {
        val base = "https://one.invalid/u/Ab%2FC"
        assertEquals(base, SourceRegistry.canonicalUrl("HTTPS://ONE.invalid:443/u/Ab%2FC/"))
        assertNotEquals(base, SourceRegistry.canonicalUrl("https://one.invalid:8080/u/Ab%2FC"))
        assertNotEquals(SourceRegistry.canonicalUrl("https://one.invalid:8080/u/Ab%2FC"),
            SourceRegistry.canonicalUrl("https://two.invalid:8080/u/Ab%2FC"))
        assertEquals("$base?version=1", SourceRegistry.canonicalUrl("$base?version=1"))
        assertEquals("one.invalid", SourceConfig(kind = SourceKind.ADDON, baseUrl = "https://one.invalid:8080/u/name").displayName)
        assertTrue(validSourceAddress(SourceKind.ADDON, "http://localhost:8080/user/path"))
        assertTrue(validSourceAddress(SourceKind.ADDON, "https://one.invalid/user/path"))
        assertFalse(validSourceAddress(SourceKind.ADDON, "http://one.invalid/user/path"))
        assertFalse(validSourceAddress(SourceKind.ADDON, "$base?version=1"))
        assertFalse(validSourceAddress(SourceKind.CUSTOM_MODULE, "http://one.invalid/index.json"))
        assertEquals("***", AddonClient.redact("https://name:password@one.invalid/u/key"))
    }

    @Test fun providersCannotReturnLocalFilesOrMalformedHttpFields() {
        for (url in listOf("", "file:///dummy", "/relative", "data:,invalid", "https:///path",
            "https://name@host.invalid/path", "https://host.invalid/a\nb")) {
            assertNull(AddonStream(url = url).toSourceStream("test", StreamRequest.Best))
            assertNull(sourceUrl(url))
        }
        val url = "https://cdn.invalid/signed?a=1&b=2"
        val good = AddonStream(url = url, headers = mapOf("X-Client" to "BitChord"))
        assertNotNull(good.toSourceStream("test", StreamRequest.Best))
        val authenticated = good.copy(headers = mapOf("Authorization" to "fixture"))
        assertNull(authenticated.copy(url = "http://cdn.invalid/path").toSourceStream("test", StreamRequest.Best))
        assertNotNull(authenticated.copy(url = "http://localhost:8443/path").toSourceStream("test", StreamRequest.Best))
        for (headers in listOf(
            mapOf("Bad Header" to "x"), mapOf("Connection" to "close"), mapOf("host" to "cdn.invalid"),
            mapOf("X-Field" to "x\ny"), mapOf("Test" to "one", "test" to "two"),
        )) {
            assertNull(good.copy(headers = headers).toSourceStream("test", StreamRequest.Best))
        }
        assertNull(ModuleEngineJson.decodeStream("""{"url":"file:///dummy"}"""))
        assertNull(ModuleEngineJson.decodeStream("""{"url":"$url","headers":{"Bad Header":"x"}}"""))
        assertNotNull(ModuleEngineJson.decodeStream("""{"url":"$url","headers":{"User-Agent":"test"}}"""))
        assertNull(SourceBridge.parseCustomStream("""{"url":"file:///dummy"}"""))
        assertNull(SourceBridge.parseCustomStream("""{"url":{}}"""))
        assertNull(SourceBridge.parseCustomStream("invalid"))
        val hit = assertNotNull(SourceBridge.parseCustomStream("""{"streamUrl":"$url","codec":[],"kbps":-1}"""))
        assertEquals(0, hit.kbps)
        assertEquals("unknown", hit.codec)
    }

    @Test fun aMalformedIndexEntryDoesNotDiscardSiblingsOrEnableLocalScripts() {
        val index = "https://example.invalid:8443/plugins/index.json?session=dummy"
        val parsed = SourceBridge.parseIndex("""{"modules":[
            {"id":{}},{"id":" "},{"id":"bad","download":"file:///dummy.js"},
            {"id":"mixed","download":"http://example.invalid/other.js"},
            {"id":"ok","download":"audio.js","tags":[{},"flac"],"name":[]},
            {"id":"ok","download":"ignored.js"}
        ]}""", index)
        assertEquals(listOf("bad", "mixed", "ok"), parsed.map { it.id })
        assertTrue(parsed.take(2).all { it.download.isBlank() })
        assertEquals("https://example.invalid:8443/plugins/audio.js", parsed.last().download)
        assertTrue(parsed.last().lossless)
        assertTrue(SourceBridge.parseIndex("{", index).isEmpty())
    }

    @Test fun executableDocumentsRequireCompleteUtf8Success() {
        val body = "abc".encodeToByteArray()
        assertEquals("abc", completeSourceDocument(200, body, 3))
        for (status in listOf(201, 204, 206, 301, 304, 500)) {
            assertNull(completeSourceDocument(status, body, 3))
        }
        assertNull(completeSourceDocument(200, byteArrayOf(0xc2.toByte()), 3))
        assertNull(completeSourceDocument(200, body, 2))
        assertNull(completeSourceDocument(200, byteArrayOf(), 3))
        for (field in listOf("Proxy-Authorization", "Proxy-Connection", "TE", "Trailer")) {
            assertFalse(validStreamHeaders("https://example.invalid/", mapOf(field to "fixture")))
        }
    }

    @Test fun moduleTracksRetainTheirExactIssuerThroughTheSharedResolver() {
        val one = ModuleEntry("a", "https://one.invalid/script.js", "config")
        val two = ModuleEntry("a:b", "https://two.invalid/script.js", "config")
        val entries = listOf(one, two)
        val raw = "service::123"
        val song = ModuleRow(id = two.trackId(raw), title = "Fixture").toSong("config")
        val (owner, track) = assertNotNull(SourceRegistry.parseTrackKey(song.videoId))
        assertEquals("config", owner)
        assertEquals(two to raw, moduleRoute(entries, track))
        assertNotEquals(one.engineId, one.copy(configId = "different").engineId)
        assertNull(moduleRoute(listOf(one), track))
        assertNull(moduleRoute(entries, "module:2147483647:short"))
        assertNull(moduleRoute(entries, "ambiguous"))
        assertEquals(one to raw, moduleRoute(listOf(one), raw))
    }

    @Test fun backoffCountsDownAndDoesNotDelayLaterSuccessfulCalls() {
        val clock = TestTimeSource()
        val until = clock.markNow() + 5.seconds
        assertEquals(5.seconds, AddonClient.remainingQuietTime(until))
        clock += 4.seconds
        assertEquals(1.seconds, AddonClient.remainingQuietTime(until))
        clock += 2.seconds
        assertEquals(Duration.ZERO, AddonClient.remainingQuietTime(until))
    }
}
