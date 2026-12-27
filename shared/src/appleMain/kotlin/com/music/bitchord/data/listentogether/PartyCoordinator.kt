package com.music.bitchord.data.listentogether

import kotlin.concurrent.Volatile
import com.music.bitchord.BuildDefaults
import com.music.bitchord.data.settings.AppSettings
import com.music.bitchord.data.settings.InstallId
import io.ktor.client.HttpClient
import io.ktor.client.engine.darwin.Darwin
import io.ktor.client.plugins.HttpTimeout
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull

/**
 * The one place a Listen Together session is owned.
 *
 * ## What this owns, and why it is one object
 *
 * The parts underneath are portable and separately tested — the clock, the server
 * choice, the protocol, the state machine, the drift policy. What they do not own is
 * the three things that need a [CoroutineScope] and an [HttpClient], and that is
 * here. But the reason this is *one* object rather than a service the views construct
 * is the part that matters: **there is exactly one party session, one socket and one
 * clock on a device.**
 *
 * The port had it otherwise — a session and a socket in here, and a second session,
 * a second socket and a second clock in the player binding — and the two would race
 * for the same transport, with whichever was started last silently winning. Nothing
 * in the port would have said so. The player binding is now a *reader* of
 * [session]; it never opens a socket and never holds state of its own.
 *
 * ## Why the lifetime is not a view's
 *
 * A party's lifetime is the listener's. Rotating a Mac window, a sheet being
 * dismissed, the Listen Together screen being one tab among four — none of those end
 * it, and most of what listening together looks like is the screen being somewhere
 * else. A scope owned by a view would end the party every time the listener glanced
 * at their library.
 *
 * ## Why the REST calls throw rather than return a [Result]
 *
 * Because `Result` does not survive the trip to Swift. Kotlin/Native exports a
 * suspend function as a completion handler, but `Result<T>` arrives as an opaque
 * boxed object with no header, no protocol and no `getOrNull` — so every one of
 * these calls was callable and useless from the one place that has to call them. A
 * throwing suspend function arrives as `(T?, NSError?)`, which is exactly the shape
 * Swift already understands. The cost is that the error arrives as an `NSError`
 * rather than as a typed value, which is why [PartyException] keeps the machine-
 * readable code and the status on it.
 *
 * ## Why every one of them is annotated `@Throws`
 *
 * Because a Kotlin/Native function only turns a thrown exception into an `NSError` if
 * it declares that it throws, and a function that throws without saying so does
 * something much worse than fail: the exception crosses the Objective-C boundary as
 * an *unexpected* one and the process is terminated. A party that is full — the single
 * most ordinary refusal this feature has — would have taken the app down with it.
 *
 * So `@Throws(PartyException::class, CancellationException::class)` below is not
 * decoration. It is the difference between "the party is full" appearing in a text
 * field and the app disappearing. `CancellationException` is listed because Kotlin
 * requires it on a suspending function's `@Throws`, and it is the right thing to
 * declare anyway: a listener who walks out of the screen cancels the join.
 */
object PartyCoordinator {

    // ---- What the platform provides ----------------------------------------

    private val scope = CoroutineScope(SupervisorJob())

    /** One client, not one per call: each would bring its own connection pool. */
    private val client = HttpClient(Darwin) {
        // Party servers are independently configured. Keep account cookies out
        // and require the preview, membership and leave requests to stay put.
        followRedirects = false
        engine {
            configureSession {
                HTTPShouldSetCookies = false
                HTTPCookieStorage = null
                URLCache = null
            }
        }
        install(HttpTimeout) {
            requestTimeoutMillis = ServerSelection.DEFAULT_SERVER_TIMEOUT_MS
        }
    }

    private val api = PartyClient(scope = scope, client = client, localNowMs = { localNowMs() })

    /**
     * Monotonic local milliseconds with an arbitrary origin.
     *
     * Apple supplies a continuous clock so system sleep does not change the
     * offset measured against the server.
     *
     * The default is zero rather than a guess, so a platform that forgets to set it
     * gets a clock that measures nothing and says so — which is visibly wrong — rather
     * than one that measures against a wall clock and is wrong by however much the
     * network has moved since.
     */
    @Volatile
    var localNowMs: () -> Long = { 0L }

