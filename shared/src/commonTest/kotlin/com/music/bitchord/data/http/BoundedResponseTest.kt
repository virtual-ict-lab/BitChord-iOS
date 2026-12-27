package com.music.bitchord.data.http

import io.ktor.client.HttpClient
import io.ktor.client.engine.mock.MockEngine
import io.ktor.client.engine.mock.respond
import io.ktor.client.request.prepareRequest
import io.ktor.http.HttpMethod
import io.ktor.http.headersOf
import io.ktor.utils.io.ByteReadChannel
import kotlinx.io.readByteArray
import kotlinx.coroutines.test.runTest
import kotlin.test.Test
import kotlin.test.assertContentEquals
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith

class BoundedResponseTest {
    @Test fun prefixesAreOnlyReturnedForRangeReads() = runTest {
        val client = HttpClient(MockEngine { respond("abcdef") })
        try {
            suspend fun read(limit: Int) = client.prepareRequest("https://example.invalid/image")
                .execute { it.rangeOrDocument(limit).decodeToString() }
            assertEquals("", read(0))
            repeat(20) { assertEquals("abc", read(3)) }
            assertEquals("abcdef", read(6))
            assertEquals("abcdef", read(Int.MAX_VALUE))
            assertFailsWith<IllegalArgumentException> { read(-1) }
        } finally {
            client.close()
        }
    }

    @Test fun bufferedAudioPrefixDoesNotConsumeAByteFromTheNextRead() = runTest {
        val bytes = ByteArray(69_511) { it.toByte() }
        val channel = ByteReadChannel(bytes)
        var offset = 0
        for (length in listOf(0, 1, 4096, 16_385, 513, 65_536)) {
            val end = minOf(bytes.size, offset + length)
            val result = channel.readBoundedPrefix(length.toLong()).readByteArray()
            assertContentEquals(bytes.copyOfRange(offset, end), result)
            offset = end
        }
        assertEquals(0L, channel.readBoundedPrefix(10L).size)
    }

    @Test fun postLimitCountsDeliveredBytesBeforeDecoding() = runTest {
        val client = HttpClient(MockEngine { respond("日本", headers = headersOf("Content-Type", "text/plain; charset=UTF-8")) })
        try {
            suspend fun read(limit: Int) = client.prepareRequest("https://example.invalid/json") {
                method = HttpMethod.Post
            }.execute { it.boundedText(limit) }
            assertEquals("日本", read(6))
            assertFailsWith<IllegalStateException> { read(5) }
        } finally {
            client.close()
        }
    }

    @Test fun exactLimitSucceedsButOversizedXmlIsNeverReturnedTruncated() = runTest {
        val client = HttpClient(MockEngine { respond("<ok/>") })
        try {
            suspend fun read(limit: Int) = client.prepareRequest("https://example.invalid/dav") {
                method = HttpMethod("PROPFIND")
            }.execute { it.boundedText(limit) }
            assertEquals("<ok/>", read(5))
            assertFailsWith<IllegalStateException> { read(4) }
            assertEquals("<ok/>", read(5))
        } finally {
            client.close()
        }
    }

    @Test fun headUsesDeliveredBytesRatherThanResourceLength() = runTest {
        val client = HttpClient(MockEngine { respond("", headers = headersOf("Content-Length", "100000000")) })
        try {
            val text = client.prepareRequest("https://example.invalid/audio") {
                method = HttpMethod.Head
            }.execute { it.boundedText(4) }
            assertEquals("", text)
        } finally {
            client.close()
        }
    }
}
