package com.music.bitchord.data.listentogether

import kotlin.concurrent.Volatile

/**
 * The party socket, as a platform seam.
 *
 * ## Why this is Swift and not Kotlin
 *
 * Ktor's `ktor-client-websockets` is an **empty shell on Darwin** — the artifact
 * resolves, the dependency graph is correct, and the package contains nothing. And
 * the alternative, `NSURLSessionWebSocketTask` through Kotlin/Native's ObjC interop,
 * is a losing fight: `NSMutableURLRequest.setValue(_:forHTTPHeaderField:)` does not
 * resolve under any spelling, and a token has to travel in a header.
 *
 * So it is written in Swift, the way `ModuleJsEngine` and `Http.probe` already are.
 * `URLSessionWebSocketTask` in Swift is short, native, and gives the close code and
 * the ping/pong this protocol actually needs. Nothing is lost: the frames, the
 * reconnect policy and the clock all stay in portable code above this line.
 *
 * ## What the implementation is told, and not asked to decide
 *
 * It is given a base, a code and a token, and it is given a callback. It is *not*
 * asked to parse frames, to apply them, to know what a party is, or to decide when
 * to give up — every one of those is policy, and policy that lives in Swift is
 * policy that cannot be tested without a socket. The one decision it does make is
 * the one only it can: a server close with no frame marks the transport as reconnecting.
 * A protocol bye ends both the session and the reconnect loop.
 */
object PartySocketBridge {

    interface Impl {
        /**
         * Connect and stay connected, reporting each frame as it arrives.
         *
         * Returns immediately; the socket runs until [stop] or until the server
         * ends the session on purpose.
         */
        fun connect(base: String, code: String, token: String, onFrame: FrameCallback)

        fun stop()

        /** Submit an encoded frame to a welcomed socket, returning false if none is ready. */
        fun sendRaw(json: String): Boolean
    }

    fun interface FrameCallback {
        /** A frame as raw JSON, or null when the socket closed without one. */
        fun onFrame(json: String?)
    }

    @Volatile
    private var impl: Impl? = null

    fun setImpl(value: Impl?) {
        impl = value
    }

    val isWired: Boolean get() = impl != null

    /** Open the socket until the coordinator calls [stop] or the server sends a bye. */
    fun connect(base: String, code: String, token: String, onFrame: (String?) -> Unit) {
        impl?.connect(base, code, token, FrameCallback { json -> onFrame(json) })
    }

    fun stop() {
        impl?.stop()
    }

    /** True means locally submitted, before any asynchronous write or server acknowledgement. */
    fun sendRaw(json: String): Boolean = impl?.sendRaw(json) ?: false
}