    /**
     * Told whenever anything a screen can see has changed.
     *
     * A callback rather than an exposed [StateFlow] because SwiftUI cannot observe a
     * `StateFlow`: it is not an `Observable`, and there is no subscription a Swift
     * view can make. So the one object that owns the state pushes it out, and the
     * Swift side stores it on a `@Observable` holder. This is the same shape as every
     * other Kotlin-to-Swift bridge in this app.
     */
    @Volatile
    var onStateChanged: ((PartyState) -> Unit)? = null

    // ---- State --------------------------------------------------------------

    private val _session = PartySession()
    private val membershipChanges = Mutex()

    @Volatile
    var switchingRooms: Boolean = false
        private set

    /** The party, as this device understands it. The one session. */
    val session: PartySession get() = _session

    /** The same thing as a flow, for portable callers that collect it. */
    val state: StateFlow<PartyState> get() = _session.state

    private val _server = MutableStateFlow(ServerChoice("", ServerConnection.Unconfigured))
    val server: StateFlow<ServerChoice> = _server.asStateFlow()

    /**
     * Whether a call is in flight.
     *
     * Every screen that offers a button which reaches the server needs to know to
     * disable it, and "the button did nothing" is the alternative.
     */
    private val _busy = MutableStateFlow(false)
    val busy: StateFlow<Boolean> = _busy.asStateFlow()
    private var activeCalls = 0

    /** The last thing that went wrong, for a screen to show rather than a spinner. */
    private val _lastError = MutableStateFlow<String?>(null)
    val lastError: StateFlow<String?> = _lastError.asStateFlow()

    /**
     * The party this device is in.
     *
     * Public because it holds the **token**, which is the credential for the socket
     * and the only thing that makes this device's membership real. The token is never
     * displayed and never leaves the process.
     */
    @Volatile
    var membership: PartyMembership? = null
        private set

    // ---- The listener's own settings ---------------------------------------

    /**
     * The server this device talks to.
     *
     * Read from the settings tier on every access rather than cached, so that a
     * listener who edits the address on the server sheet sees it take effect on the
     * next resolve without this object having to be told it changed.
     */
    private fun configuredServer(): String = AppSettings.listenTogetherServer.value

    /** The address to offer as the default in the server field. */
    fun defaultServer(): String {
        val entered = configuredServer()
        return if (entered.isNotEmpty()) entered else BuildDefaults.LISTEN_TOGETHER_SERVER
    }

    /**
     * Whether an address is usable, and what is wrong with it if not.
     *
     * A sentence rather than an enum name, because this string is shown in a text
     * field's footer and a SwiftUI view cannot switch over a Kotlin sealed hierarchy
     * without a bridge per case. Null when it is fine.
     */
    fun serverProblem(raw: String): String? = when (val result = ServerUrl.parseAndNormalize(raw)) {
        is ServerUrlValidationResult.Valid ->
            if (result.normalizedUrl.isEmpty() && BuildDefaults.LISTEN_TOGETHER_SERVER.isEmpty()) {
                "Enter a server address to use Listen Together."
            } else null

        is ServerUrlValidationResult.Invalid -> when (result.error) {
            ServerUrlError.Whitespace -> "That address contains a space."
            ServerUrlError.InvalidScheme -> "Only http and https addresses work."
            ServerUrlError.InvalidHost -> "That does not look like a server address."
            ServerUrlError.InvalidPort -> "That port number is not valid."
            ServerUrlError.InvalidPath -> "That address cannot contain a . or .. path."
            ServerUrlError.HasQuery -> "Remove the ? and everything after it."
            ServerUrlError.HasFragment -> "Remove the # and everything after it."
        }
    }

    /** Probe the draft address without changing the saved preference or the active room. */
    suspend fun testServer(address: String): ServerChoice {
        val entered = address.trim()
        val builtIn = if (entered.isEmpty()) BuildDefaults.LISTEN_TOGETHER_SERVER else ""
        return ServerSelection.resolve(entered, builtIn) { base, timeoutMs -> api.probe(base, timeoutMs) }
    }

    /** Test the selected address. A custom server is never redirected to the public one. */
    suspend fun resolveServer() = whileBusy {
        val entered = configuredServer()
        val choice = testServer(entered)
        if (configuredServer() != entered) return@whileBusy
        _server.value = choice
        // Keep an empty preference following the build default. Canonicalize
        // only a custom address that is still selected when the probe returns.
        if (entered.isNotEmpty() && choice.base.isNotEmpty() && configuredServer() == entered) {
            AppSettings.setListenTogetherServer(choice.base)
        }
    }

