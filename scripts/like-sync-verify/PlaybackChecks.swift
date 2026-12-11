import Foundation

@main struct PlaybackChecks {
    @MainActor static func main() async throws {
        var passes = 0
        func check(_ condition: Bool, _ reason: String) {
            precondition(condition, reason)
            passes += 1
        }
        let id = "a0b9C_Z-dEf"
        let other = "BBBBBBBBBBB"
        let song = QueueEntry.youtube(videoId: id, title: "Test", artist: "Artist")
        var plain = song
        plain.source = ""
        let file = "/library/selected.m4a"
        let lookup = { (path: String) -> String? in path == file ? id : nil }
        check(song.ratingVideoID(managedIDForPath: lookup) == id, "YouTube selection")
        check(plain.ratingVideoID(managedIDForPath: lookup) == id, "Song without explicit yt prefix")
        for source in ["saavn:" + id, "src:" + id, "yt:" + other, "https://private.invalid/audio"] {
            var row = song; row.source = source
            check(row.ratingVideoID(managedIDForPath: lookup) == nil, "external or inconsistent selection")
        }
        for invalid in ["", "local", "AAAAAAAAAA!", "AAAAAAAAAAé"] {
            let row = QueueEntry.youtube(videoId: invalid, title: "Invalid", artist: "")
            check(row.catalogueRatingID == nil, "invalid catalogue ID")
        }
        var local = song; local.isLocal = true; local.source = file
        check(local.ratingVideoID(managedIDForPath: lookup) == id, "known managed path")
        for source in ["/elsewhere/selected.m4a", "yt:" + id, "https://server/track.m4a"] {
            local.source = source
            check(local.ratingVideoID(managedIDForPath: lookup) == nil, "unverified local or WebDAV identity")
        }
        check(song.unambiguousRatingID(aliases: []) == id, "legacy selected track")
        check(plain.unambiguousRatingID(aliases: ["yt:\(id)|\(id)", "|\(id)"]) == id, "two representations of the same selection")
        check(song.unambiguousRatingID(aliases: ["yt:\(other)|\(other)"]) == nil, "two different selections for one audio file")

        var displayedStatus = ""
        let menu = PresentedTrackRating(videoID: id, status: displayedStatus, generation: 5)
        displayedStatus = "LIKE"
        check(menu.likeTarget == "LIKE", "a late LIKE does not invert the displayed Like action")
        displayedStatus = "DISLIKE"
        check(menu.dislikeTarget == "DISLIKE", "a late DISLIKE does not invert the displayed Dislike action")
        let dislikeMenu = PresentedTrackRating(videoID: id, status: displayedStatus, generation: 5)
        displayedStatus = "INDIFFERENT"
        check(dislikeMenu.dislikeTarget == "INDIFFERENT", "Undo Dislike stays an undo after the cache changes")
        let likeMenu = PresentedTrackRating(videoID: id, status: "LIKE", generation: 5)
        check(likeMenu.likeTarget == "INDIFFERENT", "Remove Like stays an explicit removal")

        let sync = CurrentRatingRefresh(debounce: .milliseconds(15))
        var ids: [String] = [], forced: [Bool] = []
        func select(_ id: String?, account: Int = 1, available: Bool = true) {
            sync.update(.init(videoID: id, accountEpoch: account, available: available)) { id, force in
                ids.append(id); forced.append(force)
            }
        }
        func waitFor(_ count: Int) async throws {
            for _ in 0..<200 {
                if ids.count >= count { return }
                try await Task.sleep(for: .milliseconds(5))
            }
            preconditionFailure("timed out waiting for \(count) reads")
        }
        select("A"); select("B"); select("C"); select("C")
        try await waitFor(1)
        check(ids == ["C"] && forced == [false], "rapid nexts and duplicate view updates only read the settled track")
        select("D"); select("D", available: false)
        try await Task.sleep(for: .milliseconds(50))
        check(ids == ["C"], "background, offline or sign-out cancels a pending lookup")
        select("D"); try await waitFor(2)
        check(ids == ["C", "D"] && forced.last == true, "foreground/connected transition revalidates")
        select("D", account: 2); try await waitFor(3)
        check(ids == ["C", "D", "D"] && forced.last == true, "account switch revalidates the same song")
        select("E", account: 2); select(nil, account: 2)
        try await Task.sleep(for: .milliseconds(50))
        check(ids.count == 3, "a private file cancels a pending catalogue lookup")
        print("PASS \(passes) rating identity and playback refresh checks")
    }
}
