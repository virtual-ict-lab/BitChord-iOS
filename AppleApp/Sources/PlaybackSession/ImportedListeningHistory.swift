import Foundation

/// Stores only deduplication keys and per-song counts. The export itself can
/// contain account, network and device information and is never copied.
actor ImportedListeningHistory {
    static let shared = ImportedListeningHistory(file: FileManager.default.urls(
        for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("BitChord/imported-listening-v1.json"))
    static let changed = Notification.Name("BitChordImportedListeningHistoryChanged")

    struct Counts: Codable {
        let title: String
        let artist: String
        var plays: Int
        var last: Double
    }

    struct Report {
        var added = 0
        var duplicates = 0
        var skipped = 0
        var recoveredArchive = false
    }

    private struct Archive: Codable {
        var keys = Set<String>()
        var songs: [String: Counts] = [:]
    }

    private let file: URL
    private var archive: Archive?
    init(file: URL) { self.file = file }

    private func load() throws -> Archive {
        if let archive { return archive }
        let value: Archive
        do {
            var decoded = try JSONDecoder().decode(Archive.self, from: LibraryFile.readArchive(file))
            // Each unique event increments exactly one song. A valid JSON
            // archive can still contain damaged counters, so verify this
            // invariant before merging or adding counts to live play totals.
            var remaining = decoded.keys.count
            var indexed: [String: Counts] = [:]
            for song in decoded.songs.values {
                guard song.plays > 0, song.plays <= remaining, (0...253_402_300_800_000).contains(song.last) else {
                    throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "Invalid listening counts"))
                }
                remaining -= song.plays
                // Unicode folding can change across system versions. Preserve
                // the counts when two previously distinct song keys converge.
                let key = LivePlaylistSong(title: song.title, artist: song.artist).id
                if let other = indexed[key] {
                    var merged = song.last > other.last ? song : other
                    merged.plays = song.plays + other.plays
                    indexed[key] = merged
                } else {
                    indexed[key] = song
                }
            }
            guard remaining == 0 else {
                throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "Missing listening counts"))
            }
            decoded.songs = indexed
            value = decoded
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            value = Archive()
        }
        archive = value
        return value
    }

    func counts() throws -> [Counts] { Array(try load().songs.values) }

    func importFiles(_ files: [URL]) throws -> Report {
        var report = Report()
        var next: Archive
        do {
            next = try load()
        } catch is DecodingError {
            next = Archive()
            report.recoveredArchive = true
        }
        for url in files {
            #if canImport(Darwin)
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            #endif
            let data = try LibraryFile.read(url, maximumBytes: LibraryFile.maximumArchiveBytes, cancellable: true)
            let rows = try JSONDecoder().decode([Row].self, from: data)
            guard rows.isEmpty || rows.contains(where: { $0.ts != nil || $0.time != nil && $0.titleUrl != nil }) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            for row in rows {
                try Task.checkCancellation()
                guard let event = row.event else { report.skipped += 1; continue }
                guard next.keys.insert(event.key).inserted else { report.duplicates += 1; continue }
                let song = LivePlaylistSong(title: LivePlaylistSong.baseTitle(event.title, artist: event.artist), artist: event.artist)
                var count = next.songs[song.id] ?? Counts(title: song.title, artist: song.artist, plays: 0, last: 0)
                count.plays += 1
                count.last = max(count.last, event.millis)
                next.songs[song.id] = count
                report.added += 1
            }
        }
        if report.added > 0 {
            let data = try JSONEncoder().encode(next)
            try Task.checkCancellation()
            let backup = file.deletingLastPathComponent().appendingPathComponent("imported-listening-damaged-\(UUID()).json")
            try LibraryFile.writeArchive(data, to: file, preservingOriginalAs: report.recoveredArchive ? backup : nil)
            archive = next
        }
        if report.added == 0 { report.recoveredArchive = false }
        return report
    }

    private struct Event {
        let key: String
        let title: String
        let artist: String
        let millis: Double

        init?(service: String, id: String, title: String?, artist: String?, date: String) {
            guard let title = title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty,
                  let artist = artist?.trimmingCharacters(in: .whitespacesAndNewlines), !artist.isEmpty,
                  let instant = (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(date))
                    ?? (try? Date.ISO8601FormatStyle().parse(date)) else { return nil }
            millis = (instant.timeIntervalSince1970 * 1000).rounded()
            guard (0...253_402_300_800_000).contains(millis), let timestamp = Int64(exactly: millis) else { return nil }
            key = "\(service)|\(id)|\(timestamp)"
            self.title = title
            self.artist = artist
        }
    }

    private struct Row: Decodable {
        let ts, spotify_track_uri, master_metadata_track_name, master_metadata_album_artist_name: String?
        let ms_played: Int?
        let header, title, titleUrl, time: String?
        let products: [String]?
        let subtitles: [Subtitle]?
        struct Subtitle: Decodable { let name: String? }

        var event: Event? {
            if let date = ts, let id = spotify_track_uri, id.hasPrefix("spotify:track:"), (ms_played ?? 0) >= 30_000 {
                return Event(service: "spotify", id: id, title: master_metadata_track_name,
                             artist: master_metadata_album_artist_name, date: date)
            }
            guard let time, let title, let address = titleUrl,
                  let url = URLComponents(string: address),
                  let host = url.host?.lowercased(), ["youtube.com", "www.youtube.com", "m.youtube.com", "music.youtube.com"].contains(host),
                  url.path == "/watch", let video = url.queryItems?.first(where: { $0.name == "v" })?.value,
                  !video.isEmpty, let channel = subtitles?.first?.name else { return nil }
            let topicSuffix = [" - Topic", " - トピック"].first(where: channel.hasSuffix)
            let musicProduct = products?.contains { $0.caseInsensitiveCompare("YouTube Music") == .orderedSame } == true
            guard topicSuffix != nil || musicProduct || host == "music.youtube.com" || header?.caseInsensitiveCompare("YouTube Music") == .orderedSame else { return nil }
            var name = title
            if name.hasPrefix("Watched ") { name = String(name.dropFirst(8)) }
            for suffix in ["を視聴しました", "を再生しました"] where name.hasSuffix(suffix) { name.removeLast(suffix.count) }
            name = name.trimmingCharacters(in: .whitespacesAndNewlines)
            if name.hasPrefix("「"), name.hasSuffix("」") { name = String(name.dropFirst().dropLast()) }
            var artist = topicSuffix.map { String(channel.dropLast($0.count)) } ?? channel
            if topicSuffix == nil, artist.count > 4, artist.uppercased().hasSuffix("VEVO") {
                artist = String(artist.dropLast(4)).trimmingCharacters(in: .whitespacesAndNewlines)
                if let separator = name.range(of: #"\s+[-–—]\s+"#, options: .regularExpression) {
                    let prefix = String(name[..<separator.lowerBound])
                    if prefix.filter({ !$0.isWhitespace }).caseInsensitiveCompare(artist.filter { !$0.isWhitespace }) == .orderedSame {
                        artist = prefix
                    }
                }
            }
            name = name.replacingOccurrences(of: #"(?i)\s*[\(\[](?:official (?:music |lyric )?video|official audio)[\)\]]\s*$"#,
                                             with: "", options: .regularExpression)
            return Event(service: "youtube", id: video, title: name, artist: artist, date: time)
        }
    }
}
