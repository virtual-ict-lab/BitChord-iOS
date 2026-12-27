package com.music.bitchord.playback

import com.music.bitchord.data.settings.AppSettings
import com.music.bitchord.data.model.Song
import kotlinx.serialization.json.*
import kotlin.test.*

class QueueBuilderBridgeTest {
    @Test fun blankCandidatesDoNotDisplaceAPlayableFallback() {
        val invalid = Song(" ", "Fixture", "Artist")
        val fallback = invalid.copy(videoId = "other", isVideo = true)
        assertEquals(listOf(fallback), QueueBuilder.extend(emptyList(), listOf(invalid, fallback), 1))
    }

    @Test fun officialRemixesAndCoversRemainDistinctFromTheOriginal() {
        val original = Song("one", "Fixture", "Artist")
        val candidates = listOf("Fixture [Official Remix]", "Fixture (Official Cover)").mapIndexed { i, title ->
            Song("version-$i", title, "Artist")
        }
        assertEquals(candidates, QueueBuilder.extend(listOf(original), candidates, 4))
    }

    @Test fun bracketedRemixesAndCoversAreNotOfficialAudioDuplicates() {
        val original = Song("one", "Fixture", "Artist")
        val candidates = listOf("Official Audio", "Remix", "Cover").mapIndexed { i, label ->
            Song("other-$i", "Fixture [$label]", "Artist")
        }
        assertEquals(candidates.drop(1), QueueBuilder.extend(listOf(original), candidates, 4))
    }

    @Test fun freshRecommendationsCanReuseUnplayedSuggestionsButExcludePlayedAndManualSongs() {
        val old = AppSettings.dontRepeatSuggestions.value
        try {
            AppSettings.setDontRepeatSuggestions(true)
            QueueBuilderBridge.clearSession()
            val kept = """[{"videoId":"seed","title":"Seed","artist":"Seed Artist"},{"videoId":"manual","title":"Manual","artist":"Manual Artist"}]"""
            val candidates = """[{"videoId":"manual","title":"Manual","artist":"Manual Artist"},{"videoId":"fresh","title":"Fresh","artist":"New Artist"},{"videoId":"fresh-copy","title":"Fresh (Official Audio)","artist":"New Artist"}]"""
            fun ids(json: String) = Json.parseToJsonElement(json).jsonArray.map { it.jsonObject.getValue("videoId").jsonPrimitive.content }
            assertEquals(listOf("fresh"), ids(QueueBuilderBridge.extendJson(kept, candidates, 8)))
            assertEquals(listOf("fresh"), ids(QueueBuilderBridge.extendJson(kept, candidates, 8)))
            QueueBuilderBridge.rememberPlayed("fresh")
            assertEquals(listOf("fresh-copy"), ids(QueueBuilderBridge.extendJson(kept, candidates, 8)))
            // Played recordings in the queue prefix also exclude alternate IDs.
            val playedPrefix = """[{"videoId":"fresh","title":"Fresh","artist":"New Artist"}]"""
            assertEquals(listOf("manual"), ids(QueueBuilderBridge.extendJson(playedPrefix, candidates, 8)))
        } finally {
            QueueBuilderBridge.clearSession()
            AppSettings.setDontRepeatSuggestions(old)
        }
    }
}
