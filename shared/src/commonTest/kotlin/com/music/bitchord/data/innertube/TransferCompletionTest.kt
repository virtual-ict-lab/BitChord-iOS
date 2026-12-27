package com.music.bitchord.data.innertube

import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.launch
import kotlinx.coroutines.test.runTest
import kotlin.test.Test
import kotlin.test.assertEquals

class TransferCompletionTest {
    @Test fun cancellationBeforeTheJobStartsReleasesTheWaiter() = runTest {
        val replies = mutableListOf<String?>()
        val completion = TransferCompletion { _, message -> replies += message }
        val job = launch(start = CoroutineStart.LAZY) { completion.report("path", null) }
        completion.observe(job)
        job.cancel()
        job.join()
        assertEquals(1, replies.size)
        assertEquals("Download cancelled", replies.single())
    }

    @Test fun cancellationAfterCompletionDoesNotResumeTwice() = runTest {
        val replies = mutableListOf<String?>()
        val completion = TransferCompletion { value, _ -> replies += value }
        val job = launch(start = CoroutineStart.LAZY) { }
        completion.observe(job)
        completion.report("path", null)
        job.cancel()
        job.join()
        assertEquals(1, replies.size)
        assertEquals("path", replies.single())
    }
}
