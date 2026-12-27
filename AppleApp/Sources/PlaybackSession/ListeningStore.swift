import Foundation
import BitChordShared

private var listeningCalendar: Calendar {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = .current
    return calendar
}

/// How far back a Replay reaches — same three chips as upstream `ReplayPeriod`.
/// Named separately from the UI's `ReplayPeriod` so both can compile until Replay
/// binds `summary(period:)`.
enum ListeningPeriod: String, CaseIterable, Sendable, Identifiable {
    case thisWeek
    case thisMonth
    case thisYear
    case allTime

    var id: String { rawValue }

    var chip: String {
        switch self {
        case .thisWeek: "This Week"
        case .thisMonth: "This Month"
        case .thisYear: "This Year"
        case .allTime: "All Time"
        }
    }

    func covers(month: String, now: Date = Date()) -> Bool {
        let cal = listeningCalendar
        switch self {
        case .allTime: return true
        case .thisWeek:
            // A week can straddle two months, so both are read: the file of the
            // month the week started in, and the current one.
            guard let start = Self.weekStart(now) else { return month == ListeningStore.monthKey(now) }
            return month == ListeningStore.monthKey(start) || month == ListeningStore.monthKey(now)
        case .thisYear:
            return month.hasPrefix(String(format: "%04d", cal.component(.year, from: now)))
        case .thisMonth:
            return month == ListeningStore.monthKey(now)
        }
    }

    /// The start of the calendar week `now` falls in — Monday in most locales.
    static func weekStart(_ now: Date = Date()) -> Date? {
        Calendar.current.dateInterval(of: .weekOfYear, for: now)?.start
    }

    func label(now: Date = Date()) -> String {
        let cal = listeningCalendar
        switch self {
        case .thisWeek:
            guard let start = Self.weekStart(now) else { return "This Week" }
            let fmt = DateFormatter()
            fmt.calendar = listeningCalendar
            fmt.dateFormat = "d MMM"
            return "\(fmt.string(from: start)) – \(fmt.string(from: now))"
        case .thisMonth:
            let fmt = DateFormatter()
            fmt.calendar = listeningCalendar
            fmt.dateFormat = "MMMM yyyy"
            return fmt.string(from: now)
        case .thisYear:
            return String(cal.component(.year, from: now))
        case .allTime:
            return "All Time"
        }
    }
}

/// Local listening aggregates for Replay — monthly JSON buckets, same idea as
/// upstream `ListeningStats`: add on the way in, merge a handful of months
/// when Replay asks. The open month is in memory; the rest live on disk.
/// Not `@MainActor` so ReplayView's static `load` can call `summary(period:)`
/// without a hop — samples still come from the playback MainActor.
final class ListeningStore {
    static let shared = ListeningStore()

    private let v1Key = "listening_stats_v1"
    private let defaults: UserDefaults
    private var currentId: String?
    private var lastSampleAt: Date?
    private var playedThisTrack: TimeInterval = 0
    private var playCounted = false

    /// Persistence, off the main thread and coalesced.
    ///
    /// [`onSample`] is driven by the playback tick, four times a second, and it
    /// used to end in [`persist`] — which is two JSON encodes, an atomic file
    /// write with a remove/move pair, and a `UserDefaults` encode, all on the
    /// main thread. That was the app's largest source of main-thread I/O while
    /// music played, and it is felt twice over: the UI hitches, and the audio
    /// decoder — which used to run in the same priority band — loses the CPU it
    /// needs to keep the output ring fed.
    ///
    /// Updating the in-memory model is cheap and stays where it is. Encoding and
    /// writing it is not, so that half moves to a serial background queue, and
    /// bursts are coalesced: only the newest snapshot is written, and a write
    /// that lands while another is queued replaces it rather than joining a
    /// queue. State below is main-thread only; the writer hops back to clear it.
    private let persistQueue = DispatchQueue(
        label: "app.bitchord.BitChord.listening-persist",
        qos: .utility
    )
    /// Fastest the store will rewrite the disk while a track is playing. The
    /// model is in memory regardless, so the exposure is at most this much
    /// listening time if the app is killed outright.
    private let persistInterval: TimeInterval = 2
    private var pendingPersist: (month: StoredBucket, bucket: Bucket)?
    private var persistRunning = false
    private var persistenceGeneration = 0
    // Accessed only on persistQueue. A delayed snapshot belongs to the library
    // that scheduled it, even if a backup has since replaced that library.
    private var diskGeneration = 0
    private var checkedMonthOnDisk: String?
    private var lastPersistAt = Date.distantPast
    /// Filled by Replay after `ArtistFacts.warmup` so genre ranking is MainActor-cheap.
    var knownGenres: [String: [String]] = [:]

    /// v1 all-time mirror so existing ReplayView / Settings backup still decode
    /// `listening_stats_v1` until the UI worker binds `summary(period:)`.
    struct Bucket: Codable {
        var tracks: [String: Track] = [:]
        var days: [String: Double] = [:]
        var restoreID: UUID?
    }

    struct Track: Codable, Identifiable {
        var id: String
        var title: String
        var artist: String
        var album: String?
        var albumId: String?
        var artistId: String?
        var art: String?
        var ms: Double
        var plays: Int
        var last: Double?
    }

    struct NameEntry: Codable {
        var name: String
        var sub: String?
        var art: String?
        var id: String?
        var ms: Double
        var plays: Int
    }

    /// One calendar month on disk — upstream `StoredBucket`.
    struct StoredBucket: Codable {
        var version: Int = 1
        var month: String
        var tracks: [Track] = []
        var artists: [NameEntry] = []
        var albums: [NameEntry] = []
        var hours: [Double] = Array(repeating: 0, count: 24)
        var days: [Int: Double] = [:]
        /// Day key ("2026-10-23") → that day's tracks. Optional so a file
        /// written before F12 still decodes.
        var dayTracks: [String: [Track]]? = nil
        /// Day key → that day's listening by hour (24 values, ms), so the week
        /// has an hour histogram of its own. Optional for the same reason.
        var dayHours: [String: [Double]]? = nil
    }

    private struct ExportEnvelope: Codable {
        var version: Int = 2
        var months: [StoredBucket]
    }

    private struct LegacyFormat: Decodable {
        enum Keys: String, CodingKey { case months, version }
        let isLegacy: Bool
        init(from decoder: Decoder) throws {
            let keys = try decoder.container(keyedBy: Keys.self)
            isLegacy = !keys.contains(.months) && (!keys.contains(.version) || (try? keys.decode(Int.self, forKey: .version)) == 1)
        }
    }

    private struct OpenBucket {
        var key: String
        var tracks: [String: Track] = [:]
        var artists: [String: NameEntry] = [:]
        var albums: [String: NameEntry] = [:]
        var hours: [Double] = Array(repeating: 0, count: 24)
        var days: [Int: Double] = [:]
        /// Per-day track totals, for the week Replay. Only recent days are kept.
        var dayTracks: [String: [Track]] = [:]
        var dayHours: [String: [Double]] = [:]

        func snapshot() -> StoredBucket {
            StoredBucket(
                version: 2, month: key,
                tracks: Array(tracks.values),
                artists: Array(artists.values),
                albums: Array(albums.values),
                hours: hours,
                days: days,
                dayTracks: dayTracks,
                dayHours: dayHours
            )
        }