    // ---- Joining and leaving ----------------------------------------------

    private suspend inline fun <T> changeMembership(
        switching: Boolean = false,
        crossinline change: suspend () -> T,
    ): T = withContext(Dispatchers.Main.immediate) {
        // The platform socket also delivers frames on the main actor.
        membershipChanges.withLock {
            switchingRooms = switching && membership != null
            try {
                change()
            } finally {
                switchingRooms = false
            }
        }
    }

    /**
     * Start a party, and join it as host.
     *
     * @throws PartyException if the server refuses, or cannot be reached
     */
    @Throws(PartyException::class, CancellationException::class)
    suspend fun create(nickname: String, autoplay: Boolean, maxMembers: Int = 5): PartyMembership = changeMembership(switching = true) {
        call {
            val identity = identity(nickname)
            val serverBase = base()
            val result = api.create(serverBase, identity.userId, identity.deviceId, identity.displayName, identity.avatarUrl, autoplay, maxMembers)
            leaveForSwitch()
            attachMembership(result, serverBase)
            result
        }
    }

    /**
     * Join an existing party by its code.
     *
     * Keep the current room until the new one accepts this device.
     */
    @Throws(PartyException::class, CancellationException::class)
    suspend fun join(code: String, nickname: String, expectedServer: String? = null): PartyMembership = changeMembership(switching = true) {
        call {
            // A code is scoped to one server. Re-check inside the membership
            // lock in case another window changed the address after preview.
            val selected = base()
            if (expectedServer != null && ServerUrl.parseAndNormalize(expectedServer).normalizedOrNull != selected) {
                throw PartyException(400, "bad_invite", "That is not a party invite.")
            }
            joinRoom(code, nickname, selected)
        }
    }

    private suspend fun joinRoom(code: String, nickname: String, serverBase: String, rememberServer: Boolean = false): PartyMembership {
        val requested = code.trim()
        val previousServer = configuredServer()
        val current = membership
        // Reopening the current invite must not give up the host's slot.
        if (current != null && _session.serverBase == serverBase && api.sameCode(current.code, requested)) {
            return current
        }
        val identity = identity(nickname)
        val started = localNowMs()
        val result = api.join(
            serverBase, requested, identity.userId, identity.deviceId, identity.displayName, identity.avatarUrl,
        )
        val latency = (localNowMs() - started).coerceAtLeast(0)
        leaveForSwitch()
        if (rememberServer && configuredServer() == previousServer && serverBase != base()) {
            AppSettings.setListenTogetherServer(serverBase)
            _server.value = ServerChoice(serverBase, ServerConnection.CustomOnline(latency))
        }
        attachMembership(result, serverBase)
        return result
    }

    /**
     * Join from an invite link, using the server it names when it names one.
     *
     * The link's server wins over everything else, including the address the listener
     * has configured, and including the built-in one. An invalid explicit server
     * never falls back to a different room with the same code.
     */
    @Throws(PartyException::class, CancellationException::class)
    suspend fun joinInvite(link: String, nickname: String): PartyMembership = changeMembership(switching = true) {
        val invite = JamInviteLink.parseInvite(link)
            ?: throw PartyException(null, "bad_invite", "That is not a party invite.")
        val target = ServerSelection.switchTarget(
            inviteServer = invite.serverUrl,
            customServer = configuredServer(),
            idleServer = base(),
        )
        call { joinRoom(invite.code, nickname, target, rememberServer = invite.serverUrl != null) }
    }

    /**
     * Look a party up without joining it.
     *
     * Used to show who is in a party and whether there is room *before* a device slot
     * is committed, which is the difference between a listener being told a party is
     * full and being refused after tapping Join.
     *
     * @throws PartyException if the code is not one, or the server cannot be reached
     */
    @Throws(PartyException::class, CancellationException::class)
    suspend fun preview(code: String, server: String?): PartyPreview = call {
        api.preview(server ?: base(), code.trim())
    }

