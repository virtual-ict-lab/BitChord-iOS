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
    }
}
