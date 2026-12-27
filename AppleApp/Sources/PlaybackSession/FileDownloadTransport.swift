import Foundation
import CryptoKit
import BitChordShared

/// Ordinary files use the OS transfer service, not YouTube's ranged transport.
/// Task identity and completed results survive process termination. No credentials
/// are saved in the result journal; URLSession owns the request and resume data.
final class FileDownloadTransport: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    static let shared = FileDownloadTransport()
    // Background URLSession follows redirects without consulting the delegate.
    // Credential-bearing requests need a normal session to enforce our policy.
    static let credentialed = FileDownloadTransport(directory: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("BitChord/Downloads/AuthenticatedTransfers", isDirectory: true), configuration: .ephemeral,
        persistResumeData: false, legacyTransfers: .shared)
    static let sessionIdentifier = "app.bitchord.offline-files.v1"
    private static let maximumBytes: Int64 = 1024 * 1024 * 1024
    static func requiresRedirectControl(url: URL? = nil, headers: [String: String]) -> Bool {
        let publicHeaders: Set<String> = ["user-agent", "accept", "accept-language", "accept-encoding", "content-type"]
        return url?.user != nil || url?.password != nil || url.map(GuardedHTTP.hasCredentialQuery) == true
            || headers.keys.contains { !publicHeaders.contains($0.lowercased()) }
    }
    static func permitsRequest(url: URL, headers: [String: String]) -> Bool {
        guard ["https", "http"].contains(url.scheme?.lowercased() ?? ""), url.host?.isEmpty == false,
              url.user == nil, url.password == nil, (1...65535).contains(url.port ?? 443) else { return false }
        return !requiresRedirectControl(url: url, headers: headers) || GuardedHTTP.canSendCredentials(to: url)
    }
    private let root: URL
    private let persistResumeData: Bool
    private let legacyTransfers: FileDownloadTransport?
    private let lock = NSLock()
    private var waiters: [String: CheckedContinuation<String, Error>] = [:]
    private var progressHandlers: [String: DownloadProgressHandler] = [:]
    private var waiterTasks: [String: Int] = [:]
    private var progressTimes: [String: TimeInterval] = [:]
    private var discarded: Set<String> = []
    private var stopping: Set<String> = []
    private var backgroundCompletion: (() -> Void)?
    private let configuration: URLSessionConfiguration
    private var session: URLSession!
    private struct Record: Codable { var filename: String?; var failure: String?; var bytes: Int64? }

    init(directory: URL? = nil, configuration: URLSessionConfiguration? = nil, persistResumeData: Bool = true,
         legacyTransfers: FileDownloadTransport? = nil) {
        root = directory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("BitChord/Downloads/Transfers", isDirectory: true)
        self.persistResumeData = persistResumeData
        self.legacyTransfers = legacyTransfers
        self.configuration = configuration ?? URLSessionConfiguration.background(withIdentifier: Self.sessionIdentifier)
        self.configuration.isDiscretionary = false
        self.configuration.sessionSendsLaunchEvents = true
        self.configuration.httpMaximumConnectionsPerHost = 2
        self.configuration.timeoutIntervalForRequest = 60
        self.configuration.timeoutIntervalForResource = 24 * 60 * 60
        self.configuration.waitsForConnectivity = true
        self.configuration.httpShouldSetCookies = false
        self.configuration.httpCookieStorage = nil
        self.configuration.urlCredentialStorage = nil
        super.init()
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        if DiskCache.isDirectory(root) {
            DiskCache.allowLockedPlayback(root)
            // Prior builds also wrote resume data for authenticated requests.
            if !persistResumeData, let files = try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) {
                for file in files where file.pathExtension == "resume" {
                    let key = file.deletingPathExtension().lastPathComponent
                    if key.utf8.count == 64 && key.allSatisfy(\.isHexDigit) { DiskCache.removeFile(file) }
                }
            }
        }
        let queue = OperationQueue(); queue.maxConcurrentOperationCount = 1
        session = URLSession(configuration: self.configuration, delegate: self, delegateQueue: queue)
    }
    private func file(_ id: String, _ ext: String) -> URL {
        // runID is a UUID in production; tests may use readable IDs.
        let key = SHA256.hash(data: Data(id.utf8)).map { String(format: "%02x", $0) }.joined()
        return root.appendingPathComponent(key).appendingPathExtension(ext)
    }
    private func readRecord(_ id: String) -> Record? {
        let journal = file(id, "json")
        guard DiskCache.isDirectory(root), DiskCache.isRegularFile(journal),
              let size = (try? FileManager.default.attributesOfItem(atPath: journal.path)[.size]) as? NSNumber,
              size.int64Value <= 8192, let data = try? Data(contentsOf: journal) else { return nil }
        return try? JSONDecoder().decode(Record.self, from: data)
    }
    // A journal confirms a transfer. It cannot choose which file is moved or removed.
    private func completedFile(_ id: String, record: Record?) -> URL? {
        let expected = file(id, "audio")
        guard let record, record.filename == expected.lastPathComponent, record.failure == nil,
              DiskCache.isRegularFile(expected),
              let size = (try? FileManager.default.attributesOfItem(atPath: expected.path)[.size]) as? NSNumber,
              (1...Self.maximumBytes).contains(size.int64Value),
              record.bytes == nil || record.bytes == size.int64Value,
              AudioDownloadContainer.fileExtension(at: expected.path) != nil else { return nil }
        return expected
    }
    func hasCompleted(id: String) -> Bool {
        completedFile(id, record: readRecord(id)) != nil
    }
    func restore(id: String, progress: @escaping DownloadProgressHandler) async throws -> String? {
        try await attach(id: id, request: nil, progress: progress)
    }
    func download(id: String, url: URL, headers: [String: String], allowsCellular: Bool, progress: @escaping DownloadProgressHandler) async throws -> String {
        guard Self.permitsRequest(url: url, headers: headers),
              configuration.identifier == nil || !Self.requiresRedirectControl(url: url, headers: headers)
        else { throw URLError(.secureConnectionFailed) }
        if Self.requiresRedirectControl(url: url, headers: headers) {
            // Older versions routed query-only credentials to the public journal.
            // Do not inspect opaque resume data or touch unrelated transfers.
            await legacyTransfers?.removeIdleResume(id: id)
            try Task.checkCancellation()
        }
        var request = URLRequest(url: url)
        request.allHTTPHeaderFields = headers
        request.allowsCellularAccess = allowsCellular
        request.cachePolicy = .reloadIgnoringLocalCacheData
        guard let result = try await attach(id: id, request: request, progress: progress) else { throw URLError(.unknown) }
        return result
    }
    private func removeIdleResume(id: String) async {
        let resume = file(id, "resume")
        guard DiskCache.isDirectory(root), DiskCache.isRegularFile(resume) else { return }
        let active = await session.allTasks
        guard !active.contains(where: { $0.taskDescription == id && $0.state != .completed }) else { return }
        lock.withLock {
            guard waiters[id] == nil, !stopping.contains(id), DiskCache.isDirectory(root) else { return }
            DiskCache.removeFile(resume)
        }
    }
    // Called under lock for both URLSession cancellation callbacks. A late
    // callback must not pair an older request's bytes with a newer digest.
    private func saveResume(_ data: Data, for task: URLSessionTask, id: String) {
        guard persistResumeData, !discarded.contains(id),
              waiterTasks[id] == nil || waiterTasks[id] == task.taskIdentifier,
              let original = task.originalRequest,
              !Self.requiresRedirectControl(url: original.url, headers: original.allHTTPHeaderFields ?? [:]),
              !Self.requiresRedirectControl(url: task.currentRequest?.url, headers: [:]),
              matchesRequest(original, id: id) else { return }
        try? data.write(to: file(id, "resume"), options: .atomic)
    }
    private func matchesRequest(_ request: URLRequest, id: String) -> Bool {
        let marker = file(id, "request")
        guard DiskCache.isDirectory(root), DiskCache.isRegularFile(marker),
              let bytes = (try? FileManager.default.attributesOfItem(atPath: marker.path)[.size]) as? NSNumber, bytes.intValue == 44,
              let saved = try? String(contentsOf: marker, encoding: .utf8) else { return false }
        if saved == Self.requestDigest(request) { return true }
        // Legacy markers omitted cellular policy. They can only be reused
        // when the retry allows cellular and no header could hide a delimiter.
        let fields = (request.allHTTPHeaderFields ?? [:]).sorted { $0.key < $1.key }
        guard request.allowsCellularAccess, let url = request.url?.absoluteString, !url.contains("|"),
              fields.allSatisfy({ !$0.value.contains("|") }) else { return false }
        let legacy = url + "|" + fields.map { $0.key + ":" + $0.value }.joined(separator: "|")
        return saved == Data(SHA256.hash(data: Data(legacy.utf8))).base64EncodedString()
    }
    static func requestDigest(_ request: URLRequest) -> String {
        let headers = (request.allHTTPHeaderFields ?? [:]).sorted { $0.key < $1.key }.flatMap { [$0.key, $0.value] }
        let fields = [request.url?.absoluteString ?? "", request.allowsCellularAccess ? "cellular" : "wifi"] + headers
        let signature = fields.map { "\($0.utf8.count):\($0)" }.joined()
        return Data(SHA256.hash(data: Data(signature.utf8))).base64EncodedString()
    }
    private func attach(id: String, request: URLRequest?, progress: @escaping DownloadProgressHandler) async throws -> String? {
        guard DiskCache.isDirectory(root) else { throw CocoaError(.fileWriteUnknown) }
        while lock.withLock({ stopping.contains(id) }) { try await Task.sleep(for: .milliseconds(50)) }
        let active = await session.allTasks
        try Task.checkCancellation()
        let existing = active.first { $0.taskDescription == id && $0.state != .completed && $0.state != .canceling } as? URLSessionDownloadTask
        if request == nil, existing == nil, !hasCompleted(id: id) { return nil }
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<String, Error>) in
                lock.lock()
                if let completed = completedFile(id, record: readRecord(id)) {
                    lock.unlock(); continuation.resume(returning: completed.path); return
                }
                guard waiters[id] == nil else {
                    lock.unlock(); continuation.resume(throwing: URLError(.requestBodyStreamExhausted)); return
                }
                guard !Task.isCancelled, !stopping.contains(id) else { lock.unlock(); continuation.resume(throwing: CancellationError()); return }
                discarded.remove(id)
                waiters[id] = continuation; progressHandlers[id] = progress
                var task = existing
                if task == nil, let request {
                    let digest = Self.requestDigest(request)
                    let requestFile = file(id, "request")
                    let resumable = persistResumeData && !Self.requiresRedirectControl(url: request.url, headers: request.allHTTPHeaderFields ?? [:])
                    let sameRequest = resumable && matchesRequest(request, id: id)
                    let resumeFile = file(id, "resume")
                    // URLSession resume blobs can contain original request headers.
                    let resume = sameRequest && DiskCache.isRegularFile(resumeFile) ? (try? Data(contentsOf: resumeFile)) : nil
                    var invalidatedResume = false
                    do {
                        if DiskCache.isRegularFile(resumeFile) {
                            try FileManager.default.removeItem(at: resumeFile)
                        }
                        invalidatedResume = true
                    } catch {
                        // Do not replay a blob we cannot invalidate, or relabel
                        // it with a different request's digest.
                    }
                    if invalidatedResume, let resume {
                        // Resume data is single-use. If URLSession rejects it
                        // without replacement data, the next retry (including
                        // after relaunch) must start a fresh request.
                        task = session.downloadTask(withResumeData: resume)
                    } else {
                        task = session.downloadTask(with: request)
                    }
                    if resumable && invalidatedResume {
                        try? digest.write(to: requestFile, atomically: true, encoding: .utf8)
                    }
                }
                task?.taskDescription = id
                waiterTasks[id] = task?.taskIdentifier
                lock.unlock()
                if let task, task.state == .completed {
                    // A restoring task can finish between allTasks and waiter registration.
                    settle(id: id, error: task.error, taskID: task.taskIdentifier)
                }
                else if let task { task.resume() }
                else { settle(id: id, error: URLError(.unknown)) }
                if Task.isCancelled { pause(id: id) }
            }
        } onCancel: { self.pause(id: id) }
    }
    func pause(id: String) { stop(id: id, discard: false) }
    func cancel(id: String) { stop(id: id, discard: true) }
    private func stop(id: String, discard: Bool) {
        let shouldStop = lock.withLock { () -> Bool in
            if discard { discarded.insert(id) }
            return stopping.insert(id).inserted
        }
        if discard { finish(id: id) }
        guard shouldStop else { return }
        let waiter = lock.withLock { () -> CheckedContinuation<String, Error>? in
            progressHandlers[id] = nil; waiterTasks[id] = nil; progressTimes[id] = nil
            return waiters.removeValue(forKey: id)
        }
        waiter?.resume(throwing: CancellationError())
        Task {
            let tasks = await session.allTasks
            let matching = tasks.compactMap { $0 as? URLSessionDownloadTask }.filter { $0.taskDescription == id }
            if matching.isEmpty { lock.withLock { _ = stopping.remove(id) } }
            for task in matching {
                task.cancel { data in
                    self.lock.withLock {
                        if let data { self.saveResume(data, for: task, id: id) }
                        self.stopping.remove(id)
                    }
                }
            }
        }
    }
    func finish(id: String) {
        guard DiskCache.isDirectory(root) else { return }
        for ext in ["audio", "json", "resume", "request"] { DiskCache.removeFile(file(id, ext)) }
    }
    private func settle(id: String, error: Error?, taskID: Int? = nil) {
        let (continuation, record) = lock.withLock { () -> (CheckedContinuation<String, Error>?, Record?) in
            if let taskID, waiterTasks[id] != taskID { return (nil, nil) }
            let waiter = waiters.removeValue(forKey: id)
            progressHandlers[id] = nil; waiterTasks[id] = nil; progressTimes[id] = nil
            return (waiter, readRecord(id))
        }
        guard let continuation else { return }
        if let error { continuation.resume(throwing: error) }
        else if let completed = completedFile(id, record: record) { continuation.resume(returning: completed.path) }
        else { continuation.resume(throwing: NSError(domain: "Download", code: 4, userInfo: [NSLocalizedDescriptionKey: record?.failure ?? "Download produced no audio file."])) }
    }
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        guard let id = downloadTask.taskDescription else { return }
        lock.lock(); defer { lock.unlock() }
        guard !discarded.contains(id), waiterTasks[id] == nil || waiterTasks[id] == downloadTask.taskIdentifier else { return }
        do {
            guard let response = downloadTask.response as? HTTPURLResponse,
                  [200, 206].contains(response.statusCode) else { throw URLError(.badServerResponse) }
            let bytes = ((try FileManager.default.attributesOfItem(atPath: location.path)[.size]) as? NSNumber)?.int64Value ?? 0
            let expected: Int64
            if response.statusCode == 206 {
                // URLSession reassembles a resumed file; the response's own
                // Content-Length describes only its remaining suffix.
                guard let range = VideoRangeDelivery.contentRange(response.value(forHTTPHeaderField: "Content-Range")),
                      let total = range.total, range.end == total - 1 else { throw URLError(.badServerResponse) }
                expected = total
            } else { expected = downloadTask.countOfBytesExpectedToReceive }
            let encoding = response.value(forHTTPHeaderField: "Content-Encoding")?.lowercased() ?? "identity"
            guard bytes > 0, bytes <= Self.maximumBytes,
                  expected <= 0 || (response.statusCode == 200 && encoding != "identity") || bytes == expected
            else { throw URLError(.networkConnectionLost) }
            try AudioDownloadContainer.validate(location.path)
            let destination = file(id, "audio")
            guard DiskCache.isDirectory(root) else { throw CocoaError(.fileWriteUnknown) }
            DiskCache.removeFile(destination)
            try FileManager.default.moveItem(at: location, to: destination)
            DiskCache.allowLockedPlayback(destination)
            try JSONEncoder().encode(Record(filename: destination.lastPathComponent, bytes: bytes)).write(to: file(id, "json"), options: .atomic)
        } catch {
            guard DiskCache.isDirectory(root) else { return }
            DiskCache.removeFile(file(id, "resume"))
            try? JSONEncoder().encode(Record(failure: PlaybackDebugLog.sanitize(error.localizedDescription))).write(to: file(id, "json"), options: .atomic)
        }
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let id = task.taskDescription else { return }
        if let error, let data = (error as NSError).userInfo["NSURLSessionDownloadTaskResumeData"] as? Data {
            lock.withLock { saveResume(data, for: task, id: id) }
        }
        settle(id: id, error: error, taskID: task.taskIdentifier)
    }
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        guard let id = downloadTask.taskDescription else { return }
        if totalBytesWritten > Self.maximumBytes || totalBytesExpectedToWrite > Self.maximumBytes { cancel(id: id); return }
        let handler = lock.withLock { () -> DownloadProgressHandler? in
            guard waiterTasks[id] == downloadTask.taskIdentifier else { return nil }
            let now = ProcessInfo.processInfo.systemUptime
            guard now - (progressTimes[id] ?? 0) >= 0.15 || totalBytesWritten == totalBytesExpectedToWrite else { return nil }
            progressTimes[id] = now
            return progressHandlers[id]
        }
        handler?(totalBytesWritten, totalBytesExpectedToWrite > 0 ? totalBytesExpectedToWrite : nil)
    }
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didResumeAtOffset fileOffset: Int64, expectedTotalBytes: Int64) {
        guard let id = downloadTask.taskDescription else { return }
        if fileOffset > Self.maximumBytes || expectedTotalBytes > Self.maximumBytes { cancel(id: id); return }
        let handler = lock.withLock { waiterTasks[id] == downloadTask.taskIdentifier ? progressHandlers[id] : nil }
        handler?(fileOffset, expectedTotalBytes > 0 ? expectedTotalBytes : nil)
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        let headers = task.originalRequest?.allHTTPHeaderFields ?? [:]
        let carriesCredentials = Self.requiresRedirectControl(url: task.originalRequest?.url, headers: headers)
        guard let from = response.url?.absoluteString, let to = request.url,
              Self.permitsRequest(url: to, headers: headers),
              CredentialPolicy.shared.mayRedirect(from: from, to: to.absoluteString, carriesCredentials: carriesCredentials) else {
            completionHandler(nil); return
        }
        completionHandler(request)
    }
    func invalidate() { session.invalidateAndCancel() }
    func handleBackgroundEvents(identifier: String, completion: @escaping () -> Void) {
        guard identifier == Self.sessionIdentifier else { completion(); return }
        lock.withLock { backgroundCompletion = completion }
        _ = session
    }
    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        let completion = lock.withLock { () -> (() -> Void)? in
            defer { backgroundCompletion = nil }
            return backgroundCompletion
        }
        Task { @MainActor in
            await DownloadStore.shared.waitUntilReady()
            DownloadStore.shared.networkPolicyChanged()
            completion?()
        }
    }
}
