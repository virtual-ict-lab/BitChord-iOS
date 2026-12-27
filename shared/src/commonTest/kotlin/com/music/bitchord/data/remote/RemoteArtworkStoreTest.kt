package com.music.bitchord.data.remote

import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.async
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.test.runTest
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertNull

class RemoteArtworkStoreTest {
    private val url = "https://dav.example/Music/track.flac"
    private val one = EmbeddedArt.Picture(byteArrayOf(1), "image/png")
    private val two = EmbeddedArt.Picture(byteArrayOf(2), "image/png")

    @Test
    fun accountChangeDoesNotReuseAnImageOrAnOutstandingRequest() = runTest {
        val previous = Any()
        val current = Any()
        val release = CompletableDeferred<Unit>()
        val reading = async(start = CoroutineStart.UNDISPATCHED) {
            RemoteArtworkStore.resolve(url, previous) { release.await(); one }
        }
        assertEquals(two, RemoteArtworkStore.resolve(url, current) { two })
        release.complete(Unit)
        assertEquals(one, reading.await())
        RemoteArtworkStore.clearScope(previous)
        assertEquals(two, RemoteArtworkStore.resolve(url, current) { error("Expected a cache hit") })
        RemoteArtworkStore.clear()
    }

    @Test
    fun clearReleasesWaitersAndPreventsLateReinsertion() = runTest {
        val account = Any()
        val release = CompletableDeferred<Unit>()
        val reading = async(start = CoroutineStart.UNDISPATCHED) {
            RemoteArtworkStore.resolve(url, account) { release.await(); one }
        }
        val waiting = async(start = CoroutineStart.UNDISPATCHED) {
            RemoteArtworkStore.resolve(url, account) { error("Expected the first reader") }
        }
        RemoteArtworkStore.clear()
        assertNull(waiting.await())
        assertEquals(two, RemoteArtworkStore.resolve(url, account) { two })
        release.complete(Unit)
        assertNull(reading.await())
        assertEquals(two, RemoteArtworkStore.resolve(url, account) { error("Expected a cache hit") })
        RemoteArtworkStore.clear()
    }

    @Test
    fun cancellationOfTheReaderAllowsAnotherAttempt() = runTest {
        val account = Any()
        val reading = async(start = CoroutineStart.UNDISPATCHED) {
            RemoteArtworkStore.resolve(url, account) { kotlinx.coroutines.awaitCancellation() }
        }
        val waiting = async(start = CoroutineStart.UNDISPATCHED) {
            RemoteArtworkStore.resolve(url, account) { error("Expected the first reader") }
        }
        reading.cancelAndJoin()
        assertNull(waiting.await())
        assertEquals(two, RemoteArtworkStore.resolve(url, account) { two })
        RemoteArtworkStore.clear()
    }
}
