package com.music.bitchord.data.sources

import com.music.bitchord.data.sources.module.SharedCalls
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.async
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.test.runTest
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.time.Duration.Companion.minutes

class SharedCallsTest {
    @Test fun cancellationOfTheOnlyWaiterDoesNotCacheAFailure() = runTest {
        val cache = SharedCalls<Int>(5.minutes, backgroundScope)
        val started = CompletableDeferred<Unit>()
        val release = CompletableDeferred<Unit>()
        val finished = CompletableDeferred<Unit>()
        val waiter = async {
            cache.get("key", { "failed request" }) {
                started.complete(Unit)
                release.await()
                finished.complete(Unit)
                Result.failure(IllegalStateException("offline"))
            }
        }
        started.await()
        waiter.cancelAndJoin()
        release.complete(Unit)
        finished.await()
        assertEquals(0, cache.size())
        assertEquals(42, cache.get("key", { "retry" }) { Result.success(42) }.getOrThrow())
    }

    @Test fun refreshJoinsLiveWorkAndAStaleFailureCannotDropItsReplacement() = runTest {
        val cache = SharedCalls<Int>(5.minutes, backgroundScope)
        val started = CompletableDeferred<Unit>()
        val release = CompletableDeferred<Unit>()
        val first = async {
            cache.get("key", { "first" }) {
                started.complete(Unit)
                release.await()
                Result.failure(IllegalStateException("offline"))
            }
        }
        started.await()
        cache.clearCompleted()
        assertEquals(1, cache.size())
        cache.clear()
        assertEquals(7, cache.get("key", { "replacement" }) { Result.success(7) }.getOrThrow())
        release.complete(Unit)
        first.await()
        assertEquals(7, cache.get("key", { "cached result" }) { error("unexpected fetch") }.getOrThrow())
        cache.clearCompleted()
        assertEquals(0, cache.size())
    }
}
