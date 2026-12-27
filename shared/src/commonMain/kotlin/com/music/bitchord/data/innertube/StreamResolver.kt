package com.music.bitchord.data.innertube
import com.metrolist.innertubex.extraction.StreamResolveException
import com.music.bitchord.data.DebugLog
import com.music.bitchord.data.http.ProbeResult
import com.music.bitchord.data.http.Http
import com.music.bitchord.data.http.RawHttpBytes
import com.music.bitchord.data.http.boundedText
import io.ktor.client.request.preparePost
import io.ktor.client.request.setBody
import io.ktor.http.ContentType
import io.ktor.http.contentType
import kotlinx.coroutines.*
import kotlinx.serialization.json.*
import kotlin.concurrent.atomics.AtomicReference
import kotlin.concurrent.atomics.ExperimentalAtomicApi
import kotlin.time.TimeMark
import kotlin.time.TimeSource
import kotlin.time.Duration.Companion.seconds

/** Maintained upstream extraction, with account-scoped coalescing and short-lived media URLs. */
@OptIn(ExperimentalAtomicApi::class)
object StreamResolver {
    data class ResolvedStream(val url: String, val kbps: Int, val mimeType: String,
                              val headers: Map<String, String>, val loudnessDb: Double? = null,
                              val durationSeconds: Long? = null, val clientName: String = "unknown")
    class PermanentlyUnplayableException(reason: String) : Exception(reason)
    private sealed interface Slot
    private data class Key(val generation: Long, val videoId: String, val maxKbps: Int) : Slot
    private data class Detached(val job: Deferred<ResolvedStream>) : Slot
    private sealed interface Entry
    private class Resolved(val stream: ResolvedStream, val at: TimeMark) : Entry
    private data class Flight(val job: Deferred<ResolvedStream>, val waiters: Int, val isRecovery: Boolean) : Entry
    private class BotBackoff(val generation: Long, val signedIn: Boolean, val until: TimeMark)
    private val entries = CowMap<Slot, Entry>()
    private val failedRecoveries = CowMap<Key, TimeMark>()
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
    internal var extraction: suspend (String, Int) -> ResolvedStream? = { id, ceiling -> UpstreamPlaybackExtractor.extract(id, ceiling) }

    suspend fun resolve(videoId: String, maxKbps: Int = Int.MAX_VALUE, retryAfterFailure: Boolean = false): ResolvedStream? {
        val generation = Innertube.sessionGeneration
        val key = Key(generation, videoId, maxKbps)
        while (true) {
            currentCoroutineContext().ensureActive()
            Innertube.checkSession(generation)
            (entries.snapshot()[key] as? Resolved)?.takeIf { it.at.elapsedNow() < 20.seconds }?.let { return it.stream }
            activeBotCheck(generation)?.let { throw it }
            val candidate = scope.async(start = CoroutineStart.LAZY) {
                Innertube.checkSession(generation)
                activeBotCheck(generation)?.let { throw it }
                val attempt = runCatching { extract(key) }
                currentCoroutineContext().ensureActive()
                Innertube.checkSession(generation)
                if (retryAfterFailure && attempt.isFailure && attempt.exceptionOrNull() !is CancellationException) {
                    failedRecoveries.update { map ->
                        map.entries.removeAll { it.key.generation < generation || it.value.hasPassedNow() }
                        map[key] = TimeSource.Monotonic.markNow() + RECOVERY_SPACING
                    }
                }
                attempt.getOrThrow()
            }
            val entry = entries.update { map ->
                val existing = map[key]
                when {
                    existing is Flight && !existing.job.isCancelled -> existing.copy(waiters = existing.waiters + 1)
                    existing is Resolved && existing.at.elapsedNow() < 20.seconds -> existing
                    else -> {
                        // Only share jobs that can perform an extraction.
                        if (retryAfterFailure && failedRecoveries.snapshot()[key]?.hasNotPassedNow() == true) {
                            return@update null
                        }
                        // Preserve listeners still releasing a previously failed job.
                        if (existing is Flight) map[Detached(existing.job)] = existing
                        Flight(candidate, waiters = 1, isRecovery = retryAfterFailure)
                    }
                }.also { map[key] = it }
            }
            if ((entry as? Flight)?.job !== candidate) candidate.cancel()
            when (entry) {
                null -> throw RecoveryAlreadyAttemptedException()
                is Resolved -> return entry.stream
                is Flight -> try {
                    return awaitFlight(key, entry)
                } catch (error: Throwable) {
                    if (!retryAfterFailure || entry.isRecovery || error is CancellationException ||
                        error is BotCheckException || error is PermanentlyUnplayableException) throw error
                    // A failed ordinary lookup did not spend the recovery attempt.
                }
            }
        }
    }

