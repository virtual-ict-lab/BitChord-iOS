import Foundation

/// A composition in the listening history, independent of its catalogue ID or file path.
struct LivePlaylistSong: Identifiable, Hashable, Sendable {
    let title: String
    let artist: String
    let id: String

    init(title: String, artist: String) {
        self.title = title
        self.artist = artist
        id = Self.normalized(artist) + "\u{1f}" + Self.normalized(title)
    }

    private static func normalized(_ value: String) -> String {
        value.folding(options: [.caseInsensitive, .widthInsensitive, .diacriticInsensitive],
                      locale: Locale(identifier: "en_US_POSIX"))
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }.joined(separator: " ")
    }

    // Require performance metadata, so titles such as "Live Forever" stay intact.
    private static let marker = #"(?:\blive\b|\bin concert\b|ライブ|ライヴ|実況録音)"#
    private static let suffix = #"(?i)\s*(?:[\(\[（【]|\s+[-–—|]\s+)(?=[^\)\]）】]*"# + marker + #").*$|\s+live\s+(?:at|from|in|on)\s+.+$"#

    // Album titles need explicit performance context. "Live and Learn" alone
    // describes neither a venue nor a recording.
    private static let concertAlbum = #"(?i)(?:\blive\s+(?:at|from|in)\s+\S|\brecorded\s+live\b|\bin\s+concert\b|\blive\s+(?:album|recording)\b|ライブ(?:盤|音源|録音|アルバム)|ライヴ(?:盤|音源|録音|アルバム)|実況録音)"#

    static func baseTitle(_ title: String, artist: String) -> String {
        var name = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if let separator = name.range(of: #"\s+[-–—|]\s+"#, options: .regularExpression),
           normalized(String(name[..<separator.lowerBound])) == normalized(artist) {
            name = String(name[separator.upperBound...])
        }
        return name.replacingOccurrences(of: suffix, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func accepts(_ entry: QueueEntry) -> Bool {
        guard Self.normalized(entry.artist) == Self.normalized(artist) else { return false }
        let core = Self.baseTitle(entry.title, artist: artist)
        guard Self.normalized(core) == Self.normalized(title) else { return false }
        let liveTitle = entry.title.range(of: Self.suffix, options: .regularExpression) != nil
        let liveAlbum = entry.albumName?.range(of: Self.concertAlbum, options: .regularExpression) != nil
        let description = entry.title.replacingOccurrences(of: title, with: "", options: .caseInsensitive)
        let otherVersion = #"(?i)\b(?:cover|karaoke|medley|tribute)\b|カラオケ|メドレー|カバー"#
        return (liveTitle || liveAlbum) && description.range(of: otherVersion, options: .regularExpression) == nil
    }

    static func qualifying(_ rule: SmartPlaylist, history: [String: ListeningStore.Track], now: Date,
                           imported: [ImportedListeningHistory.Counts] = []) -> [Self] {
        var songs: [String: (song: Self, plays: Int, last: Double?)] = [:]
        func include(title: String, artist: String, plays: Int, last: Double?) {
            let song = Self(title: baseTitle(title, artist: artist), artist: artist)
            guard !normalized(song.title).isEmpty, !normalized(song.artist).isEmpty else { return }
            var item = songs[song.id] ?? (song, 0, nil)
            item.plays += plays
            if let last { item.last = max(item.last ?? last, last) }
            songs[song.id] = item
        }
        for track in history.values.sorted(by: { $0.id < $1.id }) {
            include(title: track.title, artist: track.artist, plays: track.plays, last: track.last)
        }
        for track in imported {
            include(title: track.title, artist: track.artist, plays: track.plays, last: track.last)
        }
        return songs.values.filter { $0.plays > 0 && rule.matches(plays: $0.plays, last: $0.last, now: now) }
            .sorted { $0.plays == $1.plays ? $0.song.id < $1.song.id : $0.plays > $1.plays }
            .map(\.song)
    }
}
