import Foundation

struct LocalAlbumID: Hashable {
    let artist: String
    let album: String
}

func isLocalLibraryFolder(_ url: URL) -> Bool {
    guard url.isFileURL,
          let flags = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]) else { return false }
    return flags.isDirectory == true && flags.isSymbolicLink != true
}

/// Do not hand directories, symbolic links or special files to the metadata
/// reader merely because their names end in an audio extension.
func isLocalAudioFile(_ url: URL) -> Bool {
    guard url.isFileURL,
          ["mp3", "flac", "m4a", "mp4", "aac", "ogg", "opus", "wav", "aiff", "aif", "webm"]
            .contains(url.pathExtension.lowercased()),
          let flags = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
    else { return false }
    return flags.isRegularFile == true && flags.isSymbolicLink != true
}

/// Tagged album tracks lead in release order; unnumbered files use a stable
/// filename order so rescans do not shuffle them.
func localTrackComesBefore(
    trackNumber lhsNumber: UInt32,
    path lhsPath: String,
    trackNumber rhsNumber: UInt32,
    path rhsPath: String
) -> Bool {
    if lhsNumber > 0, rhsNumber > 0, lhsNumber != rhsNumber {
        return lhsNumber < rhsNumber
    }
    if (lhsNumber > 0) != (rhsNumber > 0) { return lhsNumber > 0 }
    return lhsPath.localizedStandardCompare(rhsPath) == .orderedAscending
}
