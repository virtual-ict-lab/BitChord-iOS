import Foundation

/// One playable entry in the queue. Wraps either a local file path or a
/// resolved stream URL; metadata mirrors upstream's `Song` row.
struct QueueEntry: Identifiable, Hashable, Sendable, Codable {
    let id: String
    var title: String
    var artist: String
    var source: String
    var thumbnailUrl: String?
    var durationText: String?
    var albumName: String?
    var artworkData: Data?
    /// The audio is already on a disk this device can reach, so it is not something
    /// to download and not a catalogue row to rate.
    ///
    /// True for a file in the device's own library *and* for a file on a remote
    /// library the listener configured — a share on their own server is already saved
    /// as far as they are concerned, and offering to download it would be offering to
    /// copy a file they already have. It is not, and must not be read as, "a path on
    /// this device": a remote row's [source] is an `https` address, so the places that
    /// treat `source` as a filesystem path ask again before they open it.
    var isLocal: Bool
    var fromAutoplay: Bool = false
    var artistId: String? = nil
    var albumId: String? = nil
    var setVideoId: String? = nil
    /// Original position in the list that started this queue. Manual additions have none.
    var contextOrder: Int? = nil

    /// Clean or uncensored edition, or nil when the originating catalogue did not
    /// say.
    ///
    /// Tri-state on purpose, for the same reason it is one in the shared `Song`:
    /// "not stated" and "stated as clean" are different claims, and the cross-source
    /// matcher rejects a candidate whose stated edition contradicts the target's
    /// while refusing to reject one that has simply made no claim.
    var isExplicit: Bool? = nil

    /// Whether this row is a music video rather than catalogue audio.
    ///
    /// Load-bearing beyond the badge: a video's runtime includes a visual intro or
    /// outro, so the matcher must not treat it as evidence about the audio's length,
    /// and a source match is another recording and can be a wrong song altogether.
    var isVideo: Bool = false
    /// Live playlist rows must keep the selected performance throughout playback.
    var requiresOriginalRecording: Bool? = nil

    /// Original catalogue cover, kept separately when the UI uses a local image.
    /// DiscordBridge still validates this URL before sharing it.
    var publicArtworkURL: String? = nil
    var presenceArtworkURL: String? { publicArtworkURL ?? thumbnailUrl }

    /// Catalogue metadata can recover the public URL of a legacy cached row
    /// whose thumbnail was replaced with a local artwork reference.
    func cachedPresenceArtworkURL(catalogueURL: String?) -> String? {
        publicArtworkURL ?? catalogueURL ?? thumbnailUrl
    }

    var videoId: String? {
        if source.hasPrefix("yt:") { return String(source.dropFirst(3)) }
        if isLocal { return nil }
        return id
    }

    /// Only a catalogue selection can carry a YouTube account rating.
    var catalogueRatingID: String? {
        guard !isLocal, source.isEmpty || source == "yt:" + id, id.utf8.count == 11,
              id.utf8.allSatisfy({ (65...90).contains($0) || (97...122).contains($0)
                  || (48...57).contains($0) || $0 == 45 || $0 == 95 }) else { return nil }
        return id
    }

    func ratingVideoID(managedIDForPath: (String) -> String?) -> String? {
        if isLocal { return source.hasPrefix("/") ? managedIDForPath(source) : nil }
        return catalogueRatingID
    }

    /// A shared on-disk rendition can represent several selected catalogue songs.
    func unambiguousRatingID(aliases: Set<String>) -> String? {
        guard let id = catalogueRatingID,
              aliases.allSatisfy({ $0 == "yt:\(id)|\(id)" || $0 == "|\(id)" }) else { return nil }
        return id
    }

    /// "title artist album" for the Automix speech/live guard (upstream
    /// `TransitionPlanner.itemText`).
    var itemText: String {
        [title, artist, albumName ?? ""]
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    /// Upstream `TransitionPlanner.sameAlbum` — the two rows are the same
    /// recording by album id, or by album name + artist.
    func sameAlbum(as other: QueueEntry) -> Bool {
        if let a = albumId, let b = other.albumId, !a.isEmpty, a == b { return true }
        if let a = albumName, let b = other.albumName, !a.isEmpty, a == b, artist == other.artist {
            return true
        }
        return false
    }

    static func youtube(
        videoId: String,
        title: String,
        artist: String,
        thumbnailUrl: String? = nil,
        durationText: String? = nil,
        albumName: String? = nil,
        artistId: String? = nil,
        albumId: String? = nil,
        setVideoId: String? = nil,
        fromAutoplay: Bool = false
    ) -> QueueEntry {
        QueueEntry(
            id: videoId, title: title, artist: artist, source: "yt:\(videoId)",
            thumbnailUrl: thumbnailUrl, durationText: durationText, albumName: albumName,
            artworkData: nil, isLocal: false, fromAutoplay: fromAutoplay,
            artistId: artistId, albumId: albumId, setVideoId: setVideoId
        )
    }

    var durationSeconds: Double { Self.seconds(fromDurationText: durationText) ?? 0 }

    var durationMilliseconds: Int64? {
        let milliseconds = Int64((durationSeconds * 1000).rounded())
        return milliseconds > 0 ? milliseconds : nil
    }

    // The source matcher and playback history both receive signed 32-bit seconds.
    static let supportedDuration = 0.0...Double(Int32.max)

    /// Audio metadata and player clocks reach history/scrobbling bridges as
    /// integer seconds. Zero is the existing unknown-duration value.
    static func playbackSeconds(_ seconds: Double) -> Double {
        supportedDuration.contains(seconds) ? seconds : 0
    }

    /// Minutes and seconds, optionally preceded by hours. Only seconds can be fractional.
    static func seconds(fromDurationText text: String?) -> Double? {
        guard let text else { return nil }
        let parts = text.split(separator: ":", maxSplits: 3, omittingEmptySubsequences: false)
        guard (2...3).contains(parts.count) else { return nil }
        var seconds = 0.0
        for (index, part) in parts.enumerated() {
            let component = part.trimmingCharacters(in: .whitespaces)
            let digits = component.split(separator: ".", omittingEmptySubsequences: false)
            let allowsFraction = index == parts.count - 1
            guard digits.count == 1 || (allowsFraction && digits.count == 2),
                  digits.allSatisfy({ !$0.isEmpty && $0.utf8.allSatisfy { (48...57).contains($0) } }),
                  let value = Double(component), index == 0 || value < 60 else { return nil }
            seconds = seconds * 60 + value
        }
        return supportedDuration.contains(seconds) ? seconds : nil
    }

    static func formatDuration(_ seconds: Double) -> String {
        guard supportedDuration.contains(seconds) else { return "—" }
        let total = Int(seconds.rounded())
        let mins = total / 60
        let secs = total % 60
        let hours = mins / 60
        return hours > 0
            ? String(format: "%d:%02d:%02d", hours, mins % 60, secs)
            : String(format: "%d:%02d", mins, secs)
    }

}
