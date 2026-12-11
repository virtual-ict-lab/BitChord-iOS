package com.music.bitchord.data.innertube

import kotlinx.serialization.json.Json
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertNull

class SongMenuRatingTest {
    private fun button(status: String, target: String? = null): String {
        val id = target?.let { ""","target":{"videoId":"$it"}""" }.orEmpty()
        return """{"likeButtonRenderer":{"likeStatus":"$status"$id}}"""
    }

    private fun row(id: String, vararg buttons: String) =
        """{"playlistPanelVideoRenderer":{"videoId":"$id","menu":{"menuRenderer":{
            "topLevelButtons":[${buttons.joinToString()}]
        }}}}"""

    private fun rating(
        actions: String = "",
        rows: String = "",
        current: String = "song",
        responseContext: String = "{}",
    ) = InnertubeParser.parseSongMenu(Json.parseToJsonElement("""{
        "responseContext":$responseContext,
        "currentVideoEndpoint":{"watchEndpoint":{"videoId":"$current"}},
        "playerOverlays":{"playerOverlayRenderer":{"actions":[$actions]}},
        "contents":[$rows]
    }"""), "song")?.likeStatus

    @Test fun currentPlayerActionCarriesAllThreeRatingsEvenWhenQueueOmitsTheButton() {
        for (status in listOf("LIKE", "DISLIKE", "INDIFFERENT")) {
            assertEquals(status, rating(actions = button(status, "song"), rows = row("song")))
        }
        assertEquals("LIKE", rating(actions = button("LIKE", "song")))
    }

    @Test fun currentEndpointCanIdentifyAnUntargetedPlayerAction() {
        assertEquals("DISLIKE", rating(actions = button("DISLIKE")))
        assertNull(rating(actions = button("DISLIKE"), current = "other"))
        assertNull(rating(actions = button("LIKE", "other")))
    }

    @Test fun rowFallbackUsesOnlyTheRequestedSongAndRespectsExplicitButtonTargets() {
        val rows = listOf(row("other", button("LIKE")), row("song", button("DISLIKE", "other"), button("INDIFFERENT")))
        assertEquals("INDIFFERENT", rating(actions = button("LIKE", "other"), rows = rows.joinToString()))
        assertNull(rating(rows = row("other", button("LIKE"))))
        assertNull(rating(rows = row("song", button("DISLIKE", "other"))))
    }

    @Test fun absentOrUnrecognizedStatusIsUnknown() {
        assertNull(rating(rows = row("song")))
        assertNull(rating(actions = button("UNKNOWN", "song")))
        assertEquals("LIKE", rating(actions = button("UNKNOWN", "song"), rows = row("song", button("LIKE"))))
    }

    @Test fun thePlayerRatingAndLibraryTokensCanComeFromDifferentPartsOfTheResponse() {
        val response = Json.parseToJsonElement("""{
            "playerOverlays":{"playerOverlayRenderer":{"actions":[${button("LIKE", "song")}]}},
            "contents":[{"playlistPanelVideoRenderer":{"videoId":"song","menu":{"menuRenderer":{
                "items":[{"toggleMenuServiceItemRenderer":{
                    "defaultIcon":{"iconType":"LIBRARY_ADD"},
                    "defaultServiceEndpoint":{"feedbackEndpoint":{"feedbackToken":"add-this"}},
                    "toggledServiceEndpoint":{"feedbackEndpoint":{"feedbackToken":"remove-this"}}
                }}]
            }}}}]
        }""")
        val menu = InnertubeParser.parseSongMenu(response, "song")
        assertEquals("LIKE", menu?.likeStatus)
        assertEquals("add-this", menu?.addToLibraryToken)
        assertEquals("remove-this", menu?.removeFromLibraryToken)
        assertEquals(false, menu?.inLibrary)
    }

    @Test fun anonymousResponseCannotReportAPersonalRating() {
        val anonymous = """{"serviceTrackingParams":[{"service":"GFEEDBACK","params":[
            {"key":"logged_in","value":"0"}
        ]}]}"""
        assertNull(rating(actions = button("INDIFFERENT", "song"), rows = row("song", button("INDIFFERENT")), responseContext = anonymous))
        assertNull(rating(rows = row("song", button("INDIFFERENT")), responseContext = """{"mainAppWebResponseContext":{"loggedOut":true}}"""))
    }
}