        static func from(_ stored: StoredBucket) -> OpenBucket {
            // Earlier exports may contain just the first few hours. New samples
            // can index any of the 24 hours, both in a month and within a day.
            func fullDay(_ values: [Double]) -> [Double] {
                var hours = Array(repeating: 0.0, count: 24)
                for (i, value) in values.prefix(24).enumerated() { hours[i] = value }
                return hours
            }
            var artists: [String: NameEntry] = [:]
            for entry in stored.artists {
                let lead = ListeningStore.primaryArtist(entry.name) ?? entry.name
                let key = lead.lowercased()
                if var existing = artists[key] {
                    ListeningStore.increment(&existing.ms, by: entry.ms)
                    ListeningStore.increment(&existing.plays, by: entry.plays)
                    if existing.art == nil { existing.art = entry.art }
                    if existing.id == nil { existing.id = entry.id }
                    artists[key] = existing
                } else {
                    artists[key] = NameEntry(
                        name: lead, sub: entry.sub, art: entry.art,
                        id: entry.id, ms: entry.ms, plays: entry.plays
                    )
                }
            }
            var albums: [String: NameEntry] = [:]
            for entry in stored.albums {
                let key = ListeningStore.albumKey(entry.name, entry.sub ?? "")
                if var existing = albums[key] {
                    ListeningStore.increment(&existing.ms, by: entry.ms)
                    ListeningStore.increment(&existing.plays, by: entry.plays)
                    if existing.art == nil { existing.art = entry.art }
                    if existing.id == nil { existing.id = entry.id }
                    albums[key] = existing
                } else {
                    albums[key] = entry
                }
            }
            return OpenBucket(
                key: stored.month,
                tracks: Dictionary(uniqueKeysWithValues: stored.tracks.map { ($0.id, $0) }),
                artists: artists,
                albums: albums,
                hours: fullDay(stored.hours),
                days: stored.days,
                dayTracks: stored.dayTracks ?? [:],
                dayHours: stored.dayHours?.mapValues(fullDay) ?? [:]
            )
        }
    }

    private var open: OpenBucket
    /// All-time v1 mirror (tracks + ISO day keys).
    private var bucket: Bucket

