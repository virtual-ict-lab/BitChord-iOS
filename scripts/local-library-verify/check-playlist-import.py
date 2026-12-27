#!/usr/bin/env python3
"""Exercise local playlist parsing and persistence without a catalog or Apple UI."""
from pathlib import Path
import subprocess
import tempfile

source = Path(__file__).resolve().parents[2] / "AppleApp/Sources/PlaybackSession"
with tempfile.TemporaryDirectory(prefix="bitchord-playlist-") as temp:
    scratch = Path(temp)
    store = (source / "ImportedPlaylistStore.swift").read_text(encoding="utf-8")
    store = store[:store.index("struct ImportedPlaylistDetailView:")]
    store = store.replace("import SwiftUI", "").replace("import BitChordShared", "")
    importer = (source / "PlaylistFileImport.swift").read_text(encoding="utf-8")
    importer = importer[:importer.index("    /// Match a small")] + importer[importer.index("    private static func durationText"):]
    library = (source / "LocalLibrary.swift").read_text(encoding="utf-8")
    track = library[library.index("struct LocalTrack:"):library.index("/// Scans a user-selected")]
    albums = library[library.index("    var albumGroups:"):library.index("    var artistGroups:")]
    grouping = track + "\nstruct AlbumFixture {\n    var tracks: [LocalTrack]\n" + albums + "}\n"
    (scratch / "Store.swift").write_text(store + importer + grouping, encoding="utf-8")
    (scratch / "Checks.swift").write_text(r'''
import Foundation

@main struct Checks {
    @MainActor static func main() throws {
        let tags = [("A|B", "C"), ("A", "B|C"), ("A", "C"), ("A", ""), ("A", "—"), ("A", "C")]
        let local = tags.enumerated().map { index, tag in
            LocalTrack(path: "song-\(index)", title: "Song", artist: tag.0, album: tag.1,
                       durationSeconds: 10, trackNumber: UInt32(10 - index), dateAdded: nil, dateModified: nil)
        }
        let groups = AlbumFixture(tracks: local).albumGroups
        precondition(groups.count == 5 && Set(groups.map(\.id)).count == 5)
        precondition(groups.first { $0.artist == "A" && $0.name == "C" }?.tracks.map(\.path) == ["song-5", "song-2"])
        print("PASS local album grouping keeps ambiguous tags distinct and tracks ordered")

        func parse(_ csv: String) throws -> PlaylistImportDraft {
            try PlaylistFileImport.parse(data: Data(csv.utf8), filename: "test.csv")
        }
        let header = "Name,Artist,Track Name\r\n"
        let draft = try parse(header + "list,Artist,\"Title \"\"A\"\", part 2\"\r\n")
        precondition(draft.rows.first?.title == "Title \"A\", part 2")
        let numbered = try parse("Track,Title,Artist\n1,Song,Artist")
        precondition(numbered.rows.first?.title == "Song")
        let many = try parse(header + String(repeating: "list,Artist,Title\r\n", count: 501))
        precondition(many.rows.count == 500 && Set(many.rows.map(\.id)).count == 500)
        precondition((try? parse(header + "list,Artist,\"unfinished")) == nil)
        print("PASS quoted fields, header preference, row limit and truncated input")

        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? files.removeItem(at: root) }
        let folder = root.appendingPathComponent("library")
        let saved = root.appendingPathComponent("saved")
        let url = folder.appendingPathComponent("playlists.json")
        let store = ImportedPlaylistStore(fileURL: url)
        let tracks = draft.rows.map(\.importedTrack)
        let first = try store.save(title: draft.title, sourceName: draft.sourceName, tracks: tracks)
        let revised = try store.save(title: draft.title.uppercased(), sourceName: draft.sourceName, tracks: tracks)
        precondition(first.id == revised.id && store.playlists == [revised])
        precondition(ImportedPlaylistStore(fileURL: url).playlists == [revised])

        // A non-directory parent fails even when the tests run as root.
        try files.moveItem(at: folder, to: saved)
        try Data().write(to: folder)
        let failed = try? store.save(title: "Other", sourceName: "other.csv", tracks: tracks)
        precondition(failed == nil && store.playlists == [revised])
        store.remove(revised)
        precondition(store.playlists == [revised])
        try files.removeItem(at: folder)
        try files.moveItem(at: saved, to: folder)
        precondition(ImportedPlaylistStore(fileURL: url).playlists == [revised])
        print("PASS reimport and failed writes preserve the on-disk playlist and current view")

        let original = Data("incomplete".utf8)
        try original.write(to: url)
        let recovered = ImportedPlaylistStore(fileURL: url)
        let fresh = try recovered.save(title: "New", sourceName: "new.csv", tracks: tracks)
        let backups = try files.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix("imported-playlists-damaged-") }
        precondition(backups.count == 1 && (try? Data(contentsOf: backups[0])) == original)
        precondition(ImportedPlaylistStore(fileURL: url).playlists == [fresh])
        print("PASS saving after a damaged import preserves the original file")

        let left = try recovered.save(title: "B\u{1f}C", sourceName: "A", tracks: tracks + tracks)
        let right = try recovered.save(title: "C", sourceName: "A\u{1f}B", tracks: tracks)
        precondition(left.id != right.id && Set(left.tracks.map(\.id)).count == 2)
        let replacement = try recovered.save(title: right.title, sourceName: right.sourceName, tracks: tracks + tracks)
        recovered.remove(right)
        do {
            try recovered.update(right, replacing: right)
            fatalError("a stale view overwrote a reimport")
        } catch {}
        precondition(ImportedPlaylistStore(fileURL: url).playlists.first == replacement)
        print("PASS independent reimport keys and stale edits preserve the newest playlist")

        var duplicate = right
        duplicate.id = left.id
        duplicate.tracks += tracks
        try JSONEncoder().encode([left, duplicate]).write(to: url)
        let repaired = ImportedPlaylistStore(fileURL: url)
        precondition(Set(repaired.playlists.map(\.id)).count == 2)
        precondition(Set(repaired.playlists[1].tracks.map(\.id)).count == 2)
        repaired.remove(repaired.playlists[0])
        let kept = ImportedPlaylistStore(fileURL: url).playlists
        precondition(kept.count == 1 && kept.first?.title == right.title && kept.first?.tracks.count == 2)
        print("PASS duplicate playlist and row IDs are repaired without dropping songs")

        let alias = folder.appendingPathComponent("alias.json")
        try files.createSymbolicLink(at: alias, withDestinationURL: url)
        let linked = ImportedPlaylistStore(fileURL: alias)
        precondition(linked.playlists.isEmpty && (try? linked.save(title: "A", sourceName: "file", tracks: tracks)) == nil)
        precondition((try? PlaylistFileReader.read(alias)) == nil && LibraryFile.kind(at: alias) == .other)
        let folderLink = root.appendingPathComponent("library-alias", isDirectory: true)
        try files.createSymbolicLink(at: folderLink, withDestinationURL: folder)
        let linkedFolder = ImportedPlaylistStore(fileURL: folderLink.appendingPathComponent("playlists.json"))
        precondition(linkedFolder.playlists.isEmpty && (try? linkedFolder.save(title: "B", sourceName: "file", tracks: tracks)) == nil)
        precondition(ImportedPlaylistStore(fileURL: url).playlists == kept)
        print("PASS selected files and saved playlists refuse links without modifying their targets")

        let large = try FileHandle(forWritingTo: url)
        try large.truncate(atOffset: UInt64(LibraryFile.maximumArchiveBytes + 1))
        try large.close()
        let oversized = ImportedPlaylistStore(fileURL: url)
        precondition((try? oversized.save(title: "B", sourceName: "file", tracks: tracks)) == nil)
        let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize
        precondition(size == LibraryFile.maximumArchiveBytes + 1)
        print("PASS an oversized library is not mistaken for a corrupt file and replaced")
    }
}
''', encoding="utf-8")
    binary = scratch / "checks"
    subprocess.run(["swiftc", "-swift-version", "5", "-parse-as-library", str(source / "QueueEntry.swift"),
                    str(source.parent / "UI/Library/PlaylistFileReader.swift"),
                    str(source / "LocalTrackOrder.swift"),
                    str(source / "TrackMatch.swift"), str(scratch / "Store.swift"), str(scratch / "Checks.swift"),
                    "-o", str(binary)], check=True)
    subprocess.run([str(binary)], check=True)
