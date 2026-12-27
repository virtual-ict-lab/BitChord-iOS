import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// Bound the bytes before parsing a picked export or an automatically discovered
/// M3U. A provider can replace a file or grow it between listing and reading.
enum PlaylistFileReader {
    static let maximumBytes = 16 * 1024 * 1024

    static func read(_ url: URL) throws -> Data {
        try LibraryFile.read(url, maximumBytes: maximumBytes, cancellable: true)
    }
}

/// Shared by the library, history import and backup restore. URL resource
/// values can be cached. Inspect the actual descriptor before allocating.
enum LibraryFile {
    enum Kind { case missing, regular, directory, other }
    static let maximumArchiveBytes = 64 * 1024 * 1024

    static func kind(at url: URL) -> Kind {
        guard url.isFileURL, !url.path.utf8.contains(0) else { return .other }
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return errno == ENOENT ? .missing : .other }
        switch info.st_mode & mode_t(S_IFMT) {
        case mode_t(S_IFREG): return .regular
        case mode_t(S_IFDIR): return .directory
        default: return .other
        }
    }

    static func ensureDirectory(_ directory: URL) throws {
        if kind(at: directory) == .missing {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        guard kind(at: directory) == .directory else { throw CocoaError(.fileWriteUnknown) }
    }

    static func readArchive(_ file: URL) throws -> Data {
        switch kind(at: file.deletingLastPathComponent()) {
        case .missing: throw CocoaError(.fileReadNoSuchFile)
        case .directory: return try read(file, maximumBytes: maximumArchiveBytes)
        default: throw CocoaError(.fileReadUnknown)
        }
    }

    static func writeArchive(_ data: Data, to file: URL, preservingOriginalAs backup: URL? = nil) throws {
        guard data.count <= maximumArchiveBytes else { throw CocoaError(.fileWriteOutOfSpace) }
        try ensureDirectory(file.deletingLastPathComponent())
        switch kind(at: file) {
        case .regular:
            if let backup { try FileManager.default.copyItem(at: file, to: backup) }
        case .missing: break
        default: throw CocoaError(.fileWriteUnknown)
        }
        try data.write(to: file, options: .atomic)
    }

    static func read(_ url: URL, maximumBytes: Int, cancellable: Bool = false) throws -> Data {
        guard url.isFileURL, !url.path.utf8.contains(0) else { throw CocoaError(.fileReadUnsupportedScheme) }
        if cancellable { try Task.checkCancellation() }
        let fd = open(url.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            throw CocoaError(errno == ENOENT ? .fileReadNoSuchFile : .fileReadUnknown)
        }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
              let size = Int(exactly: info.st_size), size >= 0 else { throw CocoaError(.fileReadUnknown) }
        guard size <= maximumBytes else { throw CocoaError(.fileReadTooLarge) }
        var data = Data()
        data.reserveCapacity(size)
        while let part = try file.read(upToCount: min(1_048_575, size - data.count) + 1), !part.isEmpty {
            if cancellable { try Task.checkCancellation() }
            guard part.count <= size - data.count else { throw CocoaError(.fileReadCorruptFile) }
            data.append(part)
        }
        guard data.count == size else { throw CocoaError(.fileReadCorruptFile) }
        return data
    }
}
