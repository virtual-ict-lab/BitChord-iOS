import Foundation

@main struct StateChecks {
    @MainActor static func until(_ predicate: () -> Bool) async {
        for _ in 0..<10000 {
            if predicate() { return }
            await Task.yield()
        }
        fatalError("test response was not requested")
    }
    static func check(_ ok: Bool, _ message: String) {
        precondition(ok, message)
        print("PASS " + message)
    }

    @MainActor static func main() async {
        let probe = ImportProbe()
        check(!probe.hasCookie, "Spotify import starts without account access")
        PlatformSettings.shared.spotifyCookie = "fixture"
        check(probe.hasCookie, "Spotify import reads the saved cookie from secret storage")
        let list = Task { await probe.loadPlaylistsIfPossible() }
        await until { probe.pendingList != nil }
        let selection = Task { await probe.load(input: "a") }
        await until { probe.pendingPlaylist["a"] != nil }
        let track = SpotifyPlaylistPayload.Track(title:"Song", artists:"Artist", durationMs:1000, album:nil)
        probe.pendingPlaylist.removeValue(forKey: "a")!.resume(returning: (.init(id:"a",name:"A",tracks:[track]),nil))
        await until { probe.pendingMatch != nil }
        probe.pendingList!.resume(returning: [])
        await list.value
        check(probe.busy && probe.phase == .matching, "late personal playlist list keeps a pasted playlist matching")
        probe.pendingMatch!.resume(returning: .failure("unavailable"))
        await selection.value
        check(!probe.busy, "matching releases the import controls")
        let empty = Task { await probe.load(input: "empty") }
        await until { probe.pendingPlaylist["empty"] != nil }
        probe.pendingPlaylist.removeValue(forKey: "empty")!.resume(returning: (.init(id:"empty",name:"Empty",tracks:[]),nil))
        await empty.value
        check(!probe.busy && probe.rows.isEmpty, "an empty playlist allows a new import")
        probe.rows = [.init(id:"previous",title:"Previous",artists:"Artist",durationMs:1000,status:.matched)]
        let stale = Task { await probe.load(input:"stale") }
        await until { probe.pendingPlaylist["stale"] != nil }
        check(probe.rows.isEmpty && probe.playlist == nil, "replacing a playlist immediately removes the old save target")
        let current = Task { await probe.load(input:"current") }
        await until { probe.pendingPlaylist["current"] != nil }
        probe.pendingPlaylist.removeValue(forKey: "stale")!.resume(returning: (nil,"old-error"))
        await stale.value
        check(probe.busy && probe.error == nil, "an older read error cannot unlock or replace the current selection")
        probe.pendingPlaylist.removeValue(forKey: "current")!.resume(returning: (nil,"new-error"))
        await current.value
        check(probe.error == "new-error" && !probe.busy && probe.rows.isEmpty && probe.playlist == nil,
              "a failed selection shows its error and cannot save the previous playlist")

        let sidebar = SidebarProbe()
        let loading = Task { await sidebar.loadSidebarPlaylists() }
        await until { !LibraryActions.pending.isEmpty }
        LibraryActions.pending.removeFirst().resume(returning: [.init(playlistId:"private",title:"A",thumbnailUrl:"a")])
        await until { SidebarArtwork.pending != nil }
        sidebar.auth = .init(signedIn:false,sessionEpoch:1)
        await sidebar.loadSidebarPlaylists()
        SidebarArtwork.pending!.resume(returning:"private-image")
        await loading.value
        check(sidebar.sidebarArtwork.isEmpty && sidebar.sidebarPlaylists.isEmpty,
              "iPad sign-out clears old playlists and rejects delayed account artwork")
        sidebar.auth = .init(signedIn:true,sessionEpoch:2)
        let old = Task { await sidebar.loadMacPlaylists() }
        await until { !LibraryActions.pending.isEmpty }
        let oldReply = LibraryActions.pending.removeFirst()
        sidebar.auth.sessionEpoch = 3
        let next = Task { await sidebar.loadMacPlaylists() }
        await until { !LibraryActions.pending.isEmpty }
        LibraryActions.pending.removeFirst().resume(returning:[.init(playlistId:"new",title:"new")])
        await next.value
        oldReply.resume(returning: [])
        await old.value
        check(sidebar.macPlaylists.map(\.playlistId) == ["new"], "Mac sidebar rejects a late empty response from a previous account")
        await checkSearch()
        await JioPermissionProbe.verify()
        await checkGenres()
        checkEqualizer()
        await checkPlaylists()
        do { try checkPlaylistFiles() } catch { fatalError("playlist file fixture: \(error)") }
    }

