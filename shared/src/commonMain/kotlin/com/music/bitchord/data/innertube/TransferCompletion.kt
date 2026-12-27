package com.music.bitchord.data.innertube

import kotlinx.coroutines.Job
import kotlinx.coroutines.flow.MutableStateFlow

/** A Swift checked continuation must also be resumed if a job is cancelled
 * before its coroutine body starts, when neither catch nor finally can run. */
internal class TransferCompletion(private val result: (String?, String?) -> Unit) {
    private val delivered = MutableStateFlow(false)

    fun report(path: String?, error: String?) {
        if (delivered.compareAndSet(false, true)) result(path, error)
    }

    fun observe(job: Job) {
        job.invokeOnCompletion { cause ->
            if (cause != null) report(null, "Download cancelled")
        }
    }
}
