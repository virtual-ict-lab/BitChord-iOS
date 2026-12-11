package com.music.bitchord.data.innertube

import kotlinx.serialization.json.Json
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertNull

class CatalogArtworkTest {
    private val portrait = """{"musicThumbnailRenderer":{"thumbnail":{"thumbnails":[
        {"url":"portrait-large","width":800,"height":800},{"url":"portrait-small","width":80,"height":80}
    ]}}}"""
    private val banner = """{"musicThumbnailRenderer":{"thumbnail":{"thumbnails":[
        {"url":"banner","width":1920,"height":1080}
    ]}}}"""

    @Test
    fun artistPageChoosesTheLargestOfferedPortraitEvenWhenBannerComesFirst() {
        val page = Json.parseToJsonElement("""{"header":{"musicVisualHeaderRenderer":{
            "thumbnail":$banner,"foregroundThumbnail":$portrait
        }}}""").jsonObject
        assertEquals("portrait-large", InnertubeParser.parseArtistPage(page).thumbnailUrl)
    }

    @Test
    fun unusablePortraitFallsBackToTheArtistHeaderBanner() {
        val page = Json.parseToJsonElement("""{"header":{"musicVisualHeaderRenderer":{
            "foregroundThumbnail":{"musicThumbnailRenderer":{"thumbnail":{"thumbnails":[]}}},
            "thumbnail":$banner
        }}}""").jsonObject
        assertEquals("banner", InnertubeParser.parseArtistPage(page).thumbnailUrl)
    }

    @Test
    fun albumPageUsesItsOwnCoverWhenACreditPortraitOccursFirst() {
        val page = Json.parseToJsonElement("""{"header":{"musicResponsiveHeaderRenderer":{
            "title":{"runs":[{"text":"Album"}]},"straplineThumbnail":$portrait,"thumbnail":$banner
        }}}""")
        assertEquals("banner", InnertubeParser.parseBrowseHeader(page)?.thumbnailUrl)
    }

    @Test
    fun rowsIgnoreUnusableUrlsAndPreferAnExplicitResolution() {
        val list = Json.parseToJsonElement("""[
            {"url":"small","width":64,"height":64},
            {"url":"large","width":1280,"height":720},
            {"url":"unknown-size"},{"url":"  ","width":2000,"height":2000},{"width":5000,"height":5000}
        ]""").jsonArray
        assertEquals("large", list.best())
        assertEquals("last", Json.parseToJsonElement("""[{"url":"first"},{"url":"last"},{}]""").jsonArray.best())
        assertNull(Json.parseToJsonElement("""[{},{"url":""}]""").jsonArray.best())
    }
}
