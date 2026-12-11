package com.music.bitchord.data

import com.music.bitchord.data.model.LikeStatus
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update

/**
 * Ratings changed during this app session, shared by the UI and playback.
 * Port of upstream `data/LikeState.kt`.
 */
object LikeState {
    private val _overrides = MutableStateFlow<Map<String, LikeStatus>>(emptyMap())
    val overrides: StateFlow<Map<String, LikeStatus>> = _overrides.asStateFlow()

    fun set(videoId: String, status: LikeStatus) {
        _overrides.update { it + (videoId to status) }
    }

    fun get(videoId: String): LikeStatus? = _overrides.value[videoId]

    fun seedLiked(videoIds: Set<String>) {
        if (videoIds.isEmpty()) return
        _overrides.update { current ->
            if (videoIds.all { it in current }) current
            else current.toMutableMap().apply { videoIds.forEach { getOrPut(it) { LikeStatus.LIKE } } }
        }
    }

    fun clear() {
        _overrides.value = emptyMap()
    }
}
