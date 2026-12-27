import Foundation
// Exercise real drag distances independently of the simulator's touch sampling.
for (x, y, seconds, start, expected) in [
    (-72.0, 8.0, 0.5, 20.0, 1), (70, 5, 0.12, 220, -1),
    (-50, 80, 0.2, 220, 0), (3, 80, 0.15, 180, 0),
    (0, 0, 0.8, 220, 0), (1, 1, 0.1, 40, -1), (0, 2, 0.1, 220, 1)
] {
    precondition(ReplayPageTurn.delta(dx: x, dy: y, duration: seconds, startX: start, width: 320) == expected)
}

import BitChordShared

/// The genre lookup needs Last.fm and a cache folder; Replay only asks whether
/// it is on. Stubbed so this check is the store and nothing else.
enum ArtistFacts {
    static var genresEnabled = false
}

// What Replay's "This Week" is allowed to say, without a real library.
//
// Two failures this exists to catch, both silent:
//
// 1. **A day that starts with the month's totals.** The per-day row is built
//    from the track's running aggregate; copying it whole gave the second day of
//    a track every minute the first day had already accrued, so a week reported
//    more listening than happened.
// 2. **A week that only looks inside one month.** Month buckets are the storage
//    unit, and a calendar week begins mid-month, so a Thursday can belong to a
//    week whose Monday is in the previous month — and to a different file.
//
// Run: scripts/check-listening.sh

var failures = 0

func check(_ label: String, _ condition: Bool) {
    if condition {
        print("  ok   \(label)")
    } else {
        print("  FAIL \(label)")
        failures += 1
    }
}

/// Samples a track the way the playback tick does: one call every four seconds,
/// the first of which only notes the new track. Ten calls leave 36 seconds and
/// one counted play on that day.
func play(_ store: ListeningStore, id: String = "vid1", title: String = "Yellow",
          on day: Date) {
    for step in 0..<10 {
        store.onSample(
            id: id, title: title, artist: "Coldplay", album: "Parachutes",
            albumId: "album", artistId: "artist", art: nil, duration: 60,
            at: day.addingTimeInterval(Double(step) * 4)
        )
    }
    store.onStopped()
}

func day(_ year: Int, _ month: Int, _ dayOfMonth: Int, hour: Int = 20) -> Date {
    var components = DateComponents()
    components.year = year
    components.month = month
    components.day = dayOfMonth
    components.hour = hour
    return Calendar.current.date(from: components)!
}

func near(_ a: Double, _ b: Double, _ tolerance: Double = 1) -> Bool {
    abs(a - b) <= tolerance
}

ListeningStore.persistenceDisabled = true