    /**
     * Leave the party this device is in, and tell the server.
     *
     * Local teardown happens whether or not the call succeeds: a listener who has
     * walked out of the room should be out of the room on this device regardless of
     * whether a LAN router heard them. The server forgets an abandoned membership on
     * its own, so a failed leave is a stale slot rather than a lasting one.
     */
    @Throws(PartyException::class, CancellationException::class)
    suspend fun leave() = changeMembership {
        call { leaveCurrentRoom() }
    }

    private suspend fun leaveForSwitch() {
        if (membership == null) return
        try {
            withTimeoutOrNull(ServerSelection.HEALTH_TIMEOUT_MS) { leaveCurrentRoom() }
        } catch (_: PartyException) {
            // Local teardown already happened. The old server expires the slot.
        }
    }

    private suspend fun leaveCurrentRoom() {
        val current = membership
        val serverBase = _session.serverBase
        disconnect()
        if (current != null) api.leave(serverBase, current.code, current.token)
    }

    /**
     * The shareable link for the party this device is in.
     *
     * A `bitchord://` link rather than the server's web invite, because the listener
     * is inviting people who have the app: the link opens straight into the join
     * sheet. The server is carried in the link, so the people it reaches do not have
     * to have configured a server of their own to find the party.
     */
    fun inviteLink(): String? {
        val code = membership?.code ?: return null
        return JamInviteLink.appLink(code, _session.serverBase)
    }

    // ---- The socket --------------------------------------------------------

    /**
     * Open the socket for [party] and stay in it until it ends.
     *
     * Every frame goes through [PartySession.apply], and the three things that are
     * true of a frame rather than of the state are done here: a pong measures the
     * clock, a queue the session does not hold is asked for again, and a `bye` ends
     * the session rather than the socket.
     */
    private fun attachMembership(party: PartyMembership, base: String) {
        membership = party
        _session.begin(serverBase = base, code = party.code)
        publish()
        PartySocketBridge.connect(base, party.code, party.token) { json ->
            if (membership === party) {
                if (json == null) {
                    _session.socketDisconnected()
                    publish()
                } else {
                    onFrame(json)
                }
            }
        }
    }

    private fun onFrame(json: String) {
        val decoded = PartyFrameCodec.decode(json) ?: return
        val frame = if (decoded is PartyFrame.Welcome && !api.matchesWelcome(membership ?: return, decoded)) {
            // Do not adopt controls or a queue from a different membership.
            PartyFrame.Bye(reason = "That is not a party invite.")
        } else decoded
        if (frame is PartyFrame.Pong) {
            _session.recordPong(frame.clientMs, frame.serverMs, localNowMs())
        }
        val applied = _session.apply(frame)
        // Queue snapshots are readable even when only the host can control playback.
        if (_session.current.needsQueueRefetch && askForQueue()) _session.queueRefetchSent()
        if (applied is PartySession.Applied.Left) {
            // A `bye` is a decision, so the membership goes with it. The token is for
            // a session that has ended, and keeping it would leave a credential lying
            // around for a party this device is no longer in.
            membership = null
            PartySocketBridge.stop()
        }
        publish()
    }

    /** End the socket and the session, and forget the membership. */
    fun disconnect() {
        membership = null
        PartySocketBridge.stop()
        _session.reset()
        publish()
    }

    // ---- Controls ----------------------------------------------------------

    /**
     * Send a control, if this device is allowed to.
     *
     * The one gate every control goes through, and the reason is a control that
     * appears to work and does nothing: the party-wide "host only" setting is known
     * here, so a device that is not allowed to drive the music can say so rather
     * than send a frame the server will refuse. The server enforces the same rule —
     * this is what the app *shows*, not what makes it true.
     */
    private fun send(frame: PartyOutgoing): Boolean {
        if (!_session.current.canSend(frame)) return false
        return PartySocketBridge.sendRaw(PartyOutgoingCodec.encode(frame))
    }

    fun play(): Boolean = send(PartyOutgoingCodec.play())

    fun restartTrack(): Boolean = send(PartyOutgoingCodec.play(positionMs = 0))

    fun pause(): Boolean = send(PartyOutgoingCodec.pause())

    fun pauseAt(positionMs: Long): Boolean = send(PartyOutgoingCodec.pause(positionMs))

    fun seek(positionMs: Long): Boolean = send(PartyOutgoingCodec.seek(positionMs))

    fun setTrack(track: PartyTrack, positionMs: Long, queueIndex: Int): Boolean =
        send(PartyOutgoingCodec.setTrack(track, positionMs, queueIndex))