    private static let keepMonths = 36
    private static let maxTracks = 600
    private static let maxNames = 400

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        Self.recoverInterruptedRestore()
        let nowKey = Self.monthKey()
        if let stored = Self.readMonth(nowKey) {
            open = OpenBucket.from(stored)
        } else {
            open = OpenBucket(key: nowKey)
        }
        let cached = defaults.data(forKey: v1Key).flatMap { try? JSONDecoder().decode(Bucket.self, from: $0) }
        bucket = Self.allTimeAfterRestore(cached)
        migrateV1IfNeeded()
    }

    func onSample(
        id: String, title: String, artist: String, album: String?,
        albumId: String?, artistId: String?, art: String?, duration: Double,
        at now: Date = Date()
    ) {
        guard !id.isEmpty, Self.validMilliseconds(now.timeIntervalSince1970 * 1000) else { return }
        if id != currentId {
            currentId = id
            lastSampleAt = now
            playedThisTrack = 0
            playCounted = false
            return
        }
        guard let last = lastSampleAt else { lastSampleAt = now; return }
        let step = min(now.timeIntervalSince(last), 4)
        lastSampleAt = now
        guard step > 0 else { return }
        playedThisTrack += step
        let length = duration > 0 ? duration : 0
        let threshold = length > 0 ? min(max(length / 2, 30), 240) : 30
        let counts = !playCounted && playedThisTrack >= threshold
        if counts { playCounted = true }
        let playedMs = step * 1000
        record(
            id: id, title: title, artist: artist, album: album,
            albumId: albumId, artistId: artistId, art: art,
            playedMs: playedMs, countsAsPlay: counts, at: now
        )
        persist()
    }

    func onStopped() {
        currentId = nil
        lastSampleAt = nil
        persist()
    }

    func persist() {
        #if DEBUG
        if Self.persistenceDisabled { return }
        #endif
        pendingPersist = (open.snapshot(), bucket)
        schedulePersist()
    }

    /// Starts a writer unless one is already running or the interval has not
    /// elapsed. The snapshot taken in `persist` is always the newest, so a
    /// burst of samples collapses into one write of the final state — and the
    /// write that lands while another is queued replaces it instead of queueing
    /// behind it.
    private func schedulePersist() {
        guard !persistRunning, let snapshot = pendingPersist else { return }
        pendingPersist = nil
        persistRunning = true
        let wait = max(0, persistInterval - Date().timeIntervalSince(lastPersistAt))
        let generation = persistenceGeneration
        persistQueue.asyncAfter(deadline: .now() + wait) { [weak self] in
            guard let self else { return }
            if self.diskGeneration == generation {
                self.writeMonth(snapshot.month)
                if let data = try? JSONEncoder().encode(snapshot.bucket) {
                    self.defaults.set(data, forKey: self.v1Key)
                }
            }
            DispatchQueue.main.async {
                guard self.persistenceGeneration == generation else { return }
                self.lastPersistAt = Date()
                self.persistRunning = false
                // Anything recorded while this ran still has to land.
                self.schedulePersist()
            }
        }
    }

    /// Called after the disk writer switched to another month or restored library.
    /// A timer belonging to the old month must neither write nor finish a new save.
    private func resetPersistence(to generation: Int) {
        persistenceGeneration = generation
        pendingPersist = nil
        persistRunning = false
        lastPersistAt = .distantPast
    }

    /// All-time Replay — existing call sites keep working.
    func summary(includeGenres: Bool = true) -> ReplaySummary {
        summary(period: .allTime, includeGenres: includeGenres)
    }

    /// Period-filtered top songs / artists / albums / genres.
    func summary(
        period: ListeningPeriod,
        includeGenres: Bool = true,
        now: Date = Date()
    ) -> ReplaySummary {
        persist()
        if period == .thisWeek { return weekSummary(includeGenres: includeGenres, now: now) }
        let projection = period == .allTime ? nil : projectedBuckets(period: period, now: now)
        let months = projection?.rankings ?? collected(period: period, now: now)
        var tracks: [String: Track] = [:]
        var artists: [String: NameEntry] = [:]
        var albums: [String: NameEntry] = [:]
        var hours = Array(repeating: 0.0, count: 24)
        var days: [String: Double] = [:]
        var earliest: String?

        for month in months {
            // A migrated v1 file can attach lifetime track totals to its last
            // month. When those exceed the entire month's dated listening,
            // they cannot support a ranking for this year.
            let datedMs = month.days.values.reduce(0, +)
            let ambiguous = period == .thisYear && datedMs > 0
                && month.tracks.reduce(0) { $0 + $1.ms } > datedMs + 1
            for entry in month.tracks where !ambiguous {
                if var existing = tracks[entry.id] {
                    existing.ms += entry.ms
                    existing.plays += entry.plays
                    if existing.album == nil { existing.album = entry.album }
                    if existing.albumId == nil { existing.albumId = entry.albumId }
                    if existing.artistId == nil { existing.artistId = entry.artistId }
                    if existing.art == nil { existing.art = entry.art }
                    tracks[entry.id] = existing
                } else {
                    tracks[entry.id] = entry
                }
            }
            for entry in month.artists {
                let lead = Self.primaryArtist(entry.name) ?? entry.name
                let key = lead.lowercased()
                if var existing = artists[key] {
                    existing.ms += entry.ms
                    existing.plays += entry.plays
                    if existing.art == nil { existing.art = entry.art }
                    if existing.id == nil { existing.id = entry.id }
                    artists[key] = existing
                } else {
                    artists[key] = NameEntry(
                        name: lead, sub: entry.sub, art: entry.art,
                        id: entry.id, ms: entry.ms, plays: entry.plays
                    )
                }
            }
            for entry in month.albums {
                let key = Self.albumKey(entry.name, entry.sub ?? "")
                if var existing = albums[key] {
                    existing.ms += entry.ms
                    existing.plays += entry.plays
                    if existing.art == nil { existing.art = entry.art }
                    if existing.id == nil { existing.id = entry.id }
                    albums[key] = existing
                } else {
                    albums[key] = entry
                }
            }
            for (i, value) in month.hours.prefix(24).enumerated() {
                hours[i] += value
            }
        }
        let chartBuckets = projection?.charts ?? months
        for month in chartBuckets {
            for (day, ms) in month.days {
                let iso = "\(month.month)-\(String(format: "%02d", day))"
                days[iso, default: 0] += ms
            }
            if earliest == nil || month.month < earliest! { earliest = month.month }
        }

        var result = assemble(
            tracks: tracks,
            artists: artists,
            albums: albums,
            hours: hours,
            days: days,
            earliest: earliest,
            period: period,
            includeGenres: includeGenres,
            now: now
        )
        if period == .thisYear {
            result.months = chartBuckets.compactMap(ReplayMonth.init)
            // Daily totals survive track pruning and v1 migration. A month
            // without day rows can still report its retained track time.
            result.totalMs = result.months.reduce(0) { $0 + $1.ms }
        }
        return result
    }

    /// The shared tail of every period: rank what was collected and describe it.
    ///
    /// Split out so the week can be built from its per-day rows and still be
    /// ranked, labelled and described by exactly the same code as a month or a
    /// year.
    private func assemble(
        tracks source: [String: Track],
        artists sourceArtists: [String: NameEntry],
        albums sourceAlbums: [String: NameEntry],
        hours: [Double],
        days: [String: Double],
        earliest: String?,
        period: ListeningPeriod,
        includeGenres: Bool,
        now: Date
    ) -> ReplaySummary {
        let tracks = source
        var artists = sourceArtists
        var albums = sourceAlbums
        if artists.isEmpty || albums.isEmpty {
            for t in tracks.values {
                if sourceArtists.isEmpty {
                    let lead = Self.primaryArtist(t.artist) ?? t.artist
                    let key = lead.lowercased()
                    var row = artists[key] ?? NameEntry(name: lead, sub: nil, art: t.art, id: t.artistId, ms: 0, plays: 0)
                    row.ms += t.ms
                    row.plays += t.plays
                    artists[key] = row
                }
                if sourceAlbums.isEmpty, let album = t.album, !album.isEmpty {
                    let key = Self.albumKey(album, t.artist)
                    var row = albums[key] ?? NameEntry(name: album, sub: t.artist, art: t.art, id: t.albumId, ms: 0, plays: 0)
                    row.ms += t.ms
                    row.plays += t.plays
                    albums[key] = row
                }
            }
        }

        let withGenres = includeGenres && ArtistFacts.genresEnabled
        var genres: [Ranked] = []
        if withGenres {
            var genreMs: [String: Double] = [:]
            for artist in artists.values {
                for genre in (knownGenres[artist.name] ?? []) {
                    genreMs[genre, default: 0] += artist.ms
                }
            }
            genres = genreMs.map { Ranked(name: $0.key, ms: $0.value, browseId: nil) }
                .sorted(by: Ranked.precedes).prefix(10).map { $0 }
        }

        let songs = tracks.values.sorted(by: Track.precedes)
        let busiest = days.filter { $0.value > 0 }.min { $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value }
        return ReplaySummary(
            totalMs: tracks.values.reduce(0) { $0 + $1.ms },
            totalPlays: tracks.values.reduce(0) { $0 + $1.plays },
            songs: Array(songs.prefix(10)),
            artists: artists.values.map {
                Ranked(name: $0.name, ms: $0.ms, browseId: $0.id, plays: $0.plays,
                       sub: $0.sub, art: $0.art)
            }
                .sorted(by: Ranked.precedes).prefix(10).map { $0 },
            albums: albums.values.map {
                Ranked(name: $0.name, ms: $0.ms, browseId: $0.id, plays: $0.plays,
                       sub: $0.sub, art: $0.art)
            }
                .sorted(by: Ranked.precedes).prefix(10).map { $0 },
            genres: genres,
            busiestDay: busiest.map { $0.key },
            busiestDayMs: busiest?.value ?? 0,
            hourOfDay: hours,
            period: period,
            label: period.label(now: now),
            distinctSongs: tracks.count,
            distinctArtists: artists.count,
            distinctAlbums: albums.count,
            since: earliest
        )
    }

    /// Replay for the calendar week so far.
    ///
    /// Built from the per-day rows rather than the month totals, because a week
    /// begins mid-month and is not a subset of any one bucket. Artists and albums
    /// are derived from the week's tracks by the same rules the month aggregation
    /// uses, and the hour histogram is the sum of the week's per-day hours (days
    /// recorded before those were kept contribute none).
    private func weekSummary(includeGenres: Bool, now: Date) -> ReplaySummary {
        let cal = listeningCalendar
        let start = ListeningPeriod.weekStart(now) ?? now
        let firstDay = cal.startOfDay(for: start)

        var tracks: [String: Track] = [:]
        var artists: [String: NameEntry] = [:]
        var albums: [String: NameEntry] = [:]
        var days: [String: Double] = [:]
        var hours = Array(repeating: 0.0, count: 24)

        for month in projectedBuckets(period: .thisWeek, now: now).charts {
            for (day, values) in month.dayHours ?? [:] {
                guard let date = Self.date(fromDayKey: day), date >= firstDay, date <= now else { continue }
                for (i, value) in values.prefix(24).enumerated() { hours[i] += value }
            }
            for (day, entries) in month.dayTracks ?? [:] {
                guard let date = Self.date(fromDayKey: day), date >= firstDay, date <= now else { continue }
                for entry in entries {
                    if var existing = tracks[entry.id] {
                        existing.ms += entry.ms
                        existing.plays += entry.plays
                        if existing.art == nil { existing.art = entry.art }
                        tracks[entry.id] = existing
                    } else {
                        tracks[entry.id] = entry
                    }
                    if let lead = Self.primaryArtist(entry.artist) {
                        let key = lead.lowercased()
                        var row = artists[key] ?? NameEntry(
                            name: lead, sub: nil, art: entry.art, id: entry.artistId,
                            ms: 0, plays: 0
                        )
                        row.ms += entry.ms
                        row.plays += entry.plays
                        if row.id == nil { row.id = entry.artistId }
                        if row.art == nil { row.art = entry.art }
                        artists[key] = row
                    }
                    if let album = entry.album, !album.isEmpty {
                        let key = Self.albumKey(album, entry.artist)
                        var row = albums[key] ?? NameEntry(
                            name: album, sub: entry.artist, art: entry.art, id: entry.albumId,
                            ms: 0, plays: 0
                        )
                        row.ms += entry.ms
                        row.plays += entry.plays
                        if row.id == nil { row.id = entry.albumId }
                        if row.art == nil { row.art = entry.art }
                        albums[key] = row
                    }
                    days[day, default: 0] += entry.ms
                }
            }
        }

        return assemble(
            tracks: tracks,
            artists: artists,
            albums: albums,
            hours: hours,
            days: days,
            earliest: ListeningStore.monthKey(start),
            period: .thisWeek,
            includeGenres: includeGenres,
            now: now
        )
    }

    /// Names for the playback cache, which stores audio and a hash rather than
    /// titles. The newest play wins, because a track's name can be corrected and
    /// the cache is keyed by the audio, not by the name in force when it landed.
    /// A read-only snapshot for background cache migration. It must not call
    /// persist() or touch the live playback counters from a background executor.
    static func savedTrackMetadata() -> [String: Track] {
        var out: [String: Track] = [:]
        for key in monthFiles() {
            for track in readMonth(key)?.tracks ?? [] {
                if let previous = out[track.id], (previous.last ?? 0) > (track.last ?? 0) { continue }
                out[track.id] = track
            }
        }
        return out
    }

    func trackMetadata() -> [String: Track] {
        persist()
        var out: [String: Track] = [:]
        for month in collected(period: .allTime) {
            for track in month.tracks {
                if let existing = out[track.id], (existing.last ?? 0) > (track.last ?? 0) { continue }
                out[track.id] = track
            }
        }
        return out
    }

    /// Latest recorded play time for each track, in milliseconds since epoch.
    /// Replay's display summary intentionally keeps only its ten top songs;
    /// Autoplay needs the full recency map so repeats outside that short list
    /// still count as recently heard.
    func lastPlayedByTrack() -> [String: Double] {
        persist()
        var result: [String: Double] = [:]
        for month in collected(period: .allTime) {
            for track in month.tracks {
                guard let last = track.last else { continue }
                result[track.id] = max(result[track.id] ?? 0, last)
            }
        }
        return result
    }

    func smartPlaylistHistory() -> [String: Track] {
        var result = bucket.tracks
        for (id, last) in lastPlayedByTrack() {
            let latest = max(result[id]?.last ?? 0, last)
            result[id]?.last = latest
        }
        return result
    }

    static let smartHistoryChanged = Notification.Name("SmartPlaylistListeningHistoryChanged")

    func exportJSON() -> Data? {
        // Replay may skip a damaged file for display. Doing that in a backup
        // would silently replace a complete history with a partial one on restore.
        let current = open.snapshot()
        guard Self.validMonth(current.month), Self.valid(current) else { return nil }
        var months = [current]
        let folder = Self.folder
        if LibraryFile.kind(at: folder) != .missing {
            guard Self.hasDirectory,
                  let files = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            else { return nil }
            for file in files where file.pathExtension == "json" {
                let key = file.deletingPathExtension().lastPathComponent
                guard Self.validMonth(key) else { continue }
                guard LibraryFile.kind(at: file) == .regular, let month = Self.readMonth(key) else { return nil }
                if key != current.month { months.append(month) }
            }
        }
        months.sort { $0.month < $1.month }
        return try? JSONEncoder().encode(ExportEnvelope(months: Self.forBackup(months)))
    }

    /// WebDAV IDs can contain the original file URL, including credentials in
    /// older libraries and temporary signatures in current listings. Sanitize
    /// the transferred copy in both directions, leaving local playback intact.
    private static func backupReference(_ value: String) -> String? {
        guard value.contains("@") || value.contains("?") || value.contains("#") else { return value }
        if value.hasPrefix("/") && !value.hasPrefix("//") { return value }
        let start: String.Index
        if value.hasPrefix("//") {
            start = value.startIndex
        } else if let scheme = value.range(of: #"(?i)https?://"#, options: .regularExpression) {
            start = scheme.lowerBound
        } else {
            return value.lowercased().hasPrefix("webdav:") ? nil : value
        }
        if value.prefix(7).lowercased() == "webdav:", value[..<start].lowercased() != "webdav:" { return nil }
        let raw = String(value[start...])
        guard !raw.contains("\\"), var parts = URLComponents(string: raw),
              let host = parts.host, !host.isEmpty, !host.contains("@") else { return nil }
        parts.password = nil
        parts.user = nil
        parts.query = nil
        parts.fragment = nil
        guard let address = parts.string else { return nil }
        return String(value[..<start]) + address
    }

    private static func forBackup(_ months: [StoredBucket]) -> [StoredBucket] {
        // Signed versions can resolve to the same path. Keep distinct statistics
        // and use one alias per original ID across all months and daily rows.
        var reserved = Set<String>()
        for month in months {
            reserved.formUnion(month.tracks.lazy.map(\.id))
            for rows in (month.dayTracks ?? [:]).values { reserved.formUnion(rows.lazy.map(\.id)) }
        }
        var aliases: [String: String] = [:]
        func track(_ original: Track) -> Track {
            var row = original
            if let alias = aliases[original.id] {
                row.id = alias
            } else {
                let clean = backupReference(original.id)
                if clean != original.id {
                    row.id = clean.flatMap { reserved.insert($0).inserted ? $0 : nil } ?? "unavailable:\(UUID())"
                    aliases[original.id] = row.id
                }
            }
            row.art = row.art.flatMap(backupReference)
            row.albumId = row.albumId.flatMap(backupReference)
            row.artistId = row.artistId.flatMap(backupReference)
            return row
        }
        func name(_ original: NameEntry) -> NameEntry {
            var row = original
            row.art = row.art.flatMap(backupReference)
            row.id = row.id.flatMap(backupReference)
            return row
        }
        return months.map { original in
            var month = original
            month.tracks = original.tracks.map(track)
            month.dayTracks = original.dayTracks?.mapValues { $0.map(track) }
            month.artists = original.artists.map(name)
            month.albums = original.albums.map(name)
            return month
        }
    }

    struct Backup {
        fileprivate let months: [StoredBucket]
    }

    static func decodeBackup(_ data: Data) -> Backup? {
        let months: [StoredBucket]
        if let envelope = try? JSONDecoder().decode(ExportEnvelope.self, from: data),
           envelope.version == 2, !envelope.months.isEmpty {
            months = envelope.months
        } else if let legacy = try? JSONDecoder().decode([StoredBucket].self, from: data), !legacy.isEmpty {
            months = legacy
        } else if (try? JSONDecoder().decode(LegacyFormat.self, from: data))?.isLegacy == true,
                  let bucket = try? JSONDecoder().decode(Bucket.self, from: data), valid(bucket) {
            months = monthsFromV1(bucket)
        } else {
            return nil
        }
        var seenMonths = Set<String>()
        for month in months {
            guard validMonth(month.month), valid(month), seenMonths.insert(month.month).inserted else { return nil }
        }
        // Older archives can contain user info or signed URLs even when this
        // version would never export them. Clean before rebuilding any mirror.
        return Backup(months: forBackup(months))
    }

    func restore(_ backup: Backup, applyingPreferences: () -> Bool) -> Bool {
        importMonths(backup.months, applyingPreferences: applyingPreferences)
    }

    // MARK: - Record

    private func record(
        id: String, title: String, artist: String, album: String?,
        albumId: String?, artistId: String?, art: String?,
        playedMs: Double, countsAsPlay: Bool, at: Date
    ) {
        rolloverIfNeeded(at)
        var track = open.tracks[id] ?? Track(
            id: id, title: title, artist: artist, album: album,
            albumId: albumId, artistId: artistId, art: art, ms: 0, plays: 0, last: nil
        )
        track.title = title
        track.artist = artist
        if track.album == nil { track.album = album }
        if track.albumId == nil { track.albumId = albumId }
        if track.artistId == nil { track.artistId = artistId }
        if track.art == nil { track.art = art }
        Self.increment(&track.ms, by: playedMs)
        if countsAsPlay { Self.increment(&track.plays, by: 1) }
        track.last = at.timeIntervalSince1970 * 1000
        open.tracks[id] = track

        if let lead = Self.primaryArtist(artist) {
            let key = lead.lowercased()
            var row = open.artists[key] ?? NameEntry(name: lead, sub: nil, art: art, id: artistId, ms: 0, plays: 0)
            Self.increment(&row.ms, by: playedMs)
            if countsAsPlay { Self.increment(&row.plays, by: 1) }
            if row.id == nil { row.id = artistId }
            if row.art == nil { row.art = art }
            open.artists[key] = row
        }

        if let album, !album.isEmpty {
            let key = Self.albumKey(album, artist)
            var row = open.albums[key] ?? NameEntry(name: album, sub: artist, art: art, id: albumId, ms: 0, plays: 0)
            Self.increment(&row.ms, by: playedMs)
            if countsAsPlay { Self.increment(&row.plays, by: 1) }
            if row.id == nil { row.id = albumId }
            if row.art == nil { row.art = art }
            open.albums[key] = row
        }

        // The week's summary is built from the days themselves, because a week
        // crosses the month boundary the other buckets are keyed on.
        let dayKey = Self.isoDay(at)
        var dayTracks = open.dayTracks[dayKey] ?? []
        if let index = dayTracks.firstIndex(where: { $0.id == id }) {
            Self.increment(&dayTracks[index].ms, by: playedMs)
            if countsAsPlay { Self.increment(&dayTracks[index].plays, by: 1) }
            dayTracks[index].last = track.last
            dayTracks[index].title = track.title
            dayTracks[index].artist = track.artist
        } else {
            // Only what this call listened to. `track` is the month's running
            // total, so copying it gave a day the whole month's minutes the
            // moment a second day started.
            dayTracks.append(Track(
                id: id, title: title, artist: artist, album: album,
                albumId: albumId, artistId: artistId, art: art,
                ms: playedMs, plays: countsAsPlay ? 1 : 0, last: track.last
            ))
        }
        open.dayTracks[dayKey] = dayTracks

        let hour = listeningCalendar.component(.hour, from: at)
        if hour >= 0 && hour < 24 {
            Self.increment(&open.hours[hour], by: playedMs)
            var dayHours = open.dayHours[dayKey] ?? Array(repeating: 0, count: 24)
            Self.increment(&dayHours[hour], by: playedMs)
            open.dayHours[dayKey] = dayHours
        }
        let day = listeningCalendar.component(.day, from: at)
        Self.increment(&open.days[day, default: 0], by: playedMs)
        pruneOpen()

        // All-time v1 mirror for ReplayView until it binds period summaries.
        var v1 = bucket.tracks[id] ?? Track(
            id: id, title: title, artist: artist, album: album,
            albumId: albumId, artistId: artistId, art: art, ms: 0, plays: 0, last: nil
        )
        v1.title = title
        v1.artist = artist
        if let album { v1.album = album }
        Self.increment(&v1.ms, by: playedMs)
        if countsAsPlay { Self.increment(&v1.plays, by: 1) }
        let previousMinute = v1.last.map { floor($0 / 60_000) }
        v1.last = track.last
        bucket.tracks[id] = v1
        if countsAsPlay || previousMinute != track.last.map({ floor($0 / 60_000) }) {
            NotificationCenter.default.post(name: Self.smartHistoryChanged, object: v1)
        }
        let iso = Self.isoDay(at)
        Self.increment(&bucket.days[iso, default: 0], by: playedMs)
    }

    private func rolloverIfNeeded(_ at: Date) {
        let key = Self.monthKey(at)
        guard open.key != key else { return }
        let previous = open.snapshot()
        let generation = persistenceGeneration + 1
        persistQueue.sync {
            diskGeneration = generation
            writeMonth(previous)
        }
        resetPersistence(to: generation)
        open = Self.readMonth(key).map(OpenBucket.from) ?? OpenBucket(key: key)
        pruneFolder()
    }

    /// How many days of per-day tracks a month bucket keeps. The week needs a
    /// fortnight at most; a little more costs nothing and covers a stale clock.
    private static let keptDays = 21

    private func pruneOpen() {
        if open.dayTracks.count > Self.keptDays {
            let keep = open.dayTracks.keys.sorted().suffix(Self.keptDays)
            open.dayTracks = open.dayTracks.filter { keep.contains($0.key) }
        }
        if open.dayHours.count > Self.keptDays {
            let keep = open.dayHours.keys.sorted().suffix(Self.keptDays)
            open.dayHours = open.dayHours.filter { keep.contains($0.key) }
        }
        if open.tracks.count > Self.maxTracks {
            let drop = open.tracks.values.sorted { $0.ms < $1.ms }.prefix(open.tracks.count - Self.maxTracks)
            drop.forEach { open.tracks.removeValue(forKey: $0.id) }
        }
        if open.artists.count > Self.maxNames {
            let drop = open.artists.sorted { $0.value.ms < $1.value.ms }.prefix(open.artists.count - Self.maxNames)
            drop.forEach { open.artists.removeValue(forKey: $0.key) }
        }
        if open.albums.count > Self.maxNames {
            let drop = open.albums.sorted { $0.value.ms < $1.value.ms }.prefix(open.albums.count - Self.maxNames)
            drop.forEach { open.albums.removeValue(forKey: $0.key) }
        }
    }

    // MARK: - Months on disk

    private func collected(period: ListeningPeriod, now: Date = Date()) -> [StoredBucket] {
        var keys = Set(Self.monthFiles())
        keys.insert(open.key)
        return keys.sorted()
            .filter { period.covers(month: $0, now: now) }
            .compactMap { key in
                if key == open.key { return open.snapshot() }
                return Self.readMonth(key)
            }
    }

    // Project legacy calendar keys on read; keep the original files for backup.
    private func projectedBuckets(period: ListeningPeriod, now: Date) -> (rankings: [StoredBucket], charts: [StoredBucket]) {
        let year = listeningCalendar.component(.year, from: now)
        var rankings: [StoredBucket] = []
        var charts: [String: StoredBucket] = [:]
        let keys = Set(Self.monthFiles()).union([open.key])
        for key in keys.sorted() {
            // Skip unrelated modern Gregorian files before decoding track data.
            if let y = Int(key.prefix(4)), abs(y - year) <= 2,
               !period.covers(month: key, now: now) { continue }
            guard let raw = key == open.key ? open.snapshot() : Self.readMonth(key) else { continue }
            let parts = raw.gregorianMonths(near: year)
            let matching = parts.filter { period.covers(month: $0.month, now: now) }
            guard !matching.isEmpty else { continue }
            // Even after pruning daily track rows, the full ranking is exact
            // when all recorded dates fall within the requested period.
            rankings += matching.count == parts.count ? [raw] : matching
            for part in matching {
                guard var merged = charts[part.month] else { charts[part.month] = part; continue }
                for (day, ms) in part.days { merged.days[day, default: 0] += ms }
                merged.tracks += part.tracks
                for (day, rows) in part.dayTracks ?? [:] {
                    if merged.dayTracks == nil { merged.dayTracks = [:] }
                    merged.dayTracks?[day, default: []] += rows
                }
                for (day, hours) in part.dayHours ?? [:] {
                    var combined = merged.dayHours?[day] ?? Array(repeating: 0.0, count: 24)
                    for i in 0..<min(combined.count, hours.count) { combined[i] += hours[i] }
                    if merged.dayHours == nil { merged.dayHours = [:] }
                    merged.dayHours?[day] = combined
                }
                charts[part.month] = merged
            }
        }
        return (rankings, charts.values.sorted { $0.month < $1.month })
    }

    private static func rebuild(_ months: [StoredBucket], restoreID: UUID?) -> Bucket {
        var rebuilt = Bucket(restoreID: restoreID)
        for month in months {
            for track in month.tracks {
                if var existing = rebuilt.tracks[track.id] {
                    let newer = (track.last ?? 0) >= (existing.last ?? 0)
                    let prior = newer ? existing : track
                    if newer { existing = track }
                    increment(&existing.ms, by: prior.ms)
                    increment(&existing.plays, by: prior.plays)
                    if existing.last == nil { existing.last = prior.last }
                    rebuilt.tracks[track.id] = existing
                } else {
                    rebuilt.tracks[track.id] = track
                }
            }
            for (day, ms) in month.days {
                rebuilt.days["\(month.month)-\(String(format: "%02d", day))", default: 0] += ms
            }
        }
        return rebuilt
    }

    @discardableResult
    private func importMonths(_ months: [StoredBucket], applyingPreferences: () -> Bool = { true }) -> Bool {
        let files = FileManager.default
        let live = Self.folder
        let previous = Self.previousFolder
        let parent = live.deletingLastPathComponent()
        let stage = parent.appendingPathComponent(".listening-restore-" + UUID().uuidString)
        let generation = persistenceGeneration + 1
        let restoreID = UUID()
        let rebuilt = Self.rebuild(months, restoreID: restoreID)
        guard Self.valid(rebuilt), let allTime = try? JSONEncoder().encode(rebuilt),
              allTime.count <= LibraryFile.maximumArchiveBytes else { return false }
        do {
            try LibraryFile.ensureDirectory(parent)
            try files.createDirectory(at: stage, withIntermediateDirectories: false)
        } catch { return false }
        defer { try? files.removeItem(at: stage) }
        do {
            try allTime.write(to: stage.appendingPathComponent(restoreID.uuidString).appendingPathExtension("alltime"))
            for month in months {
                guard Self.validMonth(month.month), Self.valid(month) else { return false }
                let data = try JSONEncoder().encode(month)
                guard data.count <= LibraryFile.maximumArchiveBytes else { return false }
                try data.write(to: stage.appendingPathComponent(month.month + ".json"))
            }
            try persistQueue.sync {
                try LibraryFile.ensureDirectory(live)
                // A previous backup may be the last good copy after an interrupted
                // exchange. Never delete it to make room for another restore.
                guard LibraryFile.kind(at: previous) == .missing else { throw CocoaError(.fileWriteFileExists) }
                for file in try files.contentsOfDirectory(at: live, includingPropertiesForKeys: nil) {
                    guard LibraryFile.kind(at: file) == .regular else { throw CocoaError(.fileReadUnknown) }
                    var name = file.lastPathComponent
                    let key = file.deletingPathExtension().lastPathComponent
                    if file.pathExtension == "json", Self.validMonth(key) {
                        if Self.readMonth(key) != nil { continue }
                        name = "damaged-\(key)-\(UUID()).json"
                    } else if let id = Self.restoreID(for: file) {
                        if Self.readAllTime(file, id: id) != nil { continue }
                        name = "damaged-\(key)-\(UUID()).alltime"
                    }
                    try files.copyItem(at: file, to: stage.appendingPathComponent(name))
                }
                try files.moveItem(at: live, to: previous)
                do { try files.moveItem(at: stage, to: live) }
                catch {
                    try files.moveItem(at: previous, to: live)
                    throw error
                }
                diskGeneration = generation
                checkedMonthOnDisk = nil
            }
        } catch { return false }
        guard applyingPreferences() else {
            persistQueue.sync {
                do {
                    try files.moveItem(at: live, to: stage)
                    try files.moveItem(at: previous, to: live)
                } catch { Self.recoverInterruptedRestore() }
                diskGeneration = persistenceGeneration
            }
            return false
        }
        resetPersistence(to: generation)
        defaults.set(allTime, forKey: v1Key)
        try? files.removeItem(at: previous)
        bucket = rebuilt
        currentId = nil
        lastSampleAt = nil
        playedThisTrack = 0
        playCounted = false
        let nowKey = Self.monthKey()
        open = Self.readMonth(nowKey).map(OpenBucket.from) ?? OpenBucket(key: nowKey)
        NotificationCenter.default.post(name: Self.smartHistoryChanged, object: nil)
        persist()
        return true
    }

    private static func validMonth(_ value: String) -> Bool {
        value.range(of: #"^[0-9]{4}-(0[1-9]|1[0-2])\z"#, options: .regularExpression) != nil
    }

    // Counters are added across songs, days and months, then converted to
    // integer minutes for display. Keep even a decoded finite Double within
    // the four-digit calendar's range, and leave headroom for Int additions.
    private static let maximumMilliseconds = 253_402_300_800_000.0
    private static func validMilliseconds(_ value: Double) -> Bool {
        (0...maximumMilliseconds).contains(value)
    }

    // A valid high counter must remain readable after the next play, including
    // duplicate names merged while loading older month formats.
    private static func increment(_ value: inout Double, by delta: Double) {
        value = min(maximumMilliseconds, value + delta)
    }

    private static func increment(_ value: inout Int, by delta: Int) {
        value += min(Int(Int32.max) - value, delta)
    }

    private static func valid(_ track: Track) -> Bool {
        !track.id.isEmpty && (0...Int(Int32.max)).contains(track.plays) && validMilliseconds(track.ms)
            && (track.last.map(validMilliseconds) ?? true)
    }

    private static func validDay(_ key: String, month: String) -> Bool {
        guard key.hasPrefix(month + "-"), key.utf8.count == 10,
              let day = Int(key.suffix(2)), (1...31).contains(day) else { return false }
        return key.hasSuffix(String(format: "%02d", day))
    }

    private static func valid(_ bucket: Bucket) -> Bool {
        bucket.tracks.allSatisfy { $0.key == $0.value.id && valid($0.value) }
            && bucket.days.allSatisfy { key, ms in
                let month = String(key.prefix(7))
                return validMonth(month) && (key == month || validDay(key, month: month)) && validMilliseconds(ms)
            }
    }

    private static func valid(_ month: StoredBucket) -> Bool {
        func validRows(_ rows: [Track]) -> Bool {
            var ids = Set<String>()
            return rows.allSatisfy { valid($0) && ids.insert($0.id).inserted }
        }
        func validName(_ row: NameEntry) -> Bool {
            (0...Int(Int32.max)).contains(row.plays) && validMilliseconds(row.ms)
        }
        func validHours(_ hours: [Double]) -> Bool {
            hours.count <= 24 && hours.allSatisfy(validMilliseconds)
        }
        return (1...2).contains(month.version) && validRows(month.tracks)
            && month.artists.allSatisfy(validName) && month.albums.allSatisfy(validName)
            && validHours(month.hours)
            && month.days.allSatisfy { (1...31).contains($0.key) && validMilliseconds($0.value) }
            && (month.dayTracks ?? [:]).allSatisfy { validDay($0.key, month: month.month) && validRows($0.value) }
            && (month.dayHours ?? [:]).allSatisfy { validDay($0.key, month: month.month) && validHours($0.value) }
    }

    private static var previousFolder: URL { folder.appendingPathExtension("previous") }

    private static func restoreID(for url: URL) -> UUID? {
        url.pathExtension == "alltime" ? UUID(uuidString: url.deletingPathExtension().lastPathComponent) : nil
    }

    private static var hasDirectory: Bool {
        LibraryFile.kind(at: folder.deletingLastPathComponent()) == .directory
            && LibraryFile.kind(at: folder) == .directory
    }

    private static func readAllTime(_ file: URL, id: UUID) -> Bucket? {
        guard let data = try? LibraryFile.readArchive(file),
              let restored = try? JSONDecoder().decode(Bucket.self, from: data),
              restored.restoreID == id, valid(restored) else { return nil }
        return restored
    }

    /// The preferences mirror can lag a successful directory exchange when the
    /// app is killed. Only load the staged all-time snapshot when its ID differs.
    private static func allTimeAfterRestore(_ cached: Bucket?) -> Bucket {
        let cached = cached.flatMap { valid($0) ? $0 : nil }
        guard hasDirectory,
              let files = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        else { return cached ?? Bucket() }
        let snapshot = files.first { restoreID(for: $0) != nil && LibraryFile.kind(at: $0) == .regular }
        let id = snapshot.flatMap(restoreID)
        if let cached, id == nil || cached.restoreID == id { return cached }
        // A missing or corrupt defaults mirror must not erase playable history.
        // Monthly data can include plays recorded since the staged snapshot.
        let months = monthFiles().compactMap(readMonth)
        if !months.isEmpty { return rebuild(months, restoreID: id) }
        if let snapshot, let id, let restored = readAllTime(snapshot, id: id) { return restored }
        return Bucket()
    }

    private static func recoverInterruptedRestore() {
        let files = FileManager.default
        if LibraryFile.kind(at: folder.deletingLastPathComponent()) == .directory,
           LibraryFile.kind(at: folder) == .missing, LibraryFile.kind(at: previousFolder) == .directory {
            try? files.moveItem(at: previousFolder, to: folder)
        }
    }

    private func migrateV1IfNeeded() {
        guard Self.monthFiles().isEmpty, !bucket.tracks.isEmpty || !bucket.days.isEmpty else { return }
        importMonths(Self.monthsFromV1(bucket))
    }

    private static func monthsFromV1(_ v1: Bucket) -> [StoredBucket] {
        var byMonth: [String: StoredBucket] = [:]
        for (iso, ms) in v1.days {
            let parts = iso.split(separator: "-")
            guard parts.count >= 2 else { continue }
            let key = "\(parts[0])-\(parts[1])"
            let day = Int(parts.count >= 3 ? parts[2] : "1") ?? 1
            var month = byMonth[key] ?? StoredBucket(month: key)
            month.days[day, default: 0] += ms
            byMonth[key] = month
        }
        let latest = byMonth.keys.sorted().last ?? monthKey()
        var host = byMonth[latest] ?? StoredBucket(month: latest)
        host.tracks = Array(v1.tracks.values)
        byMonth[latest] = host
        return Array(byMonth.values)
    }

    private func writeMonth(_ stored: StoredBucket) {
        guard Self.validMonth(stored.month), Self.valid(stored) else { return }
        let dest = Self.folder.appendingPathComponent("\(stored.month).json")
        guard let data = try? JSONEncoder().encode(stored) else { return }
        do { try LibraryFile.ensureDirectory(Self.folder.deletingLastPathComponent()) }
        catch { return }
        var backup: URL?
        // Reads can fall back to an empty bucket on a damaged file. Preserve
        // that file before the first write, including saves triggered by Replay.
        if checkedMonthOnDisk != stored.month, Self.hasDirectory,
           LibraryFile.kind(at: dest) == .regular, Self.readMonth(stored.month) == nil {
            backup = Self.folder.appendingPathComponent("damaged-\(stored.month)-\(UUID()).json")
        }
        do {
            try LibraryFile.writeArchive(data, to: dest, preservingOriginalAs: backup)
            checkedMonthOnDisk = stored.month
        } catch { return }
    }

    private static func readMonth(_ key: String) -> StoredBucket? {
        guard hasDirectory, validMonth(key) else { return nil }
        let url = folder.appendingPathComponent("\(key).json")
        guard let data = try? LibraryFile.readArchive(url),
              let decoded = try? JSONDecoder().decode(StoredBucket.self, from: data),
              decoded.month == key, valid(decoded) else { return nil }
        return decoded
    }

    private static func monthFiles() -> [String] {
        guard hasDirectory,
              let urls = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) else {
            return []
        }
        return urls.compactMap { url -> String? in
            guard url.pathExtension == "json", LibraryFile.kind(at: url) == .regular else { return nil }
            let name = url.deletingPathExtension().lastPathComponent
            return validMonth(name) ? name : nil
        }.sorted()
    }

    private func pruneFolder() {
        let keys = Self.monthFiles()
        guard keys.count > Self.keepMonths else { return }
        let year = Int(Self.monthKey().prefix(4)) ?? 0
        // A recent era-year such as 0008 sorts before every Gregorian file.
        // Keep unidentifiable legacy data rather than deleting it on rollover.
        let dated = keys.compactMap { key -> (String, String)? in
            guard let raw = Self.readMonth(key) else { return nil }
            if let y = Int(key.prefix(4)), abs(y - year) < 100 { return (key, key) }
            guard let last = raw.tracks.compactMap(\.last).filter({ $0.isFinite && $0 > 0 }).max() else { return nil }
            return (key, Self.monthKey(Date(timeIntervalSince1970: last / 1000)))
        }.sorted { $0.1 < $1.1 }
        for (key, _) in dated.prefix(max(0, dated.count - Self.keepMonths)) where key != open.key {
            try? FileManager.default.removeItem(at: Self.folder.appendingPathComponent("\(key).json"))
        }
    }

    #if DEBUG
    /// Where the month files live. The listening check points this at a
    /// temporary folder, so it never reads or writes a real library.
    nonisolated(unsafe) static var folderOverride: URL?
    /// Whether a sample reaches the disk and UserDefaults. The check turns this
    /// off: it is measuring the model, not the writer.
    nonisolated(unsafe) static var persistenceDisabled = false
    #endif

    private static var folder: URL {
        #if DEBUG
        if let folderOverride { return folderOverride }
        #endif
        let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return root.appendingPathComponent("BitChord/listening", isDirectory: true)
    }

    nonisolated static func monthKey(_ date: Date = Date()) -> String {
        let cal = listeningCalendar
        return String(format: "%04d-%02d", cal.component(.year, from: date), cal.component(.month, from: date))
    }

    /// The calendar day a day key names, in this locale.
    nonisolated private static func date(fromDayKey key: String) -> Date? {
        let parts = key.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else { return nil }
        var components = DateComponents()
        components.year = parts[0]
        components.month = parts[1]
        components.day = parts[2]
        return listeningCalendar.date(from: components)
    }

    nonisolated private static func isoDay(_ date: Date) -> String {
        let cal = listeningCalendar
        return String(
            format: "%04d-%02d-%02d",
            cal.component(.year, from: date),
            cal.component(.month, from: date),
            cal.component(.day, from: date)
        )
    }

    nonisolated static func primaryArtist(_ credit: String) -> String? {
        let first: String
        if let range = credit.range(of: listeningCreditPattern, options: [.regularExpression, .caseInsensitive]) {
            first = String(credit[..<range.lowerBound])
        } else {
            first = credit
        }
        let trimmed = first.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    nonisolated private static func albumKey(_ name: String, _ artist: String) -> String {
        listeningRowID(name.lowercased(), artist.lowercased())
    }
}

