package com.music.bitchord.data.innertube

import com.music.bitchord.data.http.RawHttpBytes
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFails
import kotlin.test.assertFailsWith
import kotlin.test.assertFalse
import kotlin.test.assertTrue

class MediaRangeTest {
    @Test fun audioStartsWithASmallReadAndKeepsTheDecoderFed() {
        // At 512 Kibit/s each 64 KiB costs one second. Do not make the
        // decoder wait for a full megabyte immediately after opening.
        val perSecond = 64L * 1024
        val limit = 1024L * 1024
        var offset = 0L
        repeat(2) {
            val next = mediaRangeBytes(offset, limit, null, audioPlayback = true)
            assertTrue(next in 4096L..perSecond)
            offset += next
        }
        assertTrue(offset >= 128L * 1024)
        assertEquals(limit, mediaRangeBytes(limit, limit, null, audioPlayback = true))
    }

    @Test fun startupRespectsTheRemainingLengthAndClientLimit() {
        val limit = 512L * 1024
        assertEquals(9000L, mediaRangeBytes(0, limit, 9000, audioPlayback = true))
        assertEquals(45L, mediaRangeBytes(10000, limit, 10045, audioPlayback = true))
        assertEquals(limit, mediaRangeBytes(400000, limit, null, audioPlayback = true))
        assertEquals(128L * 1024, mediaRangeBytes(0, limit, null, audioPlayback = false))
        assertEquals(limit, mediaRangeBytes(128L * 1024, limit, null, audioPlayback = false))
    }

    @Test fun contiguousRangesKeepTheSameIdentity() {
        assertEquals(12L, validateAppendedRange(RawHttpBytes(206, ByteArray(8), "audio/mp4", contentRange = "bytes 0-7/12"), 0, 8, null))
        assertEquals(12L, validateAppendedRange(RawHttpBytes(206, ByteArray(4), "audio/mp4", contentRange = "bytes 8-11/12"), 8, 8, 12))
    }
    @Test fun aShortValidRangeCanContinueAtItsActualEnd() {
        assertEquals(100L, validateAppendedRange(RawHttpBytes(206, ByteArray(3), "audio/mp4", contentRange = "bytes 20-22/100"), 20, 8, 100))
    }
    @Test fun ignoredRangesChangedRecordingsAndTruncationAreRejected() {
        for (response in listOf(
            RawHttpBytes(200, ByteArray(8), "audio/mp4"),
            RawHttpBytes(206, ByteArray(8), "audio/mp4", contentRange = "bytes 0-7/100"),
            RawHttpBytes(206, ByteArray(8), "audio/mp4", contentRange = "bytes 20-27/101"),
            RawHttpBytes(206, ByteArray(3), "audio/mp4", contentRange = "bytes 20-27/100"),
            RawHttpBytes(206, ByteArray(9), "audio/mp4", contentRange = "bytes 20-28/100"),
            RawHttpBytes(206, ByteArray(0), "audio/mp4", contentRange = "bytes 20-19/100"),
            RawHttpBytes(206, ByteArray(8), "text/html", contentRange = "bytes 20-27/100"),
        )) assertFails { validateAppendedRange(response, 20, 8, 100) }
    }
    @Test fun unknownLengthCannotBeGuessedFromAShortBody() {
        assertFails { validateAppendedRange(RawHttpBytes(206, ByteArray(4)), 0, 8, null) }
        assertFails { validateAppendedRange(RawHttpBytes(206, ByteArray(4), contentRange = "nonsense"), 0, 8, 100) }
    }

    @Test fun aKnownLengthDoesNotIdentifyTheReturnedBytes() {
        for (range in listOf(null, "bytes 20-27/99999999999999999999", "bytes 20-27/9223372036854775808")) {
            assertFailsWith<InvalidMediaRangeException> {
                validateAppendedRange(RawHttpBytes(206, ByteArray(8), contentRange = range), 20, 8, 100)
            }
        }
        assertFailsWith<InvalidMediaRangeException> {
            validateAppendedRange(RawHttpBytes(206, ByteArray(8), contentRange = "bytes 20-27/100",
                contentLength = 9), 20, 8, 100)
        }
        assertFailsWith<InvalidMediaRangeException> {
            validateAppendedRange(RawHttpBytes(206, ByteArray(8), contentRange = "bytes 0-7/209715201"), 0, 8, null)
        }
    }

    @Test fun aResumeLearnsAndEnforcesAnInitiallyUnknownSize() {
        val range = mediaContentRange("Bytes 10-29/30", 10, null, 20, MAX_DIRECT_AUDIO_BYTES)
        assertEquals(30L, range.total)
        assertEquals(20L, range.length)
        for (header in listOf("bytes 10-9/30", "bytes 10-30/30", "bytes 10-29/1073741825")) {
            assertFailsWith<InvalidMediaRangeException> {
                mediaContentRange(header, 10, null, null, MAX_DIRECT_AUDIO_BYTES)
            }
        }
    }

    @Test fun onlyTruncationOfTheRequestedRecordingCanRetryTheSameOffset() {
        assertFailsWith<IncompleteMediaRangeException> {
            validateAppendedRange(RawHttpBytes(206, ByteArray(3), "audio/mp4",
                contentRange = "bytes 20-27/100"), 20, 8, 100)
        }
        assertFailsWith<InvalidMediaRangeException> {
            validateAppendedRange(RawHttpBytes(206, ByteArray(3), "audio/mp4",
                contentRange = "bytes 21-27/100"), 20, 8, 100)
        }
        assertFailsWith<InvalidMediaRangeException> {
            validateAppendedRange(RawHttpBytes(206, ByteArray(3), "audio/mp4",
                contentRange = "bytes 20-27/101"), 20, 8, 100)
        }
    }

    @Test fun incompleteFirstReadDoesNotRejectTheClient() {
        for (bytes in listOf(null, ByteArray(0), ByteArray(1024))) {
            val response = RawHttpBytes(206, bytes, "audio/mp4", "bytes 0-8191/8192", 8192)
            assertFailsWith<IncompleteMediaRangeException> {
                validateStreamRange(response, 0, 8192, null, "audio/mp4")
            }
        }
        // Even a short body must describe the right recording and starting byte.
        assertFailsWith<InvalidFirstMediaRangeException> {
            validateStreamRange(RawHttpBytes(206, ByteArray(1024), "audio/mp4",
                "bytes 1-8191/8192"), 0, 8192, null, "audio/mp4")
        }
        assertFailsWith<InvalidFirstMediaRangeException> {
            validateStreamRange(RawHttpBytes(206, ByteArray(1024), "audio/mp4",
                "bytes 0-1023/8192"), 0, 8192, null, "audio/mp4")
        }
    }

    @Test fun aLaterRangeStillHasToMatchTheRequestedMediaFamily() {
        assertFailsWith<InvalidMediaRangeException> {
            validateStreamRange(RawHttpBytes(206, ByteArray(8), "video/mp4",
                "bytes 8192-8199/8200"), 8192, 8, 8200, "audio/mp4")
        }
    }

    @Test fun aCappedResumeIsProgressRatherThanATruncatedResponse() {
        assertFalse(directResponseComplete(5000, 5000, 8000))
        assertTrue(directResponseComplete(8000, 8000, 8000))
        assertTrue(directResponseComplete(8000, null, null))
        assertFailsWith<IncompleteMediaRangeException> { directResponseComplete(4999, 5000, 8000) }
        assertFailsWith<InvalidMediaRangeException> { directResponseComplete(5001, 5000, 8000) }
    }
}
