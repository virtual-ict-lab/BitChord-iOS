package com.music.bitchord.data.listentogether

import kotlin.concurrent.Volatile
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update

/**
 * What this device knows about the party it is in, and how that changes.
 *
 * ## This is the whole client, minus the socket
 *
 * A socket delivers frames; this decides what they mean. The split is the reason the
 * interesting half is testable: every rule below can be exercised by handing it a
 * frame, with no server, no network and no timing.
 *
 * ## The one rule that matters most
 *
 * A playhead is applied only if its `seq` is **strictly greater** than the one
 * already held. Not greater-or-equal. The server re-sends the same state on every
 * heartbeat, so an equal frame is not new information — and treating it as one would
 * reset the playhead to the position captured when the frame was *first* sent, which
 * is a drift of one heartbeat per heartbeat. A party would sound fine and be wrong by
 * a growing amount.
 *
 * The second rule: the queue is refetched when the state's `queueSeq` is ahead of the
 * copy held, and **never** otherwise. It travels separately and rarely, because it is
 * large, near-constant, and would otherwise be paid for on somebody's mobile data
 * every few seconds forever.
 */
class PartySession {

    private val _state = MutableStateFlow(PartyState())
    val state: StateFlow<PartyState> = _state.asStateFlow()

    val current: PartyState get() = _state.value

    // ---- The clock ---------------------------------------------------------
    //
    // It lives here rather than in the socket because the state machine and the player
    // binding both read the offset, and two copies of a measurement is one too many.
    private val clock = ServerClock()

    /** The offset from the party server's clock, once a pong has landed. */
    fun serverClock(): ServerClock = clock

    /**
     * Record one completed round trip.
     *
     * Called on a pong, with the local reading stamped on the outgoing ping and the
     * local reading when the answer arrived. Nothing else can establish the offset,
     * and without it a party's position is a guess.
     *
     * The two facts it produces are published into [PartyState] rather than left on
     * the clock alone, because "is this device in time with the party" is the first
     * thing a screen shows and a value buried in a collaborator object is not
     * something an observing view can be told about.
     */
    fun recordPong(sentAtLocalMs: Long, serverMs: Long, receivedAtLocalMs: Long) {
        // An impossible echo would otherwise win the minimum-RTT window as a zero-latency pong.
        if (sentAtLocalMs !in 0..receivedAtLocalMs || serverMs < 0) return
        clock.record(sentAtLocalMs, serverMs, receivedAtLocalMs)
        _state.update {
            it.copy(clockSynced = clock.synced, roundTripMs = clock.roundTripMs)
        }
    }

    /** A pause fixes the position. Project a playing track only once the clock is synced. */
    fun correctedPosition(playback: PartyPlayback, localNowMs: Long): Long {
        if (!playback.isPlaying) return playback.positionMs.coerceIn(0, PartyFrameCodec.MAX_POSITION_MS)
        if (!clock.synced) return 0
        if (playback.anchorMs <= 0) return playback.effectivePositionMs.coerceIn(0, PartyFrameCodec.MAX_POSITION_MS)
        val projected = clock.positionFor(playback.positionMs, playback.anchorMs, localNowMs)
        // A stale or missing anchor can turn a valid position into a Unix
        // timestamp. Keep that out of the player's signed 32-bit seconds.
        return if (projected <= PartyFrameCodec.MAX_POSITION_MS) projected
        else playback.effectivePositionMs.coerceIn(0, PartyFrameCodec.MAX_POSITION_MS)
    }

    // Keep one queue request in flight across consecutive state frames. Retry
    // if the server did not answer, for example after refusing a burst of frames.
    @Volatile
    private var queueRefetchAtMs: Long? = null

    @Volatile
    private var membersServerMs: Long = 0

    @Volatile
    private var playbackServerMs: Long = 0

    /**
     * The `seq` of the last state applied, or null when none has been.
     *
     * Nullable rather than read off [PartyState.playback], and that is the fix for a
     * bug worth naming: the held state starts as a default with `seq = 0`, so a gate
     * reading `held.seq` cannot tell "already at 0" from "nothing applied yet", and
     * the very first frame from a server whose first `seq` is also 0 is dropped. A
     * device that joins a party already in progress and never hears about a single
     * subsequent change is a worse failure than any of the ones this feature has.
     */
    @Volatile
    private var appliedSeq: Long? = null

    /** The server address this session is bound to. Immutable while in a party. */
    @Volatile
    var serverBase: String = ""
        private set

