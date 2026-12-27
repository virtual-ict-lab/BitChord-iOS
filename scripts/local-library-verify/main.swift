import Foundation

let tracks: [(number: UInt32, path: String)] = [
    (0, "/music/10-unmatched.m4a"),
    (3, "/music/03-three.m4a"),
    (1, "/music/99-one.m4a"),
    (0, "/music/2-unmatched.m4a"),
    (2, "/music/02-two.m4a")
]
let ordered = tracks.sorted {
    localTrackComesBefore(
        trackNumber: $0.number, path: $0.path,
        trackNumber: $1.number, path: $1.path
    )
}
let expected = ["/music/99-one.m4a", "/music/02-two.m4a", "/music/03-three.m4a",
                "/music/2-unmatched.m4a", "/music/10-unmatched.m4a"]
guard ordered.map(\.path) == expected else {
    fputs("FAIL album ordering: \(ordered.map(\.path))\n", stderr)
    exit(1)
}
print("PASS local album track-number order and stable natural path fallback")

let albums = [
    LocalAlbumID(artist: "A|B", album: "C"), LocalAlbumID(artist: "A", album: "B|C"),
    LocalAlbumID(artist: "A", album: "C"), LocalAlbumID(artist: "A", album: ""),
    LocalAlbumID(artist: "A", album: "—")
]
precondition(Set(albums).count == albums.count)
print("PASS same-name albums, separators and empty tags retain distinct identities")

let files = FileManager.default
let folder = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
try files.createDirectory(at: folder, withIntermediateDirectories: true)
defer { try? files.removeItem(at: folder) }
let track = folder.appendingPathComponent("track.FLAC")
let link = folder.appendingPathComponent("alias.flac")
let directory = folder.appendingPathComponent("folder.mp3")
try Data().write(to: track)
try files.createDirectory(at: directory, withIntermediateDirectories: false)
try files.createSymbolicLink(at: link, withDestinationURL: track)
let directoryLink = folder.appendingPathComponent("alias")
try files.createSymbolicLink(at: directoryLink, withDestinationURL: directory)
precondition(isLocalLibraryFolder(directory) && !isLocalLibraryFolder(directoryLink) && !isLocalLibraryFolder(track))
precondition(isLocalAudioFile(track))
precondition(!isLocalAudioFile(directory) && !isLocalAudioFile(link))
print("PASS local scans retain regular audio files and skip links and directories")
