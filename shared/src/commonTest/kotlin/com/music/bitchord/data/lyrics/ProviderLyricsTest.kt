package com.music.bitchord.data.lyrics

import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertNull
import kotlin.test.assertTrue
import kotlinx.coroutines.cancel
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.test.runTest

/**
 * Sniffing the smaller providers' wire formats.
 *
 * The behaviour that matters is the one that used to fail silently: a body in a
 * format we do not recognise must produce *nothing*, not the raw text. A
 * provider that answered with a web page, an error, or a JSON envelope one level
 * deeper than expected used to end up rendered as lyric lines — and a lyric panel
 * that says "lyrics not found" in time with the music is worse than an empty one.
 */
class ProviderLyricsTest {

    @Test
    fun `unrelated document hosts fall back to the recording identifier`() {
        val path = "https://lrc.red/s/AA1230000001.ttml"
        val local = BiniLyrics.Hit(lyricsUrl = path)
        assertEquals(path, BiniLyrics.documentUrl(local))
        val other = local.copy(lyricsUrl = "https://fixture.invalid/doc.ttml")
        assertNull(BiniLyrics.documentUrl(other))
        assertEquals(path, BiniLyrics.documentUrl(other.copy(isrc = "AA1230000001")))
        assertNull(BiniLyrics.documentUrl(local.copy(lyricsUrl = "http://lrc.red/s/a.ttml")))
    }

    @Test
    fun `timing survives a competing plain field and empty timing falls back`() {
        val timed = ProviderLyrics.parse("""{"plainLyrics":"x","syncedLyrics":"[00:01.25]x"}""")
        assertEquals(1_250L, timed?.single()?.timeMs)
        assertEquals("x", ProviderLyrics.unwrap("""{"syncedLyrics":" ","plainLyrics":"x"}"""))
    }

    @Test
    fun `a text retry cannot requery video only providers`() {
        val enabled = setOf(LyricsSource.SIMP_MUSIC, LyricsSource.YOUTUBE_MUSIC, LyricsSource.YOUTUBE_TRANSCRIPT)
        assertTrue(LyricsRepository.textSearchSources(enabled).isEmpty())
        assertEquals(setOf(LyricsSource.LRCLIB), LyricsRepository.textSearchSources(enabled + LyricsSource.LRCLIB))
    }

    @Test
    fun `a cancelled provider does not become a track miss`() = runTest {
        val provider = LyricsSource.SIMP_MUSIC
        val events = mutableListOf<String>()
        val result = LyricsRepository.lyrics(
            videoId = "", // No video, no network call.
            title = "x",
            artist = "y",
            durationMs = 0,
            sources = setOf(provider),
            order = listOf(provider, provider),
            onSourceStarted = {
                events.add("start")
                currentCoroutineContext().cancel()
            },
            onSourceResult = { _, _ -> events.add("miss") },
            onSourceCancelled = { events.add("cancel") },
        )
        assertNull(result)
        assertEquals(listOf("start", "cancel"), events)
    }

    @Test
    fun `TTML drops nonfinite negative and overflowing stamps`() {
        for (stamp in listOf("NaN", "Infinity", "1e100ms", "-1s", "-8ms")) {
            assertNull(TtmlLyrics.time(stamp))
        }
        assertEquals(1_250L, TtmlLyrics.time("1.25s"))
        assertEquals(1_250L, TtmlLyrics.time("1250ms"))
    }

    @Test
    fun `timeline leaves room for the playback offset`() {
        val stamp = "[offset:${Long.MAX_VALUE}]\n[00:01.00]"
        assertEquals(1_000L, LrcLib.parseLrc(stamp + "x").single().timeMs)
        assertEquals(1_000L, EnhancedLrc.parse(stamp + "<00:01.00>x").single().timeMs)
        val bad = LyricLineDto(Long.MAX_VALUE, "x")
        val good = LyricLineDto(
            timeMs = 0L, text = "x", sungUntilMs = Long.MAX_VALUE, background = bad,
            words = listOf(LyricWordDto(100L, Long.MAX_VALUE, "x")),
        )
        val normalized = LyricsMatching.normalize(listOf(bad, good)).single()
        assertEquals(100L, normalized.timeMs)
        assertEquals(900L, normalized.endMs)
        assertNull(normalized.background)
        assertNull(normalized.sungUntilMs)
    }

    @Test
    fun `LRC budgets cover expanded timestamps as well as the source text`() {
        val markers = "[00:01.00][00:02.00]"
        assertEquals(listOf(1_000L, 2_000L), LrcLib.parseLrc(markers + "x").map { it.timeMs })
        val repeated = "[00:01.00]".repeat(400) + "<00:01.00>x".repeat(300)
        assertTrue(LrcLib.parseLrc(repeated).isEmpty())
        assertNull(ProviderLyrics.parse(repeated))
    }

    @Test
    fun `each repeated line shifts its word times and keeps the offset`() {
        val raw = "[offset:+125]\n[00:01.00][00:03.00]<00:01.20>A <00:01.50>B<00:01.90>"
        for (lines in listOf(LrcLib.parseLrc(raw), EnhancedLrc.parse(raw), checkNotNull(ProviderLyrics.parse(raw)))) {
            assertEquals(listOf(1125L, 3125L), lines.map { it.timeMs })
            assertEquals(listOf(1325L, 3325L), lines.map { it.words.first().startMs })
            assertEquals(listOf(2025L, 4025L), lines.map { it.endMs })
        }
    }

    // ---- Unwrapping --------------------------------------------------------