    static func checkEqualizer() {
        let settings = PlatformSettings.shared
        settings.bands = "1,,nan,inf,-9,1e300,-13"
        check(EqualizerTuning.loadBands() == [1, 0, 0, 0, -9, 12, -12],
              "invalid saved EQ bands do not shift other frequencies or overflow sliders")
        settings.bands = "1,2,3,4,5,6,7,8"
        check(EqualizerTuning.loadBands() == Array(repeating: 0.0, count: 7), "an invalid EQ band count resets the curve")
        settings.balance = .nan
        settings.tone = .max
        check(EqualizerTuning.loadBalance() == 0 && EqualizerTuning.loadTone("equalizer_tone_x") == 5,
              "balance and tone are constrained before display")
        check(EqualizerTuning.manualCurve([.nan, 1, .infinity]).gains.prefix(3) == [0, 1, 0] &&
              EqualizerView.formatGain(.infinity) == "0" && EqualizerView.formatGain(2.5) == "+2.5",
              "manual gain processing and formatting tolerate non-finite values")
    }

    @MainActor static func checkSearch() async {
        let search = SearchProbe()
        let feed = InnertubeFeed.shared
        let first = Task { await search.loadLibrary() }
        await until { feed.songs.count == 1 && feed.shelves.count == 1 }
        search.auth.sessionEpoch += 1
        let second = Task { await search.loadLibrary() }
        await until { feed.songs.count == 2 && feed.shelves.count == 2 }
        feed.songs.removeLast().resume(returning: ["current"])
        feed.shelves.removeLast().resume(returning: ["current"])
        await second.value
        feed.songs.removeFirst().resume(returning: ["prior"])
        feed.shelves.removeFirst().resume(returning: ["prior"])
        await first.value
        check(search.librarySongs == ["current"] && search.libraryShelves == ["current"],
              "delayed library results cannot overwrite another account's search")

        search.auth.sessionEpoch += 1
        let third = Task { await search.loadLibrary() }
        await until { feed.songs.count == 1 && feed.shelves.count == 1 }
        check(search.librarySongs.isEmpty && search.libraryShelves.isEmpty, "account changes hide prior results during loading")
        search.auth.signedIn = false
        await search.loadLibrary()
        feed.songs.removeFirst().resume(returning: ["private"])
        feed.shelves.removeFirst().resume(returning: ["private"])
        await third.value
        check(search.librarySongs.isEmpty && search.libraryShelves.isEmpty && !search.libraryLoading,
              "sign-out discards both outstanding halves of the library")

        search.searchSource = .youtube
        let service = InnertubeSearch.shared
        let priorSearch = Task { await search.performSearch() }
        await until { service.firstPages.count == 1 }
        search.auth.sessionEpoch += 1
        service.firstPages.removeFirst().resume(throwing: URLError(.userAuthenticationRequired))
        await priorSearch.value
        check(AuthController.expired == 0 && search.searchError == nil && !search.searching,
              "a delayed failure cannot expire the next account")
        search.synchronizeSearchAccount()
        check(search.query.isEmpty && !search.attempted, "account changes discard the old query without replaying it")
        search.query = "same"
        let currentSearch = Task { await search.performSearch() }
        await until { service.firstPages.count == 1 }
        let response = Task { service.firstPages.removeFirst().resume(returning: .init(hits: [], continuation: "old")) }
        await search.performSearch()
        await currentSearch.value
        await response.value
        check(service.firstPages.isEmpty && search.searchContinuationToken == "old",
              "simultaneous submits of one search share the first page")
        search.loadMore()
        let old = search.lastLoad!
        await until { service.pages.count == 1 }
        search.requestToken += 1
        search.loadingMore = false
        search.searchContinuationToken = "fresh"
        search.loadMore()
        await until { service.pages.count == 2 }
        service.pages.removeFirst().resume(returning: .init(hits: [.init(id: "stale")], continuation: nil))
        await old.value
        check(search.loadingMore && search.hits.isEmpty && search.searchContinuationToken == "fresh",
              "repeating the same search cannot accept or unlock the prior page")
        service.pages.removeFirst().resume(returning: .init(hits: [.init(id: "next"), .init(id: "next")], continuation: nil))
        await search.lastLoad?.value
        check(!search.loadingMore && search.hits.map(\.id) == ["next"], "duplicate rows in a page collapse to one search result")
        search.searchContinuationToken = "late"
        search.loadMore()
        await until { service.pages.count == 1 }
        search.auth.sessionEpoch += 1
        service.pages.removeFirst().resume(returning: .init(hits: [.init(id: "prior")], continuation: "private"))
        await search.lastLoad?.value
        search.loadMore()
        check(!search.loadingMore && search.hits.map(\.id) == ["next"] && service.pages.isEmpty,
              "an old results page cannot append or request another continuation under a new account")
        search.synchronizeSearchAccount()
        check(search.hits.isEmpty && search.searchContinuationToken == nil, "the old search is removed on return")
        check(JioSaavn.queries.isEmpty, "disabled JioSaavn must not receive song searches")
        for enabled in [true, false] {
            JioSaavn.isEnabled = enabled
            search.query = enabled ? "opted in" : "opted out"
            let submitted = Task { await search.performSearch() }
            await until { service.firstPages.count == 1 }
            service.firstPages.removeFirst().resume(returning: .init(hits: [], continuation: nil))
            await submitted.value
            check(JioSaavn.queries == ["opted in"], "only an enabled JioSaavn receives the search term")
        }

        let library = SavedShelfState()
        let auth = AuthController()
        let listing = Task { await library.load(auth: auth) }
        await until { feed.shelves.count == 1 }
        let refresh = Task { await library.load(auth: auth, force: true) }
        await until { feed.shelves.count == 2 }
        feed.shelves.removeFirst().resume(throwing: URLError(.userAuthenticationRequired))
        await listing.value
        check(library.loading && library.error == nil && AuthController.expired == 0,
              "an earlier library failure cannot unlock a refresh or mark the session expired")
        feed.shelves.removeFirst().resume(returning: ["active"])
        await refresh.value
        check(!library.loading && library.shelves == ["active"], "the most recent shelf request wins")
        auth.sessionEpoch += 1
        check(!library.isCurrent(auth), "library rows are hidden before the new account's task starts")
        let failure = Task { await library.load(auth: auth) }
        await until { feed.shelves.count == 1 }
        feed.shelves.removeFirst().resume(throwing: URLError(.notConnectedToInternet))
        await failure.value
        check(library.error != nil && library.shelves.isEmpty, "a failed new account load cannot retain old shelves")
        auth.signedIn = false
        await library.load(auth: auth)
        check(!library.loading && library.error == nil, "sign-out clears the online error for device playlists")
    }

    @MainActor static func checkGenres() async {
        let facts = ArtistFacts.shared
        let http = GuardedHTTP.shared
        check(!ArtistFacts.genresEnabled, "Replay requires a Last.fm key")
        PlatformSettings.shared.key = "fixture"
        check(ArtistFacts.genresEnabled, "Replay reads its Last.fm key from secret storage")
        await facts.warmup(artists: ["Example"])
        await http.setReply(.success)
        await facts.warmup(artists: ["Example"])
        let genres = await facts.genresFor("Example")
        check(genres == ["Rock"], "temporary connectivity failures do not block genre lookup for two weeks")
        await http.setReply(.cancelled)
        let cancelled = Task { await facts.warmup(artists: ["A", "B", "C"]) }
        await cancelled.value
        let afterCancel = await http.requests
        check(cancelled.isCancelled && afterCancel == 3, "closing Replay stops the remaining genre requests")
        await http.setReply(.disabled)
        await facts.warmup(artists: ["D", "E", "F"])
        let afterDisable = await http.requests
        check(!ArtistFacts.genresEnabled && afterDisable == 4, "turning off genre lookup halts an active batch")
    }
}