    private suspend fun awaitFlight(key: Key, selectedFlight: Flight): ResolvedStream {
        val selected = selectedFlight.job
        try {
            val stream = selected.await()
            Innertube.checkSession(key.generation)
            entries.update { map ->
                // A refresh can detach this extraction while its callers are resuming.
                if ((map[key] as? Flight)?.job !== selected) return@update
                if (map.size >= 32) map.entries.removeAll { it.value is Resolved }
                map[key] = Resolved(stream, TimeSource.Monotonic.markNow())
            }
            return stream
        } finally {
            val abandoned = entries.update { map ->
                val slot = if ((map[key] as? Flight)?.job === selected) key else Detached(selected)
                val flight = map[slot] as? Flight ?: return@update null
                if (flight.waiters == 1) {
                    map.remove(slot)
                    flight.job
                } else {
                    map[slot] = flight.copy(waiters = flight.waiters - 1)
                    null
                }
            }
            abandoned?.cancel()
        }
    }

    private suspend fun extract(key: Key): ResolvedStream {
        val signedIn = Innertube.cookie != null
        try {
            // The first bounded media range validates the URL and supplies the first audio bytes.
            return extraction(key.videoId, key.maxKbps) ?: error("No playable stream for ${key.videoId}")
        } catch (e: CancellationException) {
            throw e
        } catch (e: Throwable) {
            Innertube.checkSession(key.generation)
            val challenged = isBotChecked(key.videoId, signedIn, e)
            currentCoroutineContext().ensureActive()
            Innertube.checkSession(key.generation)
            if (challenged) throw rememberBotCheck(key.generation, signedIn, e)
            throw e
        }
    }

    internal class RecoveryAlreadyAttemptedException : IllegalStateException("Audio lookup recovery already attempted")

    class BotCheckException(signedIn: Boolean, cause: Throwable? = null) : IllegalStateException(
        if (signedIn) "YouTube asks this network to confirm it is not a bot, even signed in"
        else "YouTube asks this network to sign in to confirm it is not a bot",
        cause,
    )
    private val botBackoff = AtomicReference<BotBackoff?>(null)
    private val BOT_CHECK_BACKOFF = 120.seconds
    private val RECOVERY_SPACING = 60.seconds

    private fun activeBotCheck(generation: Long): BotCheckException? =
        botBackoff.load()?.takeIf { it.generation == generation && it.until.hasNotPassedNow() }
            ?.let { BotCheckException(it.signedIn) }

    private suspend fun isBotChecked(videoId: String, signedIn: Boolean, failure: Throwable): Boolean {
        val attempts = (failure as? StreamResolveException)?.diagnostics?.attempts.orEmpty()
            .filterNot { it.outcome.startsWith("selection:") }
        if (attempts.isNotEmpty() && attempts.all { it.botVerificationRequired }) return true
        // An anonymous check only says how YouTube treated a guest request.
        if (signedIn || attempts.any { it.outcome != "playability:LOGIN_REQUIRED" }) return false
        return anonymousProbeSaysBot(videoId)
    }

