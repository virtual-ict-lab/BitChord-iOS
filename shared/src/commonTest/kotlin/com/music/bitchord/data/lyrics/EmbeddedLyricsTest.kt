package com.music.bitchord.data.lyrics

import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertNull

class EmbeddedLyricsTest {
    private fun littleEndian(value: Int): ByteArray =
        ByteArray(4) { (value ushr (it * 8)).toByte() }

    private fun flac(block: ByteArray): ByteArray =
        "fLaC".encodeToByteArray() + byteArrayOf(4, 0, 0, block.size.toByte()) + block

    @Test
    fun `rejects invalid tag lengths without losing previously validated text`() {
        val text = "LYRICS=x".encodeToByteArray()
        val prefix = littleEndian(0) + littleEndian(2) + littleEndian(text.size) + text
        for (length in listOf(-1, Int.MIN_VALUE, Int.MAX_VALUE, 999)) {
            assertNull(EmbeddedLyrics.fromBytes(flac(littleEndian(length))))
            assertEquals("x", EmbeddedLyrics.fromBytes(flac(prefix + littleEndian(length))))
        }
    }

    @Test
    fun `MP4 media box outside the scanned head terminates the scan`() {
        val header = byteArrayOf(0, 0, 0, 8) + "ftyp".encodeToByteArray()
        val media = littleEndian(Int.MAX_VALUE).reversedArray() + "mdat".encodeToByteArray()
        assertNull(EmbeddedLyrics.fromBytes(header + media))
    }
}