/// A store with an empty library of its own. Each case gets one: they share a
/// disk folder otherwise, and a case that rolls a month over writes the month it
/// leaves behind, which the next case would read.
func withStore(_ body: (ListeningStore) -> Void) {
    let folder = FileManager.default.temporaryDirectory
        .appendingPathComponent("bitchord-listening-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    ListeningStore.folderOverride = folder
    defer { try? FileManager.default.removeItem(at: folder) }
    body(ListeningStore())
}

print("listening store")

withStore { _ in
    struct Export: Decodable { let months: [ListeningStore.StoredBucket] }
    let key = ListeningStore.monthKey()
    let file = ListeningStore.folderOverride!.appendingPathComponent(key + ".json")
    let art = "https://test-user:test-pass@art.invalid/cover.jpg?signature=test-signature#test-fragment"
    let remote = "webdav:https://test-user:test-pass@share.invalid/Album%201/One.flac?token=test-signature"
    let plain = "webdav:https://share.invalid/Album%201/Two.flac"
    let local = "/Music/Track @ home #1.flac"
    let legacy = "webdav:old-host?token=test-signature&return=https://share.invalid/"
    let tracks = [remote, plain, plain + "?key=test-signature", local, legacy].map {
        ListeningStore.Track(id: $0, title: "Song", artist: "Artist", albumId: art, artistId: art,
                             art: art, ms: 60_000, plays: 1)
    }
    let entry = ListeningStore.NameEntry(name: "Name", art: art, id: art, ms: 60_000, plays: 1)
    let month = ListeningStore.StoredBucket(version: 2, month: key, tracks: tracks, artists: [entry], albums: [entry],
                                             dayTracks: [key + "-01": tracks])
    let original = try! JSONEncoder().encode(month)
    try! original.write(to: file)
    let store = ListeningStore()
    let data = store.exportJSON()!
    let raw = String(decoding: data, as: UTF8.self)
    let exported = try! JSONDecoder().decode(Export.self, from: data).months.first { $0.month == key }!
    let ids = Set(exported.tracks.map(\.id))
    check("backups exclude inline credentials, signed queries and fragments across all Replay rows",
          !raw.contains("test-") && ids.contains("webdav:https://share.invalid/Album%201/One.flac")
          && exported.artists.first?.art == "https://art.invalid/cover.jpg")
    check("a signed and unsigned file at the same path round-trip without merging statistics",
          ids.count == 5 && ids.contains(plain) && ids.contains(local) && ListeningStore.decodeBackup(data) != nil
          && Set(exported.dayTracks![key + "-01"]!.map(\.id)) == ids)
    check("export does not change the source library", (try? Data(contentsOf: file)) == original
          && store.trackMetadata()[remote]?.art == art)
    let domain = "bitchord.replay.import." + UUID().uuidString
    let defaults = UserDefaults(suiteName: domain)!
    defer { defaults.removePersistentDomain(forName: domain) }
    let importer = ListeningStore(defaults: defaults)
    let rowArchive = try! JSONEncoder().encode([month])
    let envelope = try! JSONSerialization.data(withJSONObject: [
        "version": 2, "months": try! JSONSerialization.jsonObject(with: rowArchive)
    ])
    for archive in [rowArchive, envelope] {
        let backup = ListeningStore.decodeBackup(archive)!
        check("older archives restore through the same credential boundary", importer.restore(backup) { true })
        let disk = try! Data(contentsOf: file)
        let mirror = defaults.data(forKey: "listening_stats_v1")!
        let restored = try! JSONDecoder().decode(ListeningStore.StoredBucket.self, from: disk)
        let restoredIDs = Set(restored.tracks.map(\.id))
        check("restored month, all-time cache and playback metadata omit old credentials",
              [disk, mirror].allSatisfy { !String(decoding: $0, as: UTF8.self).contains("test-") } &&
              importer.trackMetadata()[remote] == nil)
        check("sanitized import retains local paths, per-day identity and all plays",
              restoredIDs.count == tracks.count && restoredIDs.contains(local) && restoredIDs.contains(plain) &&
              Set(restored.dayTracks![key + "-01"]!.map(\.id)) == restoredIDs &&
              restored.tracks.reduce(0) { $0 + $1.plays } == 5 &&
              restored.tracks.reduce(0.0) { $0 + $1.ms } == 300_000)
    }
}

withStore { _ in
    let folder = ListeningStore.folderOverride!
    var track = ListeningStore.Track(id: "cached", title: "Older title", artist: "Artist", album: nil,
        albumId: nil, artistId: nil, art: "https://art.invalid/old", ms: 1, plays: 1, last: 100)
    let older = ListeningStore.StoredBucket(month: "2026-01", tracks: [track])
    track.title = "Current title"; track.art = "https://art.invalid/current"; track.last = 200
    let newer = ListeningStore.StoredBucket(month: "2026-02", tracks: [track])
    let first = folder.appendingPathComponent("2026-01.json"), second = folder.appendingPathComponent("2026-02.json")
    let firstBytes = try! JSONEncoder().encode(older), secondBytes = try! JSONEncoder().encode(newer)
    try! firstBytes.write(to: first); try! secondBytes.write(to: second)
    let snapshot = ListeningStore.savedTrackMetadata()
    check("offline artwork migration reads the latest saved track metadata", snapshot["cached"]?.title == track.title && snapshot["cached"]?.art == track.art)
    check("background metadata snapshot leaves listening files unchanged", (try! Data(contentsOf: first)) == firstBytes && (try! Data(contentsOf: second)) == secondBytes)
}

// A week that begins in March and ends in April: Monday 30 March 2026 through
// Thursday 2 April 2026.
let thursday = day(2026, 4, 2)
let monday = day(2026, 3, 30)
let tuesday = day(2026, 3, 31)
let previousWeek = day(2026, 3, 20)

do {
    let track = ListeningStore.Track(id: "fixture", title: "Track", artist: "Artist", ms: 1_000, plays: 1)
    let valid = ListeningStore.StoredBucket(month: "2026-03", tracks: [track],
        dayTracks: ["2026-03-31": [track]], dayHours: ["2026-03-31": [1_000]])
    func accepted(_ month: ListeningStore.StoredBucket) -> Bool {
        ListeningStore.decodeBackup(try! JSONEncoder().encode([month])) != nil
    }
    check("legacy partial hour histograms remain readable", accepted(valid))
    var invalid = valid
    invalid.tracks[0].plays = Int.max
    check("impossible play counters are rejected before restore", !accepted(invalid))
    invalid = valid
    invalid.albums = [.init(name: "Album", ms: -1, plays: 1)]
    check("negative album durations cannot enter Replay", !accepted(invalid))
    invalid = valid
    invalid.dayTracks = ["2026-03-31": [track, track]]
    check("duplicate day rows are rejected", !accepted(invalid))
    invalid = valid
    invalid.dayHours = ["2026-04-01": [1_000]]
    check("hour keys must belong to the stored month", !accepted(invalid))
    invalid = valid
    invalid.hours = [Double.greatestFiniteMagnitude]
    check("oversized playback durations are rejected", !accepted(invalid))
    let brokenLegacy = ListeningStore.Bucket(tracks: [track.id: track], days: ["invalid": 3_000])
    check("legacy imports never silently discard unreadable dates",
          ListeningStore.decodeBackup(try! JSONEncoder().encode(brokenLegacy)) == nil)

    withStore { _ in
        let entries = [("A", "B\u{1f}C"), ("A\u{1f}B", "C"), ("A", "C")].map {
            ListeningStore.NameEntry(name: $0.0, sub: $0.1, ms: 1000, plays: 1)
        }
        let month = ListeningStore.StoredBucket(month: "2026-03", albums: entries)
        let file = ListeningStore.folderOverride!.appendingPathComponent("2026-03.json")
        try! JSONEncoder().encode(month).write(to: file)
        let albums = ListeningStore().summary().albums
        check("same-name albums and embedded separators retain independent rankings and tap targets",
              albums.count == 3 && Set(albums.map(\.id)).count == 3)
    }

    withStore { _ in
        let folder = ListeningStore.folderOverride!
        let limit = 253_402_300_800_000.0
        let saturated = ListeningStore.Track(id: "limit", title: "Song", artist: "Coldplay",
                                              ms: limit, plays: Int(Int32.max))
        let name = ListeningStore.NameEntry(name: "Coldplay", ms: limit, plays: Int(Int32.max))
        let hours = Array(repeating: limit, count: 24)
        let month = ListeningStore.StoredBucket(month: "2026-03", tracks: [saturated],
            artists: [name, name], hours: hours, days: [31: limit],
            dayTracks: ["2026-03-31": [saturated]], dayHours: ["2026-03-31": hours])
        try! JSONEncoder().encode(month).write(to: folder.appendingPathComponent("2026-03.json"))
        let store = ListeningStore()
        play(store, id: "limit", on: tuesday)
        play(store, id: "next", on: thursday)
        let saved = ListeningStore.savedTrackMetadata()["limit"]
        check("a play and duplicate artist merge at the counter limit leave the entire month readable",
              saved?.plays == Int(Int32.max) && saved?.ms == limit)
        check("an exported saturated library can be restored again", store.exportJSON().flatMap(ListeningStore.decodeBackup) != nil)
        play(store, id: "", on: thursday)
        play(store, id: "bad-time", on: Date(timeIntervalSince1970: .infinity))
        let ids = store.smartPlaylistHistory()
        check("invalid playback samples cannot invalidate a whole month", ids[""] == nil && ids["bad-time"] == nil)
    }

    withStore { _ in
        let folder = ListeningStore.folderOverride!
        let suite = "bitchord-rebuild-\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(Data("damaged".utf8), forKey: "listening_stats_v1")
        var recent = track
        recent.title = "Newest"; recent.last = 5000
        let older = folder.appendingPathComponent("2026-03.json")
        let newer = folder.appendingPathComponent("2026-04.json")
        try! JSONEncoder().encode(valid).write(to: older)
        try! JSONEncoder().encode(ListeningStore.StoredBucket(month: "2026-04", tracks: [recent])).write(to: newer)
        let history = ListeningStore(defaults: defaults).smartPlaylistHistory()[track.id]
        check("damaged all-time preferences rebuild counts and the latest metadata from saved months",
              history?.plays == 2 && history?.last == 5000 && history?.title == recent.title)
        let link = folder.appendingPathComponent("2026-05.json")
        let external = folder.appendingPathComponent("non-month")
        var other = track; other.id = "elsewhere"
        try! JSONEncoder().encode(ListeningStore.StoredBucket(month: "2026-05", tracks: [other])).write(to: external)
        try! FileManager.default.createSymbolicLink(at: link, withDestinationURL: external)
        check("metadata migration does not read through linked month files", ListeningStore.savedTrackMetadata()[other.id] == nil)
    }
    withStore { store in
        let folder = ListeningStore.folderOverride!
        let directory = folder.appendingPathComponent("2000-01.json", isDirectory: true)
        try! FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let note = directory.appendingPathComponent("note")
        let damaged = folder.appendingPathComponent("2000-02.json")
        let original = Data("preserve".utf8)
        try! original.write(to: note)
        try! original.write(to: damaged)
        for index in 0..<38 {
            let key = String(format: "%04d-%02d", 2001 + index / 12, 1 + index % 12)
            try! JSONEncoder().encode(ListeningStore.StoredBucket(month: key)).write(to: folder.appendingPathComponent(key + ".json"))
        }
        play(store, on: tuesday)
        play(store, on: thursday)
        check("month pruning keeps damaged files and similarly named directories",
              (try? Data(contentsOf: note)) == original && (try? Data(contentsOf: damaged)) == original
              && !FileManager.default.fileExists(atPath: folder.appendingPathComponent("2001-01.json").path))
    }

    withStore { _ in
        let path = ListeningStore.folderOverride!.appendingPathComponent("2026-03.json")
        try! JSONEncoder().encode(valid).write(to: path)
        let store = ListeningStore()
        play(store, on: tuesday)
        let week = store.summary(period: .thisWeek, now: thursday)
        check("recording into a legacy short daily histogram preserves old and new hours",
              near(week.hourOfDay[0], 1_000) && near(week.hourOfDay[20], 36_000))
    }
    withStore { _ in
        let path = ListeningStore.folderOverride!.appendingPathComponent("2026-03.json")
        let duplicate = ListeningStore.StoredBucket(month: "2026-03", tracks: [track, track])
        try! JSONEncoder().encode(duplicate).write(to: path)
        check("duplicate saved rows do not enter the listening index", ListeningStore.savedTrackMetadata().isEmpty)
        try! JSONEncoder().encode(ListeningStore.StoredBucket(month: "2026-04", tracks: [track])).write(to: path)
        check("a mismatched month filename cannot contribute a second copy", ListeningStore.savedTrackMetadata().isEmpty)
        let original = try! Data(contentsOf: path)
        let reopened = ListeningStore()
        play(reopened, on: tuesday)
        play(reopened, on: thursday)
        let files = try! FileManager.default.contentsOfDirectory(at: ListeningStore.folderOverride!, includingPropertiesForKeys: nil)
        check("recording after a damaged month preserves its original bytes",
              files.contains { $0.lastPathComponent.hasPrefix("damaged-2026-03-") && (try? Data(contentsOf: $0)) == original })
    }
}

withStore { store in
    play(store, on: monday)
    play(store, on: tuesday)

    let week = store.summary(period: .thisWeek, now: thursday)

    // 36 seconds each day, and one play each day. The bug this guards against
    // starts Tuesday with Monday's total, which reads as 108 seconds.
    check("two days are 72 seconds, not three days' worth", near(week.totalMs, 72_000))
    check("two plays", week.totalPlays == 2)
    check("the song has both days", near(week.songs.first?.ms ?? 0, 72_000))
    check("the song has both plays", week.songs.first?.plays == 2)
    check("one song, not one per day", week.distinctSongs == 1)
    check("an artist from both days", near(week.artists.first?.ms ?? 0, 72_000))
}

// The week reaches across the month boundary: Tuesday's listening is in March's
// file and Thursday's in April's.
withStore { store in
    play(store, on: tuesday)
    play(store, on: thursday)
    let week = store.summary(period: .thisWeek, now: thursday)
    check("a week crossing months counts both sides", near(week.totalMs, 72_000))
    check("and both plays", week.totalPlays == 2)
}

// Listening before the week started is not part of it.
withStore { store in
    play(store, on: previousWeek)
    play(store, on: monday)
    let week = store.summary(period: .thisWeek, now: thursday)
    let month = store.summary(period: .thisMonth, now: thursday)
    let year = store.summary(period: .thisYear, now: thursday)
    check("the week leaves out last week", near(week.totalMs, 36_000))
    check("the month is April only", near(month.totalMs, 0))
    check("the year has everything", near(year.totalMs, 72_000))
}

// A sample repeated on one day keeps adding to that day, not to the month's copy.
withStore { store in
    play(store, on: monday)
    play(store, on: monday.addingTimeInterval(3600))
    let week = store.summary(period: .thisWeek, now: thursday)
    check("two sessions in one day are 72 seconds", near(week.totalMs, 72_000))
}

// The week has an hour histogram of its own, built from its days alone: last
// week's evening listening is not this week's peak.
withStore { store in
    play(store, on: previousWeek.addingTimeInterval(20 * 3600))
    play(store, on: tuesday.addingTimeInterval(9 * 3600))
    let week = store.summary(period: .thisWeek, now: thursday)
    let hour = Calendar.current.component(.hour, from: tuesday.addingTimeInterval(9 * 3600))
    check("the week's hours are its own", near(week.hourOfDay.reduce(0, +), 36_000))
    check("and peak where it was played", week.hourOfDay.indices.max(by: { week.hourOfDay[$0] < week.hourOfDay[$1] }) == hour)
}

withStore { store in
    let now = day(2026, 3, 5)
    let boundary = Calendar.current.date(byAdding: .day, value: -30, to: now)!
    var rule = SmartPlaylist()
    rule.recency = .outside
    check("unplayed songs qualify for rediscovery", rule.matches(plays: 0, last: nil, now: now))
    rule.recency = .within
    rule.minimumPlays = 1
    check("threshold includes the boundary", rule.matches(plays: 1, last: boundary.timeIntervalSince1970 * 1000, now: now))
    check("older tracks fall outside the window", !rule.matches(plays: 1, last: boundary.timeIntervalSince1970 * 1000 - 1, now: now))
    check("minimum count combines with recency", !rule.matches(plays: 0, last: now.timeIntervalSince1970 * 1000, now: now))
    var corrupted = rule
    corrupted.days = Int.min
    check("a damaged recency window is ignored safely", !corrupted.matches(plays: 1, last: 0, now: now))
    play(store, on: now)
    let track = store.smartPlaylistHistory()["vid1"]
    check("live playback contributes count and last date", track?.plays == 1 && track?.last == now.addingTimeInterval(36).timeIntervalSince1970 * 1000)
    var local = QueueEntry.youtube(videoId: "/music/saved", title: "Saved track", artist: "Artist")
    local.source = local.id
    local.isLocal = true
    let cached = QueueEntry.youtube(videoId: "vid1", title: "", artist: "")
    let origin = [local.id: cached.id]
    rule.source = .favorites
    rule.offlineOnly = true
    let history = store.smartPlaylistHistory()
    let saved = rule.entries(local: [local], favorites: [cached, cached], origins: origin, history: history, now: now)
    check("cached favorite IDs select one playable local file", saved == [local])
    check("removed downloads disappear", rule.entries(local: [], favorites: [cached], origins: [:], history: history, now: now).isEmpty)
    check("unliked songs disappear", rule.entries(local: [local], favorites: [], origins: origin, history: history, now: now).isEmpty)
    let restored = try? JSONDecoder().decode(SmartPlaylist.self, from: JSONEncoder().encode(rule))
    check("rule round-trips with its identity", restored == rule)
}

withStore { store in
    let now = day(2026, 3, 5)
    play(store, id: "studio", title: "Yellow", on: now)
    play(store, id: "download", title: "Yellow", on: now)
    var rule = SmartPlaylist()
    rule.source = .live
    rule.minimumPlays = 2
    let seeds = LivePlaylistSong.qualifying(rule, history: store.smartPlaylistHistory(), now: now)
    check("studio plays qualify the song before any live version is played", seeds.count == 1 && seeds.first?.title == "Yellow")
    let song = LivePlaylistSong(title: "Yellow", artist: "Coldplay")
    let tokyo = QueueEntry.youtube(videoId: "tokyo", title: "Yellow (Live in Tokyo)", artist: "Coldplay")
    let london = QueueEntry.youtube(videoId: "london", title: "Yellow", artist: "Coldplay", albumName: "Live at Wembley")
    let studio = QueueEntry.youtube(videoId: "studio", title: "Yellow", artist: "Coldplay")
    let cover = QueueEntry.youtube(videoId: "cover", title: tokyo.title, artist: "Tribute Band")
    let other = QueueEntry.youtube(videoId: "other", title: "Yellow Submarine (Live)", artist: "Coldplay")
    check("different performances of one song qualify", [tokyo, london].allSatisfy(song.accepts))
    check("studio, tribute and similarly named songs are excluded", [studio, cover, other].allSatisfy { !song.accepts($0) })
    check("live in a song name is not concert metadata", !LivePlaylistSong(title: "Live Forever", artist: "Oasis").accepts(.youtube(videoId: "single", title: "Live Forever", artist: "Oasis")))
    check("Japanese live version suffix is recognized", LivePlaylistSong.baseTitle("夜（ライブ版）", artist: "歌手") == "夜")
    var studioAlbum = studio
    studioAlbum.albumName = "Live and Learn"
    check("ordinary album titles cannot qualify studio audio", !song.accepts(studioAlbum))
    studioAlbum.albumName = "武道館ライブ盤"
    check("an explicitly labeled Japanese live album qualifies", song.accepts(studioAlbum))
    rule.preferredShows = [song.id: london]
    let restored = try? JSONDecoder().decode(SmartPlaylist.self, from: JSONEncoder().encode(rule))
    check("chosen performance survives relaunch", restored?.preferredShows?[song.id]?.id == london.id)
    rule.minimumPlays = 3
    check("below-threshold songs are removed", LivePlaylistSong.qualifying(rule, history: store.smartPlaylistHistory(), now: now).isEmpty)
}

do {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let archive = folder.appendingPathComponent("counts.json")
    let importer = ImportedListeningHistory(file: archive)
    func fixture(_ name: String, _ rows: [[String: Any]]) throws -> URL {
        let url = folder.appendingPathComponent(name)
        try JSONSerialization.data(withJSONObject: rows).write(to: url)
        return url
    }
    let dates = ["2026-03-01T10:00:00Z", "2026-03-02T10:00:00.123Z"]
    let youtube = dates.map { ["title": "Watched Yellow", "time": $0,
        "titleUrl": "https://www.youtube.com/watch?v=yellow", "subtitles": [["name": "Coldplay - Topic"]]] as [String: Any] }
    let spotify = dates.map { ["ts": $0, "spotify_track_uri": "spotify:track:yellow", "ms_played": 30000,
        "master_metadata_track_name": "Yellow", "master_metadata_album_artist_name": "Coldplay"] as [String: Any] }
    var short = spotify[0]
    short["ms_played"] = 29999
    var ordinaryVideo = youtube[0]
    ordinaryVideo["subtitles"] = [["name": "News"]]
    let files = try [fixture("youtube.json", youtube + [ordinaryVideo]), fixture("spotify.json", spotify + [short])]
    let imported = try await importer.importFiles(files)
    check("two services import four music plays and skip unrelated records", imported.added == 4 && imported.skipped == 2)
    let reopened = ImportedListeningHistory(file: archive)
    let repeatImport = try await reopened.importFiles(files)
    check("overlapping files remain deduplicated after relaunch", repeatImport.added == 0 && repeatImport.duplicates == 4)
    let counts = try await reopened.counts()
    withStore { store in
        let date = day(2026, 3, 5)
        var rule = SmartPlaylist()
        rule.source = .live
        rule.minimumPlays = 5
        check("four imported plays stay below threshold", LivePlaylistSong.qualifying(rule, history: [:], now: date, imported: counts).isEmpty)
        play(store, on: date)
        check("one local play plus four imported plays qualifies", LivePlaylistSong.qualifying(rule, history: store.smartPlaylistHistory(), now: date, imported: counts).map(\.title) == ["Yellow"])
    }
    var vevo = youtube[0]
    vevo["title"] = "Watched Coldplay - Yellow (Official Video)"
    vevo["titleUrl"] = "https://music.youtube.com/watch?v=official"
    vevo["subtitles"] = [["name": "ColdplayVEVO"]]
    let videoFile = try fixture("music.json", [vevo])
    _ = try await reopened.importFiles([videoFile])
    let combined = try await reopened.counts()
    check("official music video joins the same five-play song", combined.count == 1 && combined.first?.plays == 5)
    let damaged = Data("broken archive".utf8)
    try damaged.write(to: archive)
    let recovery = ImportedListeningHistory(file: archive)
    let restored = try await recovery.importFiles(files)
    let backups = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        .filter { $0.lastPathComponent.hasPrefix("imported-listening-damaged-") }
    let saved = try backups.first.map { try Data(contentsOf: $0) }
    check("valid import recovers damaged archive and preserves original", restored.recoveredArchive && restored.added == 4 && saved == damaged)
    let inconsistent = Data(#"{"keys":["one"],"songs":{"one":{"title":"Track","artist":"Artist","plays":2,"last":1000}}}"#.utf8)
    try inconsistent.write(to: archive)
    let recovered = try await ImportedListeningHistory(file: archive).importFiles(files)
    let recoveryFiles = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        .filter { $0.lastPathComponent.hasPrefix("imported-listening-damaged-") }
    check("decodable but inconsistent counts are preserved separately and rebuilt from the import",
          recovered.recoveredArchive && recovered.added == 4 && recoveryFiles.contains { (try? Data(contentsOf: $0)) == inconsistent })
    let fresh = ImportedListeningHistory(file: folder.appendingPathComponent("fresh.json"))
    do {
        _ = try await fresh.importFiles([files[0], folder.appendingPathComponent("missing")])
        check("invalid batch throws", false)
    } catch {
        check("failed batch adds nothing", try await fresh.counts().isEmpty)
    }
    let linked = folder.appendingPathComponent("link.json")
    try FileManager.default.createSymbolicLink(at: linked, withDestinationURL: files[1])
    let oversized = try fixture("large.json", [])
    let writer = try FileHandle(forWritingTo: oversized)
    try writer.truncate(atOffset: UInt64(LibraryFile.maximumArchiveBytes + 1))
    try writer.close()
    for invalid in [linked, oversized, folder] {
        let result = try? await fresh.importFiles([files[0], invalid])
        let empty = try await fresh.counts().isEmpty
        check("a linked, oversized or non-file history source cancels the full batch", result == nil && empty)
    }
    let original = try Data(contentsOf: archive)
    let alias = folder.appendingPathComponent("counts-link.json")
    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: archive)
    let linkedImport = try? await ImportedListeningHistory(file: alias).importFiles([videoFile])
    check("a linked counts archive is never replaced or followed",
          linkedImport == nil && LibraryFile.kind(at: alias) == .other && (try? Data(contentsOf: archive)) == original)
    let legacy = Data(#"{"keys":["a","b"],"songs":{"old":{"title":"Yellow","artist":"Coldplay","plays":1,"last":1000},"other":{"title":"YELLOW","artist":"Coldplay","plays":1,"last":2000}}}"#.utf8)
    try legacy.write(to: archive)
    let migrated = try await ImportedListeningHistory(file: archive).counts()
    check("renormalizing legacy song keys retains every play and newest timestamp",
          migrated.count == 1 && migrated[0].plays == 2 && migrated[0].last == 2000)
} catch {
    check("history import failed: \(error)", false)
}

withStore { store in
    let now = day(2026, 12, 31)
    let title = String(repeating: "真夜中に聴いた長い曲名", count: 9)
    check("empty annual deck contains only its cover", AnnualReplayPage.pages(for: store.summary(period: .thisYear, now: now)) == [.cover])
    play(store, id: "previous", on: day(2025, 12, 31))
    play(store, id: "b", title: title, on: day(2026, 3, 12))
    play(store, id: "a", on: day(2026, 7, 1))
    play(store, id: "next", on: day(2027, 1, 1))
    let releaseMorning = day(2026, 12, 1, hour: 10)
    let before = AnnualReplaySeason.reminderYears(after: releaseMorning.addingTimeInterval(-1))
    let after = AnnualReplaySeason.reminderYears(after: releaseMorning)
    check("prepare this December reminder until 10 local time", before.first == 2026 && after.first == 2027)
    check("future reminders each have their own year", Array(after) == [2027, 2028, 2029, 2030])
    let reminder = AnnualReplaySeason.reminderComponents(year: 2027)
    check("year-specific notification is dated December 1 at 10 local time",
          reminder.year == 2027 && reminder.month == 12 && reminder.day == 1 && reminder.hour == 10 && reminder.minute == 0)
    let december = AnnualReplaySeason(at: day(2026, 12, 1, hour: 0))
    let january = AnnualReplaySeason(at: day(2027, 1, 31))
    check("annual card opens in December and keeps its year through January", december?.year == 2026 && december == january)
    check("annual card is absent on both sides of the season",
          AnnualReplaySeason(at: day(2026, 11, 30)) == nil && AnnualReplaySeason(at: day(2027, 2, 1, hour: 0)) == nil)
    let instant = ISO8601DateFormatter().date(from: "2027-01-31T15:00:00Z")!
    check("availability follows local midnight", AnnualReplaySeason(at: instant, timeZone: TimeZone(identifier: "Asia/Tokyo")!) == nil
          && AnnualReplaySeason(at: instant, timeZone: TimeZone(identifier: "America/New_York")!)?.year == 2026)
    if let january {
        let seasonal = store.summary(period: .thisYear, now: january.referenceDate)
        let ordinary = store.summary(period: .thisYear, now: day(2027, 1, 31))
        check("January seasonal and ordinary cards read different recording years",
              seasonal.label == "2026" && seasonal.songs.map(\.id) == ["a", "b"]
              && ordinary.label == "2027" && ordinary.songs.map(\.id) == ["next"])
    }
    let year = store.summary(period: .thisYear, now: now)
    let pages = AnnualReplayPage.pages(for: year)
    check("year boundaries exclude both adjacent years", near(year.totalMs, 72_000) && year.songs.map(\.id) == ["a", "b"])
    check("coverage begins and ends on observed days", year.months.first?.first == "2026-03-12" && year.months.last?.last == "2026-07-01")
    check("wave keeps the two populated months", year.months.map(\.number) == [3, 7] && year.months.allSatisfy { near($0.ms, 36_000) })
    check("tied day is stable", year.busiestDay == "2026-03-12")
    check("preserve the full title and missing artwork", year.songs.last?.title == title && year.months.first?.peakDayCover?.art == nil)
    check("equal durations receive equal ranks", AnnualReplayPage.rank(1, times: year.songs.map(\.ms)) == 1)
    let tiedTimes = [120.0, 120, 90, 80, 80]
    check("poster and countdown use competition ranks", tiedTimes.indices.map {
        String(format: "%02d", AnnualReplayPage.rank($0, times: tiedTimes))
    } == ["01", "01", "03", "04", "04"])
    let share = "https://music.example:443/dav/Music/"
    let source = "https://music.example/dav/Music/Disc%201/Song.flac"
    var remote = year.songs[0]
    remote.id = "webdav:" + source
    let entry = remote.replayWebDAVEntry(fileURL: source, shareURL: share)
    check("history restores a remote entry without a queue or library listing",
          entry?.id == remote.id && entry?.source == source && entry?.isLocal == true &&
          entry?.title == remote.title && entry?.artist == remote.artist)
    for otherShare in ["", "https://other.example/dav/Music", "https://music.example/dav/Mu",
                       "https://music.example:8443/dav/Music", "http://music.example/dav/Music"] {
        check("history does not reopen a previous share", remote.replayWebDAVEntry(fileURL: source, shareURL: otherShare) == nil)
    }
    let alias = "https://media.example/library/Song.flac"
    remote.id = "webdav:" + alias
    check("listed alternate URL restores the exact WebDAV source",
          remote.replayWebDAVEntry(fileURL: alias, shareURL: share, listed: true)?.source == alias)
    check("changing share invalidates the previous listing",
          remote.replayWebDAVEntry(fileURL: alias, shareURL: share, listed: false) == nil)
    check("a cleared configuration cannot authorize a listed alias",
          remote.replayWebDAVEntry(fileURL: alias, shareURL: "", listed: true) == nil)
    check("a history row cannot leave the share folder", remote.replayWebDAVEntry(
        fileURL: "https://music.example/dav/Music/%2E%2E/private.flac", shareURL: share) == nil)
    check("sparse countdown skips empty slots, albums and genres", pages == [.cover, .minutes, .wave, .month, .day, .artist(0), .song(1), .song(0), .hour(20), .summary])
    var full = year
    full.songs = Array(repeating: year.songs[0], count: 7)
    full.artists = Array(repeating: year.artists[0], count: 6)
    let countdown = AnnualReplayPage.pages(for: full)
    check("both countdowns run fifth to first", Array(countdown[5..<15]) == [.artist(4), .artist(3), .artist(2), .artist(1), .artist(0), .song(4), .song(3), .song(2), .song(1), .song(0)])
    full.hourOfDay[8] = full.hourOfDay[20]
    check("no single favorite hour on a tie", !AnnualReplayPage.pages(for: full).contains(.hour(20)))
    let monthly = ReplayMonth(.init(month: "2026-02", tracks: [year.songs[0]]))
    check("month-only history never invents a day", monthly?.first == "2026-02" && monthly?.last == "2026-02")
}

withStore { store in
    let year = 2024
    let track = ListeningStore.Track(id: "recorded", title: "Silt", artist: "Coast", album: "One",
        albumId: nil, artistId: nil, art: "fixture-cover", ms: 90_000, plays: 2)
    let legacy = ListeningStore.StoredBucket(month: "2024-01", tracks: [track], days: [31: 12_000])
    let dated = ListeningStore.StoredBucket(month: "2024-02", tracks: [track],
        artists: [.init(name: "Coast", ms: 90_000, plays: 2)],
        albums: [.init(name: "One", ms: 90_000, plays: 2), .init(name: "Two", ms: 5_000, plays: 1)],
        hours: [90_000], days: [29: 90_000], dayTracks: ["2024-02-29": [track]])
    for bucket in [legacy, dated] {
        let url = ListeningStore.folderOverride!.appendingPathComponent(bucket.month + ".json")
        try! JSONEncoder().encode(bucket).write(to: url)
    }
    let annual = store.summary(period: .thisYear, now: day(year, 12, 31))
    check("migration never attributes lifetime track time to the host month", annual.songs.first?.ms == 90_000 && annual.totalMs == 102_000)
    check("leap day and its cover come from the same dated row", annual.busiestDay == "2024-02-29" && annual.months.last?.peakDayCover?.art == "fixture-cover")
    check("monthly cover is local evidence and migrated day has none", annual.months.first?.cover == nil && annual.months.last?.cover?.art == "fixture-cover")
    check("two albums and repeat listening enable the album page", AnnualReplayPage.pages(for: annual).contains(.album))
    var tagged = annual
    tagged.genres = [.init(name: "Ambient", ms: 20, browseId: nil), .init(name: "Jazz", ms: 10, browseId: nil)]
    check("two tags with a leader enable the genre page", AnnualReplayPage.pages(for: tagged).contains(.genre))
    tagged.genres[1].ms = 20
    check("tied tags do not imply a favorite", !AnnualReplayPage.pages(for: tagged).contains(.genre))
}

// v1 fixtures retain only native calendar strings plus timestamped daily rows.
// They must still open after changing the device calendar to Gregorian.
withStore { store in
    func write(_ key: String, dates: [(Int, Date, String)]) {
        var bucket = ListeningStore.StoredBucket(month: key)
        for (nativeDay, date, id) in dates {
            let row = ListeningStore.Track(id: id, title: id, artist: "Band", album: "Record",
                ms: 60_000, plays: 1, last: date.timeIntervalSince1970 * 1000)
            bucket.days[nativeDay] = row.ms
            bucket.tracks.append(row)
            if bucket.dayTracks == nil { bucket.dayTracks = [:] }
            bucket.dayTracks?[String(format: "%@-%02d", key, nativeDay)] = [row]
        }
        let url = ListeningStore.folderOverride!.appendingPathComponent(key + ".json")
        try! JSONEncoder().encode(bucket).write(to: url)
    }
    write("0008-12", dates: [(8, day(2026, 12, 8), "era")])
    write("5787-04", dates: [(20, day(2026, 12, 30), "dec"), (23, day(2027, 1, 2), "jan")])
    let prior = store.summary(period: .thisYear, now: day(2026, 12, 1))
    let next = store.summary(period: .thisYear, now: day(2027, 1, 15))
    check("legacy era and lunar months combine once under Gregorian December",
          prior.label == "2026" && near(prior.totalMs, 120_000) && prior.months.map(\.key) == ["2026-12"]
          && Set(prior.songs.map(\.id)) == ["era", "dec"])
    check("a legacy month crossing New Year contributes only the matching January day",
          next.label == "2027" && next.months.first?.first == "2027-01-02" && next.songs.map(\.id) == ["jan"])
}

check("display durations distinguish seconds and minutes", replayDuration(59_000) != replayDuration(60_000))
var clock = ReplayPageClock()
clock.run(true, at: 100)
clock.run(false, at: 102)
check("pause preserves two seconds", clock.time(at: 200) == 2)
clock.run(true, at: 210)
check("resume advances only the remaining seconds", clock.time(at: 213) == 5 && clock.time(at: 220) == 6)
clock.reset()
check("new page restarts the clock", clock.time(at: 250) == 0)
check("step forward, back and clamp either end", ReplayPageClock.step(0, by: 1, count: 3) == 1
    && ReplayPageClock.step(1, by: -1, count: 3) == 0
    && ReplayPageClock.step(0, by: -1, count: 3) == 0 && ReplayPageClock.step(2, by: 1, count: 3) == 2)

await checkProgressiveLiveSearch()

// A save queued just before midnight must not replace the final March totals.
do {
    let suite = "bitchord-listening-test-\(UUID())"
    let defaults = UserDefaults(suiteName: suite)!
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
    ListeningStore.folderOverride = folder
    ListeningStore.persistenceDisabled = false
    defer {
        ListeningStore.persistenceDisabled = true
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: folder)
    }
    let store = ListeningStore(defaults: defaults)
    func sample(_ date: Date) {
        store.onSample(id: "midnight", title: "Track", artist: "Artist", album: nil,
                       albumId: nil, artistId: nil, art: nil, duration: 60, at: date)
    }
    func recorded(_ key: String) -> Double? {
        let url = folder.appendingPathComponent(key + ".json")
        guard let data = try? Data(contentsOf: url) else { return nil }
        return (try? JSONDecoder().decode(ListeningStore.StoredBucket.self, from: data))?.tracks.first?.ms
    }
    sample(tuesday)
    sample(tuesday.addingTimeInterval(4))
    for _ in 0..<100 where recorded("2026-03") == nil {
        try await Task.sleep(for: .milliseconds(20))
    }
    check("March was initially saved", recorded("2026-03") == 4_000)
    await Task.yield()
    sample(tuesday.addingTimeInterval(8))
    sample(tuesday.addingTimeInterval(12))
    sample(thursday)
    try await Task.sleep(for: .milliseconds(2_400))
    check("a delayed save cannot erase the final samples of the previous month",
          recorded("2026-03") == 12_000 && recorded("2026-04") == 4_000)
}

print("")
if failures == 0 {
    print("all listening checks passed")
} else {
    print("\(failures) listening checks failed")
    exit(1)
}
