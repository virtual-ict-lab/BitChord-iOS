package com.music.bitchord.data.http

import io.ktor.client.statement.HttpResponse
import io.ktor.client.statement.bodyAsChannel
import io.ktor.http.charset
import io.ktor.utils.io.ByteReadChannel
import io.ktor.utils.io.cancel
import io.ktor.utils.io.charsets.Charsets
import io.ktor.utils.io.core.readText
import io.ktor.utils.io.readAvailable
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.io.Buffer
import kotlinx.io.Source
import kotlinx.io.readByteArray

// Ktor's readRemaining(max) can transfer an already buffered chunk past max.
// Bound each read itself, including the last partial buffer. A probe can stop
// exactly at its boundary and an audio reader can continue on the same channel.
internal suspend fun ByteReadChannel.readBoundedPrefix(maxBytes: Long): Buffer {
    require(maxBytes >= 0)
    val result = Buffer()
    if (maxBytes == 0L) return result
    val chunk = ByteArray(minOf(maxBytes, 16_384L).toInt())
    while (result.size < maxBytes) {
        currentCoroutineContext().ensureActive()
        val requested = minOf(maxBytes - result.size, chunk.size.toLong()).toInt()
        val n = readAvailable(chunk, 0, requested)
        if (n < 0 || (n == 0 && !awaitContent(1))) {
            closedCause?.let { throw it }
            break
        }
        if (n > 0) result.write(chunk, 0, n)
    }
    return result
}

// Use inside HttpStatement.execute. A normal request buffers the entire body
// before the caller can check it. HEAD can announce the size of the resource
// without sending it, so enforce the bound on the bytes actually delivered.
internal suspend fun HttpResponse.boundedBody(limit: Int = 16 * 1024 * 1024): Source {
    require(limit > 0)
    val channel = bodyAsChannel()
    try {
        val body = channel.readBoundedPrefix(limit + 1L)
        check(body.size <= limit) { "HTTP response is too large" }
        return body
    } finally {
        channel.cancel(null)
    }
}

internal suspend fun HttpResponse.boundedText(limit: Int = 16 * 1024 * 1024): String =
    boundedBody(limit).readText(charset() ?: Charsets.UTF_8)

// A cover probe can use a prefix even if the server ignored Range. For an
// ordinary document the caller needs either the whole response or an error.
internal suspend fun HttpResponse.rangeOrDocument(maxBytes: Int): ByteArray {
    if (maxBytes == Int.MAX_VALUE) return boundedBody().readByteArray()
    require(maxBytes >= 0)
    val channel = bodyAsChannel()
    try {
        return channel.readBoundedPrefix(maxBytes.toLong()).readByteArray()
    } finally {
        channel.cancel(null)
    }
}