    @Volatile
    var code: String = ""
        private set

    /** What a frame changed, so the caller can react without diffing the whole state. */
    sealed interface Applied {
        data object Nothing : Applied
        data object Members : Applied
        data object Queue : Applied
        data object Playback : Applied
        data object Left : Applied
    }

    fun begin(serverBase: String, code: String) {
        clock.reset()
        this.serverBase = serverBase
        this.code = code
        appliedSeq = null
        queueRefetchAtMs = null
        membersServerMs = 0
        playbackServerMs = 0
        // Connecting, not live: [PartyConnection.LIVE] arrives with the first frame,
        // and until then there is no party to be in. A screen that showed a party
        // immediately would be showing a thing that has not been confirmed to exist.
        _state.value = PartyState(inParty = true, connection = PartyConnection.CONNECTING)
    }

    fun socketDisconnected() {
        clock.reset()
        _state.update {
            if (!it.inParty) it else it.copy(
                connection = PartyConnection.CONNECTING,
                clockSynced = false,
                roundTripMs = 0,
            )
        }
    }

    fun reset() = finish(null)

    private fun finish(error: PartyError?) {
        serverBase = ""
        code = ""
        appliedSeq = null
        queueRefetchAtMs = null
        membersServerMs = 0
        playbackServerMs = 0
        clock.reset()
        _state.value = PartyState(error = error)
    }

    companion object {
        /**
         * How many actions the log keeps.
         *
         * Upstream's number, and for the same reason: a party long enough to need
         * more than this is one where nobody is reading it any more, and the list
         * rides along in every state frame's worth of memory.
         */
        const val ACTIVITY_LIMIT = 100
        private const val QUEUE_REFETCH_RETRY_MS = 5_000L
    }

    /**
     * Apply one frame, and report what it changed.
     *
     * Returns [Applied.Nothing] for a frame that was correctly ignored, so a caller
     * can tell "nothing happened" from "nothing arrived" — which is the difference
     * between a quiet party and a dead socket.
     */
    fun apply(frame: PartyFrame): Applied = when (frame) {
        is PartyFrame.Welcome -> {
            _state.update {
                it.copy(
                    inParty = true,
                    connection = PartyConnection.LIVE,
                    you = frame.you,
                    // Older welcomes may omit the full roster, but always
                    // carry our own membership. Later rosters are complete.
                    members = frame.party.members.ifEmpty { listOf(frame.you) },
                    maxMembers = frame.party.maxMembers,
                    hostOnlyControl = frame.party.hostOnlyControl,
                    playback = frame.party.playback,
                    pauseHadQueuedSuccessor = false,
                    queue = frame.party.queue,
                    lastServerMs = maxOf(frame.serverMs, frame.party.serverMs),
                    // A newer playhead can overtake the initial queue on the socket.
                    needsQueueRefetch = frame.party.playback.queueSeq > frame.party.queue.seq,
                    error = null,
                )
            }
            queueRefetchAtMs = null
            appliedSeq = frame.party.playback.seq
            membersServerMs = frame.serverMs
            playbackServerMs = frame.party.serverMs.takeIf { it > 0 } ?: frame.serverMs
            Applied.Members
        }

        is PartyFrame.State -> applyState(frame)
        is PartyFrame.Queue -> {
            val held = _state.value
            if (frame.queue.seq < maxOf(held.queue.seq, held.playback.queueSeq)) {
                Applied.Nothing
            } else {
                queueRefetchAtMs = null
                _state.update { it.copy(queue = frame.queue, lastServerMs = frame.serverMs, needsQueueRefetch = false) }
                Applied.Queue
            }
        }

        is PartyFrame.Members -> {
            // Heartbeats and REST-triggered broadcasts can arrive out of order.
            if (frame.serverMs < membersServerMs) {
                Applied.Nothing
            } else {
                membersServerMs = maxOf(membersServerMs, frame.serverMs)
                _state.update { held ->
                    val you = held.you?.let { existing ->
                        frame.members.firstOrNull { it.memberId == existing.memberId } ?: existing
                    }
                    held.copy(
                        you = you,
                        members = frame.members,
                        maxMembers = frame.maxMembers,
                        hostOnlyControl = frame.hostOnlyControl,
                        lastServerMs = frame.serverMs,
                    )
                }
                Applied.Members
            }
        }

        is PartyFrame.Activity -> {
            // Kept as a log rather than a single latest value, because the log is the
            // point: a party of five is a thing several people want to look back
            // over. Bounded, because a party can run for a day and the server sends
            // an activity for every control; newest first, because that is the order
            // anybody reads it in.
            //
            // Deduped on the whole entry, because a reconnect re-broadcasts the
            // activity frames the socket missed on the way up and a log that repeats
            // itself after every tunnel is worse than a short one.
            val fresh = PartyActivity(frame.action, frame.by, frame.atMs, frame.detail)
            val existing = _state.value.activities
            _state.update {
                it.copy(
                    activity = fresh,
                    activities = (listOf(fresh) + existing.filterNot { entry -> entry == fresh }).take(ACTIVITY_LIMIT),
                )
            }
            Applied.Nothing
        }

        is PartyFrame.Failure -> {
            _state.update { it.copy(error = PartyError(frame.error, frame.message)) }
            Applied.Nothing
        }

        is PartyFrame.Bye -> {
            // A decision, not a disconnection, and the one thing that ends a session
            // rather than the socket. The reason is kept so the screen can say what
            // happened instead of showing a generic failure.
            finish(PartyError("left", frame.reason))
            Applied.Left
        }

        is PartyFrame.Pong -> {
            _state.update { it.copy(lastServerMs = frame.serverMs) }
            Applied.Nothing
        }
    }

