package com.music.bitchord.playback

import com.music.bitchord.data.model.Song
import kotlin.random.Random

/**
 * Port of upstream `playback/QueueShuffle.kt`, reshaped for an Apple-side
 * queue owner: upstream drives ExoPlayer's live queue with move operations;
 * here the queue is an immutable list the Swift controller applies. The
 * decision logic — picked track leads, rest at random, AutoPlay below the
 * user's own, pre-shuffle order remembered for restore — is upstream's.
 */
object QueueShuffle {

    /** Repeated tracks can be separate playlist rows. */
    private data class EntryKey(val videoId: String, val setVideoId: String?, val fromAutoplay: Boolean)
    private fun key(song: Song) = EntryKey(song.videoId, song.setVideoId, song.fromAutoplay)
    private var original: List<EntryKey> = emptyList()

    fun isShuffledStart(songs: List<Song>, startIndex: Int): List<Song> {
        if (startIndex !in songs.indices) return songs
        original = songs.map(::key)
        val rest = songs.filterIndexed { i, _ -> i != startIndex }.shuffled(Random.Default)
        return listOf(songs[startIndex]) + rest
    }

    /** The moves that take [current] into [target] from [from] onwards. */
    internal fun moves(
        current: List<String>,
        from: Int,
        target: List<String>,
    ): List<Pair<Int, Int>> {
        if (from !in current.indices) return emptyList()
        val ids = current.toMutableList()
        val out = mutableListOf<Pair<Int, Int>>()
        target.forEachIndexed { offset, id ->
            val to = from + offset
            if (ids.getOrNull(to) == id) return@forEachIndexed
            val at = (to + 1 until ids.size).firstOrNull { ids[it] == id }
                ?: return@forEachIndexed
            out += at to to
            ids.add(to, ids.removeAt(at))
        }
        return out
    }

    /** Applies the shuffle to the queue tail after the playing index. */
    fun shuffleQueue(queue: List<Song>, playingIndex: Int): List<Song> {
        if (queue.isEmpty() || playingIndex !in -1 until queue.size) return queue
        original = queue.map(::key)
        val from = playingIndex + 1
        val autoplay = queue.drop(from)
            .mapIndexedNotNull { i, s -> if (s.fromAutoplay) i else null }
            .toSet()
        val ownShuffled = queue.drop(from)
            .filterIndexed { i, _ -> i !in autoplay }
            .shuffled(Random.Default)
        val mixShuffled = queue.drop(from)
            .filterIndexed { i, _ -> i in autoplay }
            .shuffled(Random.Default)
        return queue.take(from) + ownShuffled + mixShuffled
    }

    /** Puts the tracks still to come back into the order they were queued in. */
    fun restoreQueue(queue: List<Song>, playingIndex: Int): List<Song> {
        if (original.isEmpty() || playingIndex !in -1 until queue.size) return queue
        val from = playingIndex + 1
        // Preserve the actual remaining entries. Repeated video IDs can have
        // different playlist row IDs, metadata and AutoPlay status.
        val positions = mutableMapOf<EntryKey, ArrayDeque<Int>>()
        for (i in queue.indices) positions.getOrPut(key(queue[i])) { ArrayDeque() }.addLast(i)
        val used = BooleanArray(queue.size)
        val restored = buildList {
            addAll(queue.take(from))
            for (id in original) {
                val index = positions[id]?.removeFirstOrNull() ?: continue
                if (index < from) continue
                used[index] = true
                add(queue[index])
            }
            for (i in from until queue.size) if (!used[i]) add(queue[i])
        }
        original = emptyList()
        return restored
    }
}