    @Test
    fun `a bare string is taken as it stands`() {
        assertEquals("hello", ProviderLyrics.unwrap("hello"))
    }

    @Test
    fun `a single json envelope is opened`() {
        assertEquals("hello", ProviderLyrics.unwrap("""{"lyrics":"hello"}"""))
    }

    @Test
    fun `two envelopes are opened`() {
        // Real: a host that wraps an API response in a convenience envelope.
        val body = """{"data":{"lyrics":"hello"}}"""
        assertEquals("hello", ProviderLyrics.unwrap(body))
    }

    @Test
    fun `a json string holding json is opened twice`() {
        assertEquals("hello", ProviderLyrics.unwrap("""{"data":"{\"lyrics\":\"hello\"}"}"""))
    }

    @Test
    fun `a fenced code block is unwrapped`() {
        val body = "```\nhello\n```"
        assertEquals("hello", ProviderLyrics.unwrap(body))
    }

    @Test
    fun `a byte order mark does not defeat it`() {
        assertEquals("hello", ProviderLyrics.unwrap("\uFEFFhello"))
    }

    @Test
    fun `nothing produces nothing`() {
        assertNull(ProviderLyrics.unwrap("   "))
    }

    // ---- Refusals ----------------------------------------------------------

    @Test
    fun `an ok-false envelope is a refusal rather than a lyric`() {
        // The failure this whole check exists for: the endpoint answered 200 with
        // a body saying it had nothing, and reading it as words put the message
        // on screen.
        assertNull(ProviderLyrics.unwrap("""{"ok":false,"lyrics":"nope"}"""))
    }

    @Test
    fun `an isError envelope is a refusal`() {
        assertNull(ProviderLyrics.unwrap("""{"isError":true,"lyrics":"nope"}"""))
    }

    @Test
    fun `an error field is a refusal`() {
        assertNull(ProviderLyrics.unwrap("""{"error":"quota exceeded","lyrics":"nope"}"""))
    }

    @Test
    fun `an empty error is not a refusal`() {
        // `"error": ""` and `"error": false` are how a healthy host says the
        // field is unused. Refusing those would refuse a working provider.
        assertEquals("hello", ProviderLyrics.unwrap("""{"error":"","lyrics":"hello"}"""))
        assertEquals("hello", ProviderLyrics.unwrap("""{"error":false,"lyrics":"hello"}"""))
    }

    @Test
    fun `a null error is not a refusal`() {
        assertEquals("hello", ProviderLyrics.unwrap("""{"error":null,"lyrics":"hello"}"""))
    }

    // ---- Format sniffing ---------------------------------------------------

    @Test
    fun `ttml is recognised and parsed`() {
        val ttml = """
            <tt xmlns="http://www.w3.org/ns/ttml"><body><div>
            <p begin="00:00:01.000" end="00:00:03.000">first line</p>
            </div></body></tt>
        """.trimIndent()
        val lines = ProviderLyrics.parse(ttml)
        assertEquals(1, lines?.size)
        assertEquals("first line", lines?.first()?.text)
    }

    @Test
    fun `escaped ttml is unescaped before parsing`() {
        // Some hosts return the document as a string *about* a document. Parsing
        // that as TTML finds nothing, and "no lines" reads as "no lyrics".
        val document = "<tt xmlns=\"http://www.w3.org/ns/ttml\"><body><div>" +
            "<p begin=\"00:00:01.000\">first line</p>" +
            "</div></body></tt>"
        val escaped = document
            .replace("<", "&lt;").replace(">", "&gt;").replace("\"", "&quot;")
        val ttml = "{\"ttml\":\"$escaped\"}"
        val lines = ProviderLyrics.parse(ttml)
        assertEquals("first line", lines?.first()?.text)
    }

    @Test
    fun `enhanced lrc is recognised`() {
        val lrc = "[00:00.00]<00:00.00>Hello <00:00.50>world"
        val lines = ProviderLyrics.parse(lrc)
        assertTrue(lines != null && lines.isNotEmpty())
        assertTrue(lines.first().isWordSynced)
    }

    @Test
    fun `plain lrc is recognised`() {
        val lines = ProviderLyrics.parse("[00:00.00]first\n[00:02.00]second")
        assertEquals(2, lines?.size)
        assertEquals("first", lines?.first()?.text)
    }

    @Test
    fun `plain text is accepted with no timing`() {
        val lines = ProviderLyrics.parse("just some words\non two lines")
        assertEquals(2, lines?.size)
        assertTrue(lines?.all { it.timeMs == 0L } == true)
    }

    @Test
    fun `markup that is not ttml is refused rather than rendered`() {
        // Rendering HTML as lyrics is not a degraded answer, it is a wrong one.
        assertNull(ProviderLyrics.parse("<html><body><p>Not found</p></body></html>"))
    }

    @Test
    fun `a prose refusal is refused`() {
        assertNull(ProviderLyrics.parse("lyrics not found"))
        assertNull(ProviderLyrics.parse("Error: quota exceeded"))
    }

    @Test
    fun `lrc metadata tags are not lyrics`() {
        val lines = ProviderLyrics.parse("[ar:Some Artist]\n[ti:Some Title]\n[00:00.00]real line")
        assertEquals(1, lines?.size)
        assertEquals("real line", lines?.first()?.text)
    }

    @Test
    fun `a timed document whose lines are all blank is nothing`() {
        // A shape that is technically valid and has nothing to show.
        assertNull(ProviderLyrics.parse("[00:00.00]\n[00:02.00]  \n"))
    }
}
