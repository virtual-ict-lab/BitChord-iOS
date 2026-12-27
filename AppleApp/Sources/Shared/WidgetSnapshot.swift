import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// The app and extension exchange one bounded, atomic file in their App Group.
/// Never read a file path supplied by preferences or by track metadata.
struct WidgetSnapshot: Codable, Equatable, Sendable {
    static let group = "group.app.bitchord.BitChord"
    static let kind = "BitChordMediaWidget"
    static let artworkLimit = 2 * 1024 * 1024
    private static let byteLimit = artworkLimit + 32 * 1024

    let title: String
    let artist: String
    let playing: Bool
    let canNext: Bool
    let canPrevious: Bool
    let artwork: Data?

    init(title: String, artist: String, playing: Bool, canNext: Bool, canPrevious: Bool, artwork: Data?) {
        self.title = String(title.unicodeScalars.prefix(1024))
        self.artist = String(artist.unicodeScalars.prefix(1024))
        self.playing = playing
        self.canNext = canNext
        self.canPrevious = canPrevious
        self.artwork = artwork.flatMap { $0.count <= Self.artworkLimit ? $0 : nil }
    }

    private static func file(in container: URL) -> URL {
        container.appendingPathComponent("widget-state.plist", isDirectory: false)
    }

    static func read(in container: URL) -> Self? {
        let url = file(in: container)
        guard let properties = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
              properties.isRegularFile == true, properties.isSymbolicLink != true,
              let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let bytes = try? handle.read(upToCount: byteLimit + 1), bytes.count <= byteLimit,
              let state = try? PropertyListDecoder().decode(Self.self, from: bytes),
              state.title.utf8.count <= 4096, state.artist.utf8.count <= 4096,
              (state.artwork?.count ?? 0) <= artworkLimit else { return nil }
        return state
    }

    /// Called on the app's serial writer. A cleared session keeps the last
    /// title and cover, but cannot advertise playback or queue navigation.
    static func publish(_ current: Self?, in container: URL, legacyDefaults: UserDefaults? = nil) throws -> Bool {
        let last = read(in: container)
        let next = current ?? last.map {
            Self(title: $0.title, artist: $0.artist, playing: false,
                 canNext: false, canPrevious: false, artwork: $0.artwork)
        }
        guard let next else { return false }
        let changed = next != last
        if changed {
            let encoder = PropertyListEncoder()
            encoder.outputFormat = .binary
            let bytes = try encoder.encode(next)
            guard bytes.count <= byteLimit else { throw URLError(.dataLengthExceedsMaximum) }
            try bytes.write(to: file(in: container), options: .atomic)
        }

        // A previous launch might have stopped immediately after the atomic
        // write. Only retire the old state once a valid replacement exists.
        if let legacyDefaults {
            for key in ["widget.title", "widget.artist", "widget.playing", "widget.canNext",
                        "widget.canPrevious", "widget.artworkPath"] where legacyDefaults.object(forKey: key) != nil {
                legacyDefaults.removeObject(forKey: key)
            }
        }
        // Never use the path stored in preferences. unlink cannot recursively
        // remove a directory even if the file is replaced after inspection.
        let cover = container.appendingPathComponent("widget-artwork.jpg", isDirectory: false)
        if let properties = try? cover.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
           properties.isRegularFile == true, properties.isSymbolicLink != true {
            cover.withUnsafeFileSystemRepresentation { if let path = $0 { _ = unlink(path) } }
        }
        return changed
    }
}