    fun next(): Boolean = send(PartyOutgoingCodec.next())

    fun previous(): Boolean = send(PartyOutgoingCodec.previous())

    fun queueAdd(tracks: List<PartyTrack>, playNext: Boolean = false): Boolean =
        send(PartyOutgoingCodec.queueAdd(tracks, playNext))

    fun queueRemove(videoId: String): Boolean = send(PartyOutgoingCodec.queueRemove(videoId))

    fun queueClear(): Boolean = send(PartyOutgoingCodec.queueClear())

    fun queueMove(fromIndex: Int, toIndex: Int): Boolean =
        send(PartyOutgoingCodec.queueMove(fromIndex, toIndex))

    fun setQueue(items: List<PartyTrack>, queueIndex: Int): Boolean =
        send(PartyOutgoingCodec.setQueue(items, queueIndex))

    fun setAutoplay(enabled: Boolean): Boolean = send(PartyOutgoingCodec.setAutoplay(enabled))

    fun setHostOnlyControl(enabled: Boolean): Boolean =
        send(PartyOutgoingCodec.setHostOnlyControl(enabled))

    fun setMaxMembers(count: Int): Boolean = send(PartyOutgoingCodec.setMaxMembers(count))

    fun kick(memberId: String): Boolean = send(PartyOutgoingCodec.kick(memberId))

    /** Tell the party where this device is. Diagnostic; the server only logs it. */
    fun report(positionMs: Long, isPlaying: Boolean) {
        PartySocketBridge.sendRaw(PartyOutgoingJson.report(positionMs, isPlaying))
    }

    /** Ask for a fresh state frame, for a screen that suspects it has gone stale. */
    fun askForState() {
        PartySocketBridge.sendRaw(PartyOutgoingJson.sync())
    }

    /** Ask for a fresh queue frame. */
    private fun askForQueue(): Boolean = PartySocketBridge.sendRaw(PartyOutgoingJson.syncQueue())

    // ---- Identity ----------------------------------------------------------

    /**
     * The address every REST call and the socket go to.
     *
     * The resolved one when there is one, and the listener's configured address when
     * there is not. Read live rather than cached, so an address edited on the server
     * sheet is used by the very next call rather than the one after a re-resolve.
     */
    private fun base(): String =
        ServerUrl.parseAndNormalize(defaultServer()).normalizedOrNull.orEmpty()

    /**
     * Who this device is to the server.
     *
     * The device id is this install's, and the user id is a digest of the account when
     * there is one. See [PartyIdentityFactory] for why the two are separate and why
     * the account is optional.
     */
    private fun identity(nickname: String): PartyIdentity {
        val account = AppSettings.partyAccount.value
        return PartyIdentityFactory.resolve(
            deviceId = InstallId.get(),
            nickname = nickname,
            accountName = account?.name,
            accountEmail = account?.email,
            accountAvatarUrl = account?.avatarUrl,
        )
    }

    // ---- Plumbing ----------------------------------------------------------

    /**
     * Run one server call, recording the outcome and the busy flag.
     *
     * Membership changes acquire the same mutex before calling this, so a
     * response cannot overtake another join or leave.
     */
    private suspend inline fun <T> call(crossinline block: suspend () -> T): T = whileBusy {
        try {
            val value = block()
            _lastError.value = null
            value
        } catch (e: CancellationException) {
            throw e
        } catch (e: PartyException) {
            _lastError.value = e.message
            throw e
        } catch (e: Throwable) {
            val failure = PartyException.transport(e)
            _lastError.value = failure.message
            throw failure
        }
    }

    // A preview may finish after its sheet was dismissed while another
    // window is still joining. Only the last completion can re-enable actions.
    private suspend inline fun <T> whileBusy(crossinline block: suspend () -> T): T =
        withContext(Dispatchers.Main.immediate) {
            activeCalls++
            _busy.value = true
            publish()
            try {
                block()
            } finally {
                activeCalls--
                _busy.value = activeCalls > 0
                publish()
            }
        }

    /** Hand the current state to whoever is listening. */
    private fun publish() {
        onStateChanged?.invoke(_session.current)
    }

    /** For teardown. Closes the client and cancels the scope for good. */
    fun shutdown() {
        disconnect()
        onStateChanged = null
        scope.cancel()
        client.close()
    }
}