    private fun applyState(frame: PartyFrame.State): Applied {
        val incoming = frame.playback
        val held = _state.value
        val applied = appliedSeq

        // A heartbeat can be captured just before a control and arrive after the
        // control's broadcast. Its queue index belongs to the old shared track.
        if (applied != null && incoming.seq < applied) return Applied.Nothing
        if (incoming.seq == applied && incoming.queueSeq < held.playback.queueSeq) return Applied.Nothing
        if (incoming.seq == applied && incoming.queueSeq == held.playback.queueSeq) {
            if (incoming.updatedAtMs < held.playback.updatedAtMs) return Applied.Nothing
            // AutoPlay can change without either revision advancing. A delayed
            // heartbeat must not roll it back. Pongs have their own timestamps.
            if (incoming.updatedAtMs == held.playback.updatedAtMs &&
                frame.serverMs < playbackServerMs
            ) return Applied.Nothing
        }

        // An equal playhead revision can still carry a queue edit or an autoplay change.
        val isNewer = applied == null || incoming.seq > applied
        val playback = if (isNewer) incoming else held.playback.withPartyFactsFrom(incoming)
        val lastRefetch = queueRefetchAtMs
        val staleQueue = playback.queueSeq > held.queue.seq &&
            (held.needsQueueRefetch || lastRefetch == null || frame.serverMs - lastRefetch >= QUEUE_REFETCH_RETRY_MS)

        // A refusal is answered by the party's next *word*, not by its next change.
        // The two are not the same length of time: a listener who taps next at the end
        // of a queue is told "already at the end", and then nothing about the party
        // changes for as long as the song plays. Clearing only on a newer `seq` would
        // leave that sentence on screen for the rest of the track, complaining about
        // something five seconds ago.
        _state.update {
            it.copy(
                playback = playback,
                // A queue edit can arrive before the player's next tick. Keep what was
                // queued when the transport revision arrived on this welcomed socket.
                pauseHadQueuedSuccessor = if (isNewer) {
                    applied != null && !incoming.isPlaying && incoming.queueIndex.toLong() + 1 < incoming.queueLength
                } else it.pauseHadQueuedSuccessor,
                lastServerMs = frame.serverMs,
                needsQueueRefetch = staleQueue,
                error = null,
            )
        }
        if (isNewer) appliedSeq = incoming.seq
        playbackServerMs = frame.serverMs
        return when {
            staleQueue -> Applied.Queue
            isNewer -> Applied.Playback
            else -> Applied.Nothing
        }
    }

    /** Clear the send signal while waiting for a fresh queue snapshot. */
    fun queueRefetchSent() {
        val held = _state.value
        if (!held.needsQueueRefetch) return
        // A pong or membership change between the failed and successful send
        // does not date the playback update which requested this queue.
        queueRefetchAtMs = playbackServerMs
        _state.update { it.copy(needsQueueRefetch = false) }
    }
}

/** Whether the socket to the party server is up, as far as this device can tell. */
enum class PartyConnection {
    /** Not in a party, or the socket is not up. */
    OFFLINE,

    /** Joined, and waiting for the first frame to confirm the party exists. */
    CONNECTING,

    /** A frame has arrived: the party is real and this device is in it. */
    LIVE,
}