/// The length keeps separators in names unambiguous. Replay uses this identity
/// to open the tapped album even when different artists share an album title.
private func listeningRowID(_ name: String, _ artist: String) -> String {
    "\(name.count):\(name):\(artist)"
}

private let listeningCreditPattern = #"\s*,\s*|\s+&\s+|\s+x\s+|\s+feat\.?\s+|\s+ft\.?\s+|\s+featuring\s+"#

struct Ranked: Identifiable {
    var name: String
    var ms: Double
    var browseId: String?
    var plays: Int = 0
    /// Secondary line — the album's artist, for an album row; unused for an
    /// artist or genre.
    var sub: String?
    /// Artwork. Collected and persisted all the way from the sample, and
    /// previously dropped when the summary was built, which is why the Replay
    /// artist and album charts rendered as empty circles.
    var art: String?
    var id: String { listeningRowID(name, sub ?? "") }

    static func precedes(_ a: Self, _ b: Self) -> Bool {
        if a.ms != b.ms { return a.ms > b.ms }
        return (a.name, a.sub ?? "", a.browseId ?? "") < (b.name, b.sub ?? "", b.browseId ?? "")
    }
}

extension ListeningStore.Track {
    static func precedes(_ a: Self, _ b: Self) -> Bool {
        a.ms == b.ms ? a.id < b.id : a.ms > b.ms
    }
}