    private fun rememberBotCheck(generation: Long, signedIn: Boolean, cause: Throwable): BotCheckException {
        val next = BotBackoff(generation, signedIn, TimeSource.Monotonic.markNow() + BOT_CHECK_BACKOFF)
        while (true) {
            val current = botBackoff.load()
            if (current != null && (current.generation > generation ||
                    current.generation == generation && current.until.hasNotPassedNow())) break
            if (botBackoff.compareAndSet(current, next)) {
                DebugLog.w("YouTube requested verification; pausing resolution for ${BOT_CHECK_BACKOFF.inWholeSeconds}s")
                break
            }
        }
        // Only the track that actually made the request owns these diagnostics.
        return BotCheckException(signedIn, cause)
    }

    private suspend fun anonymousProbeSaysBot(videoId: String): Boolean {
        val reason = try {
            val body = Http.client.preparePost("https://www.youtube.com/youtubei/v1/player?prettyPrint=false") {
                contentType(ContentType.Application.Json)
                setBody(buildJsonObject {
                    put("videoId", videoId)
                    putJsonObject("context") {
                        putJsonObject("client") {
                            put("clientName", "ANDROID_VR")
                            put("clientVersion", "1.65.10")
                            put("androidSdkVersion", 32)
                            put("hl", "en")
                        }
                    }
                }.toString())
            }.execute { it.boundedText() }
            (Json.parseToJsonElement(body).jsonObject["playabilityStatus"] as? JsonObject)
                ?.get("reason")?.jsonPrimitive?.contentOrNull.orEmpty()
        } catch (e: CancellationException) {
            throw e
        } catch (_: Throwable) {
            return false
        }
        return reason.contains("not a bot", ignoreCase = true)
    }

    fun onSessionChanged() {
        val active = entries.update { map ->
            map.values.filterIsInstance<Flight>().map { it.job }.also { map.clear() }
        }
        active.forEach { it.cancel() }
        botBackoff.store(null)
        failedRecoveries.update { it.clear() }
        DebugLog.d("session changed; cleared upstream resolver flights and media URLs")
    }
    fun forgetPlaybackUrl(videoId: String, invalidateInFlight: Boolean = true) {
        forgetPlaybackUrl(videoId, Innertube.sessionGeneration, invalidateInFlight)
    }

    private fun forgetPlaybackUrl(videoId: String, generation: Long, invalidateInFlight: Boolean) {
        entries.update { map ->
            val keys = map.keys.filterIsInstance<Key>().filter { it.videoId == videoId && it.generation == generation }
            for (key in keys) {
                if (!invalidateInFlight && map[key] is Flight) continue
                // Existing listeners keep their request. Cancelling it here could
                // make them start error recovery and invalidate the replacement.
                val flight = map.remove(key) as? Flight ?: continue
                map[Detached(flight.job)] = flight
            }
        }
    }

    fun onPlaybackRefused(url: String, responseCode: Int) {
        if (responseCode !in setOf(403, 404, 410)) return
        entries.update { map -> map.entries.removeAll { (it.value as? Resolved)?.stream?.url == url } }
        UpstreamPlaybackExtractor.onRefused(url)
        DebugLog.w("served media URL refused; next resolution will use fresh upstream extraction")
    }
    fun onFirstRangeRejected(url: String, responseCode: Int, excludeClient: Boolean) {
        entries.update { map -> map.entries.removeAll { (it.value as? Resolved)?.stream?.url == url } }
        UpstreamPlaybackExtractor.onRefused(url, excludeClient = excludeClient)
        DebugLog.w("first media range rejected (HTTP $responseCode); retrying upstream extraction")
    }
    internal class AudioFormat(
        val url: String?,
        val signatureCipher: String?,
        val mimeType: String,
        val kbps: Int,
    )

    /** Playable renditions within the selected data budget, ranked by codec tier.
     * Broken cipher solving makes unciphered formats preferable within that
     * budget; it never authorizes silently downloading an over-budget stream.
     */
    internal fun rankForPlayback(response: JsonObject, maxKbps: Int, signatureBroken: Boolean = SignatureSolver.isBroken): List<AudioFormat> {
        val within = audioFormats(response).filter {
            (it.kbps > 0 && it.kbps <= maxKbps) || (it.kbps == 0 && maxKbps == Int.MAX_VALUE)
        }
        val uncipheredFirst = compareByDescending<AudioFormat> { it.url != null }
        val fidelity = compareByDescending<AudioFormat> {
            if (it.mimeType.contains("opus", ignoreCase = true) && it.kbps >= 128) 2
            else if (it.kbps >= 192) 2 else if (it.kbps >= 96) 1 else 0
        }.thenByDescending { it.mimeType.contains("opus", ignoreCase = true) }
            .thenByDescending { it.kbps }.then(uncipheredFirst)
        return within.sortedWith(if (signatureBroken) uncipheredFirst.then(fidelity) else fidelity)
    }