/** Everything this device knows, in one value. */
data class PartyState(
    val inParty: Boolean = false,
    /**
     * This device's own member record, or null before the first frame.
     *
     * Named as upstream names it, and deliberately not `self`: a Kotlin property
     * called `self` is exported to Swift as an Objective-C property *also* called
     * `self`, where it collides with the language's own and becomes unreachable. It
     * still compiles on the Kotlin side, so the trap is silent until something tries
     * to read it from a view.
     */
    val you: PartyMember? = null,
    val members: List<PartyMember> = emptyList(),
    val maxMembers: Int = 5,
    val hostOnlyControl: Boolean = false,
    val playback: PartyPlayback = PartyPlayback(),
    /** Whether the live transport update that paused this revision already advertised a next track. */
    val pauseHadQueuedSuccessor: Boolean = false,
    val queue: PartyQueue = PartyQueue(),
    val activity: PartyActivity? = null,
    /**
     * The log, newest first, for this session only.
     *
     * [activity] is this list's head, kept as its own field so the common case — "did
     * somebody just do something" — is a field read rather than a list walk.
     */
    val activities: List<PartyActivity> = emptyList(),
    val error: PartyError? = null,
    val connection: PartyConnection = PartyConnection.OFFLINE,
    /** False until the first round trip; the playhead is a guess until then. */
    val clockSynced: Boolean = false,
    /** How long the last measured round trip took. Zero until [clockSynced]. */
    val roundTripMs: Long = 0,
    /** The server's clock at the last frame, for a rough offset before a pong lands. */
    val lastServerMs: Long = 0,
    /** Set on the frame that noticed a stale queue, cleared once it is asked for. */
    val needsQueueRefetch: Boolean = false,
) {
    val host: PartyMember? get() = members.firstOrNull { it.isHost }

    // A roster update may reach this device before its terminal bye.
    private val listed: Boolean get() = members.any(::isMe) || (you == null && members.isEmpty())

    val isHost: Boolean get() = you?.isHost == true && listed

    /**
     * This device's member id, or empty before the first frame.
     *
     * What a member list compares against to mark the row that is you, since a list
     * of members carries no other way to tell.
     */
    val myMemberId: String get() = you?.memberId.orEmpty()

    /** Whether [member] is this device. False while [myMemberId] is empty. */
    fun isMe(member: PartyMember): Boolean = myMemberId.isNotEmpty() && myMemberId == member.memberId

    /**
     * Whether this device may drive the music.
     *
     * The host may always; anybody else only when the party is not locked. Read
     * from the *server's* setting rather than a local one, because a device that
     * disagrees with the server about this is a device whose controls appear to work
     * and do nothing.
     */
    val canControl: Boolean get() = listed && (you?.isHost == true || !hostOnlyControl)

    /** Check the current role again when sending, after any host handoff. */
    internal fun canSend(frame: PartyOutgoing): Boolean {
        if (!inParty || connection != PartyConnection.LIVE || you == null) return false
        if (frame !is PartyOutgoing.Control) return true
        return when (frame.action) {
            PartyOutgoing.KICK, PartyOutgoing.SET_MAX_MEMBERS, PartyOutgoing.SET_HOST_ONLY_CONTROL -> isHost
            else -> canControl
        }
    }

    /**
     * The negative of [canControl], which is the form a view actually wants.
     *
     * Both are provided because they are asked in opposite shapes — "may I" when
     * deciding whether to send, "am I locked out" when deciding whether to disable a
     * button — and a view that has to write `!state.canControl` at each call site is
     * a view that will get one of them wrong.
     *
     * This can go true under a listener mid-party: the host is reassigned when the
     * host leaves, and everything reading it has to follow.
     */
    val controlsLocked: Boolean get() = inParty && !canControl

    /**
     * Whether there is room for one more device.
     *
     * Over members rather than over *connected* members, deliberately: somebody
     * whose socket dropped is still holding their slot, and letting a sixth person in
     * would push somebody out of a party they never left.
     */
    val hasRoom: Boolean get() = members.size < maxMembers

    val isFull: Boolean get() = !hasRoom

    /** The host's display name, or empty when the host is not resolvable yet. */
    val hostName: String get() = host?.name.orEmpty()

    /** Whether the party is at its member limit, for a full party to read as full. */
    fun isFullFor(joining: Boolean): Boolean = joining && isFull
}

/** A refusal, in the terms the screen can act on. */
data class PartyError(val code: String, val message: String)
