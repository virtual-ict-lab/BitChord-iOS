import Foundation

struct PlaylistImportRow: Sendable, Identifiable {
    var id: String
    var title: String
    var artist: String
    var album: String?
    var durationText: String?
    var matchedVideoId: String?
    var matchedTitle: String?
    var matchedArtist: String?
    var thumbnailUrl: String?

    var importedTrack: ImportedPlaylistTrack {
        ImportedPlaylistTrack(
            id: id,
            title: matchedTitle ?? title,
            artist: matchedArtist ?? artist,
            sourceTitle: title,
            sourceArtist: artist,
            album: album,
            durationText: durationText,
            videoId: matchedVideoId,
            thumbnailUrl: thumbnailUrl
        )
    }
}

struct PlaylistImportDraft: Identifiable, Sendable {
    var id: String { sourceName + "\u{1f}" + title }
    var title: String
    var sourceName: String
    var rows: [PlaylistImportRow]

    var matchedCount: Int { rows.filter { $0.matchedVideoId != nil }.count }
}

enum PlaylistFileImport {
    enum ImportError: LocalizedError {
        case unsupportedFormat
        case noTrackRows

        var errorDescription: String? {
            switch self {
            case .unsupportedFormat:
                return "Choose a CSV or TSV playlist export with track titles and artists."
            case .noTrackRows:
                return "The file did not contain any recognizable track rows."
            }
        }
    }

    static func parse(data: Data, filename: String) throws -> PlaylistImportDraft {
        let ext = URL(fileURLWithPath: filename).pathExtension.lowercased()
        guard ["csv", "tsv", "txt"].contains(ext),
              var text = String(data: data, encoding: .utf8) else {
            throw ImportError.unsupportedFormat
        }
        if text.hasPrefix("\u{feff}") { text.removeFirst() }
        let delimiter: Character
        if ext == "tsv" || (ext == "txt" && text.split(maxSplits: 1, whereSeparator: isRecordBreak).first?.contains("\t") == true) {
            delimiter = "\t"
        } else {
            delimiter = ","
        }
        var remaining = text[...]
        guard let headers = try nextRecord(&remaining, delimiter: delimiter) else { throw ImportError.noTrackRows }

        let normalized = headers.map(normalizeHeader)
        guard let titleIndex = index(in: normalized, candidates: ["trackname", "songtitle", "title", "track", "song", "name"]),
              let artistIndex = index(in: normalized, candidates: ["artistnames", "artistname", "artists", "artist", "performer"]) else {
            throw ImportError.noTrackRows
        }
        let albumIndex = index(in: normalized, candidates: ["albumname", "album", "release"])
        let durationIndex = index(in: normalized, candidates: ["durationms", "durationmilliseconds", "trackdurationms", "trackduration", "duration", "length", "time"])

        // Stop at the existing import limit without first materialising every
        // character, field and discarded row of a potentially large export.
        var rows: [PlaylistImportRow] = []
        while rows.count < 500, let fields = try nextRecord(&remaining, delimiter: delimiter) {
            func field(_ idx: Int?) -> String? {
                guard let idx, fields.indices.contains(idx) else { return nil }
                let value = fields[idx].trimmingCharacters(in: .whitespacesAndNewlines)
                return value.isEmpty ? nil : value
            }
            guard let title = field(titleIndex), let artist = field(artistIndex) else { continue }
            rows.append(PlaylistImportRow(
                id: UUID().uuidString,
                title: title,
                artist: artist,
                album: field(albumIndex),
                durationText: field(durationIndex).flatMap(durationText)
            ))
        }
        guard !rows.isEmpty else { throw ImportError.noTrackRows }
        return PlaylistImportDraft(
            title: URL(fileURLWithPath: filename).deletingPathExtension().lastPathComponent,
            sourceName: URL(fileURLWithPath: filename).lastPathComponent,
            rows: rows
        )
    }

    /// Match a small fixed number at once to avoid flooding catalog search.
    static func match(_ draft: PlaylistImportDraft) async -> PlaylistImportDraft {
        var result = draft
        let input = draft.rows
        var output = input
        var next = 0
        await withTaskGroup(of: (Int, PlaylistImportRow).self) { group in
            let initial = min(4, input.count)
            for index in 0..<initial {
                group.addTask { (index, await match(input[index])) }
            }
            next = initial
            while let (index, row) = await group.next() {
                guard !Task.isCancelled else { group.cancelAll(); break }
                output[index] = row
                if next < input.count {
                    let scheduled = next
                    group.addTask { (scheduled, await match(input[scheduled])) }
                    next += 1
                }
            }
        }
        result.rows = output
        return result
    }

    private static func match(_ row: PlaylistImportRow) async -> PlaylistImportRow {
        guard !Task.isCancelled else { return row }
        var matched = row
        do {
            let hits = try await InnertubeSearch.shared.search("\(row.title) \(row.artist)", scope: "songs")
            let tracks = hits.filter(\.isTrack)
            let candidates = tracks.map {
                TrackMatch.Candidate(title: $0.title, artist: $0.resolvedArtist, durationText: $0.durationText)
            }
            guard let index = TrackMatch.bestIndex(
                in: candidates,
                target: TrackMatch.Target(
                    title: row.title,
                    artist: row.artist,
                    durationSec: TrackMatch.seconds(of: row.durationText)
                )
            ) else { return matched }
            let hit = tracks[index]
            matched.matchedVideoId = hit.videoId
            matched.matchedTitle = hit.title
            matched.matchedArtist = hit.resolvedArtist
            matched.thumbnailUrl = hit.thumbnailUrl
        } catch {
            // A search miss leaves the source row visible in the review step.
        }
        return matched
    }

    private static func durationText(_ raw: String) -> String? {
        if let milliseconds = Double(raw) {
            let seconds = milliseconds / 1000
            guard seconds > 0, QueueEntry.supportedDuration.contains(seconds) else { return nil }
            return QueueEntry.formatDuration(seconds)
        }
        if TrackMatch.seconds(of: raw) != nil { return raw }
        return nil
    }

    private static func normalizeHeader(_ value: String) -> String {
        value.lowercased().filter(\.isLetter)
    }

    private static func index(in headers: [String], candidates: [String]) -> Int? {
        // A generic "Name" column may precede the actual "Track Name".
        candidates.lazy.compactMap { headers.firstIndex(of: $0) }.first
    }

    private static func isRecordBreak(_ char: Character) -> Bool {
        char == "\r\n" || char == "\r" || char == "\n"
    }

    /// RFC 4180 fields: quoted commas, CRLF records and doubled quotes.
    private static func nextRecord(_ input: inout Substring, delimiter: Character) throws -> [String]? {
        var record: [String] = []
        var field = ""
        var quoted = false
        while let char = input.popFirst() {
            if quoted {
                if char == "\"" {
                    if input.first == "\"" {
                        field.append("\"")
                        input.removeFirst()
                    } else {
                        quoted = false
                    }
                } else {
                    field.append(char)
                }
            } else if char == "\"" && field.isEmpty {
                quoted = true
            } else if char == delimiter {
                record.append(field)
                field = ""
            } else if isRecordBreak(char) {
                record.append(field)
                field = ""
                if record.contains(where: { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) {
                    return record
                }
                record = []
            } else {
                field.append(char)
            }
        }
        guard !quoted else { throw ImportError.unsupportedFormat }
        record.append(field)
        return record.contains { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } ? record : nil
    }
}
