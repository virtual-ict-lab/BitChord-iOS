package com.music.bitchord.data

import kotlin.concurrent.Volatile

/**
 * One place every diagnostic line goes through, so log output can be filtered
 * by tag and silenced wholesale.
 *
 * Upstream has two of these — [DebugLog] for ordinary call sites and
 * `TrackLog` for the playback/resolve path, where a Copy Log reader depends on
 * the output so it cannot be compiled out of a release build. The Apple port
 * has no log reader, so one object covers both jobs: the tag is the join key
 * that makes the output filterable, and [enabled] is the switch that makes it
 * silenceable.
 *
 * Deliberately not an `expect`/`actual` pair — there is no platform to
 * abstract. Kotlin/Native's `println` already reaches stderr on both iOS and
 * macOS, and on macOS `Console.app` picks it up under the process name.
 */
object DebugLog {

    const val TAG = "BitChord"

    /** The host may opt in for debugging. Release builds start silent. */
    @Volatile
    var enabled: Boolean = false

    private val credentialField = Regex(
        """(?i)(?:authorization|cookie|(?:access_|refresh_|id_)?token|SAPISID|SID|HSID|sp_dc|password|api[_-]?key|client_secret|x-[\w-]+-(?:token|key))["']?\s*[:=]|\bbearer\s+""",
    )
    private val webAddress = Regex("""(?i)(?:https?|wss?|file)://[^\s"<>]+""")
    private val privatePath = Regex("""/(?:Users|private|var|home|Volumes)/.*""")

    internal fun sanitize(message: String): String =
        message.take(32_768).lineSequence().joinToString(" ") { line ->
            if (credentialField.containsMatchIn(line)) "<credential redacted>"
            else line.replace(webAddress, "<URL redacted>").replace(privatePath, "<path redacted>")
        }

    fun d(message: String) {
        if (enabled) println("[$TAG] ${sanitize(message)}")
    }

    fun w(message: String) {
        if (enabled) println("[$TAG][warn] ${sanitize(message)}")
    }

    fun w(message: String, error: Throwable) {
        if (enabled) println("[$TAG][warn] ${sanitize(message)}: ${error::class.simpleName}")
    }

    fun e(message: String, error: Throwable) {
        if (enabled) println("[$TAG][error] ${sanitize(message)}: ${error::class.simpleName}")
    }
}
