package com.music.bitchord.data.innertube

import com.music.bitchord.data.http.HttpStatusException
import com.music.bitchord.data.http.ProbeResult
import com.music.bitchord.data.http.RawHttpBytes

internal const val MAX_RANGED_AUDIO_BYTES = 200L * 1024 * 1024
internal const val MAX_DIRECT_AUDIO_BYTES = 1024L * 1024 * 1024

internal data class MediaByteRange(val start: Long, val end: Long, val total: Long) {
    val length: Long get() = end - start + 1
}

private val contentRangePattern = Regex("""bytes (\d{1,19})-(\d{1,19})/(\d{1,19})""", RegexOption.IGNORE_CASE)

/** Validate byte identity before any of the response is appended to a growing file. */
internal fun mediaContentRange(
    header: String?, offset: Long, knownTotal: Long?, contentLength: Long?, limit: Long,
): MediaByteRange {
    fun invalid(): Nothing = throw InvalidMediaRangeException("Invalid audio Content-Range at $offset")
    val parts = header?.let { contentRangePattern.matchEntire(it.trim()) }?.groupValues ?: invalid()
    val range = MediaByteRange(parts[1].toLongOrNull() ?: invalid(), parts[2].toLongOrNull() ?: invalid(),
        parts[3].toLongOrNull() ?: invalid())
    if (range.start != offset || range.end < offset || range.end >= range.total ||
        range.total > limit || (knownTotal != null && range.total != knownTotal) ||
        (contentLength != null && contentLength != range.length)) invalid()
    return range
}

/** Each validated response is published to the decoder in one write. */
internal fun mediaRangeBytes(offset: Long, chunkSize: Long, declaredLength: Long?, audioPlayback: Boolean): Long {
    val window = when {
        // Keep the larger opening read for muxed video headers and file downloads.
        !audioPlayback -> if (offset == 0L) 128L * 1024 else chunkSize
        // Supply the first frames early, then build a buffer before bulk reads.
        offset < 128L * 1024 -> 64L * 1024
        else -> 2 * offset
    }
    return minOf(window, chunkSize, declaredLength?.let { it - offset } ?: chunkSize)
}

/** Check the declared interval before applying the minimum opening size. A lost
 * first body can be retried at zero without excluding a working media client. */
internal fun validateStreamRange(
    response: RawHttpBytes, offset: Long, wanted: Long, knownTotal: Long?, expectedMimeType: String?,
): Long {
    val total = try {
        validateAppendedRange(response, offset, wanted, knownTotal, expectedMimeType)
    } catch (invalid: InvalidMediaRangeException) {
        if (offset == 0L) throw InvalidFirstMediaRangeException(
            response.status, invalid.message ?: "Invalid first media range")
        throw invalid
    }
    if (offset == 0L) validateFirstMediaRange(response, expectedMimeType)
    return total
}

/** A response must describe the exact bytes being appended, never a full 200 body. */
internal fun validateAppendedRange(
    response: RawHttpBytes, offset: Long, wanted: Long, knownTotal: Long?, expectedMimeType: String? = null,
): Long {
    fun requireRange(condition: Boolean, message: () -> String) { if (!condition) throw InvalidMediaRangeException(message()) }
    if (response.status !in 200..299) throw HttpStatusException(response.status)
    requireRange(response.status == 206) { "Server ignored the audio range at $offset" }
    requireRange(ProbeResult(response.status, response.contentType, true).classify(expectedMimeType) == ProbeVerdict.OK) {
        "Audio range returned an unexpected media type"
    }
    val range = mediaContentRange(response.contentRange, offset, knownTotal, response.contentLength, MAX_RANGED_AUDIO_BYTES)
    requireRange(range.length <= wanted) { "Mismatched audio Content-Range at $offset" }
    val body = response.body
    if (body == null || body.size < range.length) throw IncompleteMediaRangeException(offset)
    requireRange(body.size.toLong() == range.length) { "Mismatched audio Content-Range at $offset" }
    return range.total
}

/** A server may cap a resume request at an earlier byte than the end of the file. */
internal fun directResponseComplete(offset: Long, responseEnd: Long?, total: Long?): Boolean {
    if (responseEnd != null && offset < responseEnd) throw IncompleteMediaRangeException(offset)
    if ((responseEnd != null && offset > responseEnd) || (total != null && offset > total)) {
        throw InvalidMediaRangeException("Audio exceeded its declared size")
    }
    return total == null || offset == total
}

internal class InvalidMediaRangeException(message: String) : Exception(message)
internal class IncompleteMediaRangeException(offset: Long) : Exception("Audio range ended early at $offset")