extension ListeningStore.StoredBucket {
    /// v1 used the device calendar. A timestamp in a per-day row identifies
    /// the civil date of day one even if the listener has since changed calendars.
    fileprivate func gregorianMonths(near year: Int) -> [Self] {
        guard version < 2, let recordedYear = Int(month.prefix(4)),
              abs(recordedYear - year) > 2 else { return [self] }
        let cal = listeningCalendar
        var firstDay: Date?
        for (key, rows) in (dayTracks ?? [:]).sorted(by: { $0.key < $1.key }) {
            guard let day = Int(key.suffix(2)), (1...31).contains(day),
                  let stamp = rows.compactMap(\.last).first(where: { $0.isFinite && $0 > 0 }) else { continue }
            let absolute = Date(timeIntervalSince1970: stamp / 1000)
            firstDay = cal.date(byAdding: .day, value: 1 - day, to: cal.startOfDay(for: absolute))
            break
        }
        if firstDay == nil {
            // Older rows without timestamps can still be mapped if the device
            // is using the calendar in which that month was recorded.
            let legacy = Calendar.current
            guard legacy.identifier != .gregorian,
                  let anchor = cal.date(from: DateComponents(year: year, month: 1, day: 1)) else { return [self] }
            for offset in stride(from: -28, through: 392, by: 14) {
                guard let sample = cal.date(byAdding: .day, value: offset, to: anchor) else { continue }
                let parts = legacy.dateComponents([.year, .month], from: sample)
                if String(format: "%04d-%02d", parts.year ?? 0, parts.month ?? 0) == month {
                    firstDay = legacy.dateInterval(of: .month, for: sample)?.start
                    break
                }
            }
        }
        guard let firstDay else { return [self] }
        var groups: [String: Self] = [:]
        for (day, ms) in days where (1...31).contains(day) {
            guard let date = cal.date(byAdding: .day, value: day - 1, to: firstDay) else { continue }
            let target = ListeningStore.monthKey(date)
            var part = groups[target] ?? Self(month: target)
            let newDay = cal.component(.day, from: date)
            part.days[newDay, default: 0] += ms
            let oldKey = String(format: "%@-%02d", month, day)
            let newKey = String(format: "%@-%02d", target, newDay)
            if let rows = dayTracks?[oldKey] {
                if part.dayTracks == nil { part.dayTracks = [:] }
                part.dayTracks?[newKey] = rows
                part.tracks += rows
                for track in rows {
                    part.artists.append(.init(name: track.artist, id: track.artistId, ms: track.ms, plays: track.plays))
                    if let album = track.album {
                        part.albums.append(.init(name: album, sub: track.artist, id: track.albumId, ms: track.ms, plays: track.plays))
                    }
                }
            }
            if let hours = dayHours?[oldKey] {
                if part.dayHours == nil { part.dayHours = [:] }
                part.dayHours?[newKey] = hours
                for (i, v) in hours.prefix(24).enumerated() { part.hours[i] += v }
            }
            groups[target] = part
        }
        if groups.count <= 1 {
            let key = groups.keys.first ?? ListeningStore.monthKey(firstDay)
            var part = self
            part.month = key
            part.days = groups[key]?.days ?? [:]
            part.dayTracks = groups[key]?.dayTracks
            part.dayHours = groups[key]?.dayHours
            return [part]
        }
        return Array(groups.values)
    }
}

