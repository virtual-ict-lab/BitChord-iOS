import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Bounded, sanitized events. Persistence has its own serial queue; callers
/// never write files on an audio callback or wait for disk while recording.
final class PlaybackDebugLog: @unchecked Sendable {
    static let shared = PlaybackDebugLog()
    private let lock = NSLock()
    // Track lookup stays in memory. The message is also used for copy and export.
    private struct Event {
        let message: String
        let mediaID: String?
    }
    private var lines: [Event] = []
    private let capacity: Int
    private let writer = DispatchQueue(label: "app.bitchord.BitChord.diagnostics", qos: .utility)
    private let directory: URL
    private let runFile: URL
    private let limit = 2 * 1024 * 1024
    private var observers: [NSObjectProtocol] = []

    init(capacity: Int = 80, directory: URL? = nil) {
        self.capacity = max(0, capacity)
        self.directory = directory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("BitChord/Diagnostics", isDirectory: true)
        self.runFile = self.directory.appendingPathComponent(String(format: "%.6f", Date().timeIntervalSince1970) + "-" + UUID().uuidString + ".log")
        writer.async { [self] in
            try? FileManager.default.createDirectory(at: self.directory, withIntermediateDirectories: true)
            let old = self.runFiles()
            for file in old.dropLast(4) { _ = unlink(file.path) }
            self.append("RUN START version=\(Bundle.main.infoDictionary?["CFBundleShortVersionString"] ?? "development") build=\(Bundle.main.infoDictionary?["CFBundleVersion"] ?? "unknown") os=\(ProcessInfo.processInfo.operatingSystemVersionString)\n")
        }
        for name in ["NSApplicationWillTerminateNotification", "UIApplicationWillTerminateNotification"] {
            observers.append(NotificationCenter.default.addObserver(forName: .init(name), object: nil, queue: nil) { [weak self] _ in self?.markCleanExit() })
        }
    }
    deinit { for observer in observers { NotificationCenter.default.removeObserver(observer) } }
    static func sanitize(_ text: String, limit: Int? = 32768) -> String {
        var value = limit.map { String(decoding: text.utf8.prefix(max(0, $0)), as: UTF8.self) } ?? text
        let patterns: [(String, String)] = [
            // In older runs the identifier could include a path with spaces.
            (#"(?im)(?:^|[ \t])media[ \t]*=[^\r\n]*"#, " <legacy track event>"),
            (#"(?im)^.*(?:x-[\w-]+-(?:token|key)|x-api-key|x-auth-token)[\x22']?\s*[:=].*$"#, "<credential redacted>"),
            (#"(?im)^.*(?:authorization\s*[:=]|cookie\s*[:=]|set-cookie\s*[:=]).*$"#, "<credential redacted>"),
            (#"(?i)bearer\s+[A-Za-z0-9._~+/=-]+"#, "Bearer <redacted>"),
            (#"(?i)([\"']?(?:access_token|refresh_token|id_token|token|sapisid|sid|sp_dc|password|api[_-]?key|authUser|accountId|pageId|dataSyncId|client_secret|code)[\"']?\s*[:=]\s*)(?:\"(?:\\.|[^\"\\\r\n])*\"?|'(?:\\.|[^'\\\r\n])*'?|[^\s,;\"'}]+)"#, "$1<redacted>"),
            (#"(?:https?|wss?)://[^\s\"'<>]+"#, "<url redacted>"),
            (#"(?<![A-Z0-9._%+-])[A-Z0-9._%+-]{1,256}@[A-Z0-9.-]{1,253}\.[A-Z]{2,63}"#, "<email redacted>"),
            (#"/(?:Users|private|var|home|Volumes)/[^\n\"']+"#, "<path redacted>")
        ]
        for (pattern, replacement) in patterns {
            if replacement.contains("legacy"), !value.localizedCaseInsensitiveContains("media") { continue }
            if pattern.contains("x-api-key"), !value.localizedCaseInsensitiveContains("x-") { continue }
            if pattern.contains("@["), !value.contains("@") { continue }
            if pattern.contains("authorization"), !value.localizedCaseInsensitiveContains("authorization"), !value.localizedCaseInsensitiveContains("cookie") { continue }
            if pattern.contains("bearer"), !value.localizedCaseInsensitiveContains("bearer") { continue }
            if pattern.contains("https?"), !value.contains("://") { continue }
            if pattern.contains("access_token"), !value.contains("="), !value.contains(":") { continue }
            if pattern.contains("Users|private"), !value.contains("/") { continue }
            if let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) {
                value = regex.stringByReplacingMatches(in: value, range: NSRange(value.startIndex..., in: value), withTemplate: replacement)
            }
        }
        return value
    }
    func record(_ message: String, about mediaId: String? = nil) {
        let event = Self.sanitize("\(Date().ISO8601Format()) \(message)")
        var value = event.components(separatedBy: .newlines).joined(separator: " ")
        if let mediaId, mediaId.utf8.count >= 6 {
            value = value.replacingOccurrences(of: mediaId, with: "<track>")
        }
        let line = value
        lock.withLock {
            lines.append(Event(message: line, mediaID: mediaId))
            if lines.count > capacity { lines.removeFirst(lines.count - capacity) }
            writer.async { [self] in append(line + "\n") }
        }
    }
    func dump() -> String { lock.withLock { lines.map(\.message).joined(separator: "\n") } }
    func messages(about ids: [String]) -> [String] {
        let identifiers = Set(ids.filter { !$0.isEmpty })
        return lock.withLock {
            lines.compactMap { event in
                guard let id = event.mediaID, identifiers.contains(id) else { return nil }
                return event.message
            }
        }
    }
    private var hasLogDirectory: Bool {
        var info = stat()
        return lstat(directory.path, &info) == 0 && info.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR)
    }
    private func runFiles() -> [URL] {
        guard hasLogDirectory else { return [] }
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return files.filter { url in
            guard url.pathExtension == "log" else { return false }
            let parts = url.deletingPathExtension().lastPathComponent.split(separator: "-", maxSplits: 1)
            guard parts.count == 2, UUID(uuidString: String(parts[1])) != nil,
                  parts[0].range(of: #"^[0-9]{1,12}\.[0-9]{6}$"#, options: .regularExpression) != nil else { return false }
            var info = stat()
            return lstat(url.path, &info) == 0 && info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) && info.st_nlink == 1
        }.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }
    private func handle(_ file: URL, flags: Int32) -> FileHandle? {
        guard hasLogDirectory else { return nil }
        let fd = open(file.path, flags | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK, mode_t(0o600))
        guard fd >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
              info.st_nlink == 1 else { return nil }
        return handle
    }
    private func readRun(_ file: URL) -> Data? {
        guard let handle = handle(file, flags: O_RDONLY) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: limit + 1), data.count <= limit else { return nil }
        return data
    }
    private func append(_ line: String) {
        guard let data = line.data(using: .utf8), data.count <= limit / 4,
              let output = handle(runFile, flags: O_WRONLY | O_CREAT | O_APPEND) else { return }
        defer { try? output.close() }
        do {
            if try output.seekToEnd() > UInt64(limit - data.count) {
                // Cut at complete events so multibyte text still decodes on export.
                let old = readRun(runFile) ?? Data()
                var compact = Data(old.prefix(512).prefix { $0 != 10 })
                compact += Data("\nEVENT HISTORY COMPACTED\n".utf8)
                compact += old.suffix(limit / 2).drop { $0 != 10 }.dropFirst()
                compact += data
                try compact.write(to: runFile, options: .atomic)
            } else {
                try output.write(contentsOf: data)
            }
        } catch { /* Disk failure never interrupts transport. */ }
    }
    func markCleanExit() { writer.sync { append("RUN CLEAN EXIT\n") } }
    func clearHistory() {
        lock.withLock {
            lines.removeAll()
            writer.async { [self] in
                for file in runFiles() { _ = unlink(file.path) }
                append("RUN START history cleared\n")
            }
        }
        writer.sync {}
    }
    func saveReport(snapshot: String) throws -> URL {
        try writer.sync {
            var report = "BitChord diagnostic report\n\(Date().ISO8601Format())\n\nENGINE SNAPSHOT\n\(Self.sanitize(snapshot))\n"
            for file in runFiles().suffix(5) {
                guard let data = readRun(file), let text = String(data: data, encoding: .utf8) else { continue }
                let state = file == runFile ? "current" : (text.contains("RUN CLEAN EXIT") ? "clean exit" : "interrupted; no clean-exit marker")
                report += "\nRUN \(file.lastPathComponent) (\(state))\n" + Self.sanitize(text, limit: nil)
            }
            let target = FileManager.default.temporaryDirectory.appendingPathComponent("BitChord-Diagnostics-\(UUID().uuidString).txt")
            let fd = open(target.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
            guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
            let output = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            do {
                try output.write(contentsOf: Data(report.utf8))
                try output.close()
            } catch {
                _ = unlink(target.path)
                throw error
            }
            return target
        }
    }
}