    private fun audioFormats(response: JsonObject): List<AudioFormat> {
        val streamingData = response["streamingData"] as? JsonObject ?: return emptyList()
        val adaptive = (streamingData["adaptiveFormats"] as? JsonArray).orEmpty()
        val legacy = (streamingData["formats"] as? JsonArray).orEmpty()
        return (adaptive + legacy).filterIsInstance<JsonObject>().mapNotNull { it.toAudioFormat() }
    }

    /**
     * How many formats the response held, playable or not.
     *
     * For the line that says what a client did *not* give us. Counting the audio
     * entries here would make the number agree with the filter and say nothing; the
     * useful number is what arrived.
     */
    private fun countFormats(response: JsonObject): Int {
        val streamingData = response["streamingData"] as? JsonObject ?: return 0
        val adaptive = (streamingData["adaptiveFormats"] as? JsonArray).orEmpty()
        val legacy = (streamingData["formats"] as? JsonArray).orEmpty()
        return adaptive.size + legacy.size
    }

    /**
     * Audio-only, or muxed MP4 that still carries AAC — the remaining guest format
     * when adaptive audio is SABR-only.
     */
    private fun JsonObject.toAudioFormat(): AudioFormat? {
        val mime = (get("mimeType") as? JsonPrimitive)?.contentOrNull ?: return null
        val audioOnly = mime.startsWith("audio/")
        val muxedAac = mime.startsWith("video/mp4") && mime.contains("mp4a", ignoreCase = true)
        if (!audioOnly && !muxedAac) return null
        // AAC and Opus are both supported by the Apple native decoder.
        val url = (get("url") as? JsonPrimitive)?.contentOrNull?.takeIf { it.isNotBlank() }
        val cipher = (get("signatureCipher") as? JsonPrimitive)?.contentOrNull
            ?: (get("cipher") as? JsonPrimitive)?.contentOrNull
        if (url == null && cipher == null) return null
        val bps = (get("bitrate") as? JsonPrimitive)?.intOrNull ?: 0
        return AudioFormat(url, cipher, mime, (bps / 1000).coerceAtLeast(0))
    }

}

/** Reject ignored Range requests: accepting a bounded 200 body would truncate audio. */
internal fun validateFirstMediaRange(response: RawHttpBytes, expectedMimeType: String? = null): ByteArray {
    val bytes = response.body ?: ByteArray(0)
    val verdict = ProbeResult(
        status = response.status,
        contentType = response.contentType,
        bodyArrived = bytes.isNotEmpty(),
    ).classify(expectedMimeType)
    if (response.status != 206 || verdict != ProbeVerdict.OK || bytes.size < MIN_FIRST_RANGE_BYTES) {
        throw InvalidFirstMediaRangeException(response.status,
            "Invalid first media range: HTTP ${response.status}, content-type ${response.contentType ?: "missing"}"
        )
    }
    return bytes
}

internal const val MIN_FIRST_RANGE_BYTES = 4 * 1024
internal class InvalidFirstMediaRangeException(val responseCode: Int, message: String) : Exception(message)

@OptIn(ExperimentalAtomicApi::class)
private class CowMap<K : Any, V : Any> {

    private val ref = AtomicReference<Map<K, V>>(emptyMap())

    fun snapshot(): Map<K, V> = ref.load()

    fun <R> update(block: (MutableMap<K, V>) -> R): R {
        while (true) {
            val current = ref.load()
            val next = LinkedHashMap(current)
            val result = block(next)
            if (ref.compareAndSet(current, next)) return result
        }
    }

}