/// Read-only projection of a recorded month. No day is inferred for older files.
struct ReplayMonth {
    let key: String
    let number: Int
    let ms: Double
    let first: String
    let last: String
    let cover: ListeningStore.Track?
    let peakDayCover: ListeningStore.Track?

    init?(_ bucket: ListeningStore.StoredBucket) {
        guard let month = Int(bucket.month.suffix(2)), (1...12).contains(month) else { return nil }
        let days = bucket.days.filter { (1...31).contains($0.key) && $0.value > 0 }
        let trackMs = bucket.tracks.reduce(0) { $0 + $1.ms }
        let duration = days.isEmpty ? trackMs : days.values.reduce(0, +)
        guard duration > 0 else { return nil }
        key = bucket.month
        number = month
        ms = duration
        func dateKey(_ day: Int) -> String { String(format: "%@-%02d", bucket.month, day) }
        first = days.keys.min().map(dateKey) ?? bucket.month
        last = days.keys.max().map(dateKey) ?? bucket.month
        // v1 migration parks lifetime tracks in the newest month. Its
        // per-day time is attributable, its album covers are not.
        let hasAttributedTracks = bucket.hours.contains { $0 > 0 } || !(bucket.dayTracks ?? [:]).isEmpty
        cover = hasAttributedTracks ? bucket.tracks.min(by: ListeningStore.Track.precedes) : nil
        let peak = days.min { $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value }
        peakDayCover = peak.flatMap { bucket.dayTracks?[dateKey($0.key)]?.min(by: ListeningStore.Track.precedes) }
    }
}

struct ReplaySummary {
    var months: [ReplayMonth] = []
    var totalMs: Double
    var totalPlays: Int
    var songs: [ListeningStore.Track]
    var artists: [Ranked]
    var albums: [Ranked]
    var genres: [Ranked] = []
    var busiestDay: String?
    var busiestDayMs: Double
    var hourOfDay: [Double] = Array(repeating: 0, count: 24)
    var period: ListeningPeriod = .allTime
    var label: String = "All Time"
    var distinctSongs: Int = 0
    var distinctArtists: Int = 0
    var distinctAlbums: Int = 0
    var since: String?
    var minutes: Int { Int(totalMs / 60_000) }
    var isEmpty: Bool { songs.isEmpty && months.isEmpty }
}
