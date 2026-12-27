import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

enum VideoRangeDelivery {
    /// Length and offsets can still match after the server replaces a file.
    /// Check all supplied entity tags, including concurrent requests.
    final class EntityTag: @unchecked Sendable {
        private let lock = NSLock()
        private var value: String?

        func check(_ response: HTTPURLResponse) throws {
            guard let tag = response.value(forHTTPHeaderField: "ETag") else { return }
            try lock.withLock {
                if let value, value != tag { throw URLError(.badServerResponse) }
                value = tag
            }
        }
    }

    /// A 206 must describe the bytes we requested, even if the body happens
    /// to have the right length. The last offset is inclusive.
    static func contentRange(_ value: String?) -> (start: Int64, end: Int64, total: Int64?)? {
        guard let value, value.utf8.count <= 128 else { return nil }
        let fields = value.split(whereSeparator: { $0 == " " || $0 == "\t" })
        guard fields.count == 2, fields[0].lowercased() == "bytes" else { return nil }
        let parts = fields[1].split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }
        let offsets = parts[0].split(separator: "-", omittingEmptySubsequences: false)
        func number(_ text: Substring) -> Int64? {
            guard text.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
            return Int64(text)
        }
        guard offsets.count == 2, let first = number(offsets[0]), let last = number(offsets[1]),
              first <= last else { return nil }
        if parts[1] == "*" { return (first, last, nil) }
        guard let total = number(parts[1]), total > last else { return nil }
        return (first, last, total)
    }

    /// A server that ignores Range may send a complete 200. A response
    /// describing only a prefix must never replace the complete recording.
    static func isCompleteBody(_ response: HTTPURLResponse, count: Int) -> Bool {
        guard response.statusCode == 200, count > 0 else { return false }
        if let length = response.value(forHTTPHeaderField: "Content-Length"), Int(length) != count { return false }
        guard let field = response.value(forHTTPHeaderField: "Content-Range") else { return true }
        guard let range = contentRange(field) else { return false }
        return range.start == 0 && range.end == Int64(count - 1) && range.total == Int64(count)
    }

    /// For an unknown-length sequence, a 416 proves EOF only when its
    /// unsatisfied range reports exactly the number of bytes already received.
    static func confirmsEnd(_ value: String?, at offset: Int64) -> Bool {
        guard let value, value.utf8.count <= 128 else { return false }
        let fields = value.split(whereSeparator: { $0 == " " || $0 == "\t" })
        guard fields.count == 2, fields[0].lowercased() == "bytes", fields[1].hasPrefix("*/") else { return false }
        let size = fields[1].dropFirst(2)
        return size.utf8.allSatisfy { (48...57).contains($0) } && Int64(size) == offset
    }

    static func allowsSource(_ url: URL) -> Bool {
        guard url.user == nil, url.password == nil, let host = url.host, !host.isEmpty else { return false }
        // The local decoded-frame benchmark serves its generated fixture on loopback.
        return url.scheme?.lowercased() == "https" ||
            (url.scheme?.lowercased() == "http" && ["127.0.0.1", "[::1]", "localhost"].contains(host))
    }

    /// AVFoundation follows HLS redirects itself, so only public headers
    /// may leave the guarded range transport.
    static func publicHeaders(_ headers: [String: String]) -> Bool {
        let allowed: Set<String> = ["user-agent", "accept", "accept-language", "accept-encoding",
                                    "range", "origin", "referer", "cache-control"]
        return headers.keys.allSatisfy { allowed.contains($0.lowercased()) }
    }

    static func fetch(_ request: URLRequest, limit: Int) async throws -> (Data, URLResponse) {
        try await VideoRangeSession.shared.fetch(request, limit: limit)
    }

    /// Keep a bounded window in flight, but deliver each contiguous range as
    /// soon as it arrives. A slow fourth request must not delay the first byte.
    static func stream(
        from first: Int64, to end: Int64, chunkBytes: Int64, parallel: Int,
        fetch: @escaping @Sendable (Int64, Int64) async throws -> Data,
        receive: (Data) throws -> Void
    ) async throws {
        guard first >= 0, end >= first, chunkBytes > 0, parallel > 0 else { throw URLError(.badURL) }
        try await withThrowingTaskGroup(of: (Int64, Data).self) { group in
            var requested = first
            var delivered = first
            var pending: [Int64: Data] = [:]
            func enqueue() {
                guard requested < end else { return }
                let start = requested
                let stop = start + min(chunkBytes, end - start)
                requested = stop
                group.addTask {
                    try Task.checkCancellation()
                    let data = try await fetch(start, stop - 1)
                    guard data.count == Int(stop - start) else { throw URLError(.badServerResponse) }
                    return (start, data)
                }
            }
            for _ in 0..<parallel { enqueue() }
            while let (start, bytes) = try await group.next() {
                try Task.checkCancellation()
                pending[start] = bytes
                while let bytes = pending.removeValue(forKey: delivered) {
                    try Task.checkCancellation()
                    try receive(bytes)
                    delivered += Int64(bytes.count)
                    // Refill only after delivery: pending + running never
                    // grows beyond the configured window on a slow first range.
                    enqueue()
                }
            }
        }
    }
}

/// Reuse CDN connections, without the app's cookies or credential store.
/// Bound the received body as chunks arrive: data(for:) would first buffer
/// the entire movie when a server ignores a small Range request.
private final class VideoRangeSession: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    static let shared = VideoRangeSession()
    private final class Transfer {
        var limit: Int
        let continuation: CheckedContinuation<(Data, URLResponse), Error>
        var bytes = Data()
        init(limit: Int, continuation: CheckedContinuation<(Data, URLResponse), Error>) {
            self.limit = limit
            self.continuation = continuation
        }
    }
    private let lock = NSLock()
    private var transfers: [Int: Transfer] = [:]
    private var session: URLSession!

    private override init() {
        super.init()
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.urlCache = nil
        session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
    }

    func fetch(_ request: URLRequest, limit: Int) async throws -> (Data, URLResponse) {
        guard let url = request.url, VideoRangeDelivery.allowsSource(url), limit > 0 else { throw URLError(.badURL) }
        var request = request
        request.httpShouldHandleCookies = false
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        let task = session.dataTask(with: request)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                lock.withLock { transfers[task.taskIdentifier] = Transfer(limit: limit, continuation: continuation) }
                // Cancellation can race registration, including before the task ever starts.
                if Task.isCancelled { finish(task, error: CancellationError()) }
                else { task.resume() }
            }
        } onCancel: {
            task.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        guard let original = task.originalRequest, let from = original.url, let to = request.url,
              VideoRangeDelivery.allowsSource(to), from.scheme?.lowercased() == to.scheme?.lowercased()
        else { completionHandler(nil); return }
        let defaultPort = from.scheme?.lowercased() == "https" ? 443 : 80
        let sameOrigin = from.host?.lowercased() == to.host?.lowercased() &&
            (from.port ?? defaultPort) == (to.port ?? defaultPort)
        let headers = original.allHTTPHeaderFields ?? [:]
        guard sameOrigin || VideoRangeDelivery.publicHeaders(headers) else { completionHandler(nil); return }
        var next = request
        next.httpShouldHandleCookies = false
        for (name, value) in headers { next.setValue(value, forHTTPHeaderField: name) }
        completionHandler(next)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        // The initial audio probe permits a larger 200 full-body fallback.
        // A 206 never needs more memory than its requested range, even if
        // the response omits Content-Length.
        var rangeLimit: Int?
        if (response as? HTTPURLResponse)?.statusCode == 206,
           let field = dataTask.originalRequest?.value(forHTTPHeaderField: "Range"),
           field.hasPrefix("bytes="), let requested = VideoRangeDelivery.contentRange("bytes \(field.dropFirst(6))/*"),
           requested.end < Int64.max {
            rangeLimit = Int(requested.end - requested.start + 1)
        }
        let limit = lock.withLock {
            guard let transfer = transfers[dataTask.taskIdentifier] else { return 0 }
            if let rangeLimit { transfer.limit = min(transfer.limit, rangeLimit) }
            return transfer.limit
        }
        guard limit > 0, response.expectedContentLength <= Int64(limit) else {
            finish(dataTask, error: URLError(.dataLengthExceedsMaximum))
            completionHandler(.cancel)
            return
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let accepted = lock.withLock {
            guard let transfer = transfers[dataTask.taskIdentifier],
                  data.count <= transfer.limit - transfer.bytes.count else { return false }
            transfer.bytes.append(data)
            return true
        }
        if !accepted {
            finish(dataTask, error: URLError(.dataLengthExceedsMaximum))
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        finish(task, error: error)
    }

    private func finish(_ task: URLSessionTask, error: Error?) {
        guard let transfer = lock.withLock({ transfers.removeValue(forKey: task.taskIdentifier) }) else { return }
        if let error { transfer.continuation.resume(throwing: error) }
        else if let response = task.response { transfer.continuation.resume(returning: (transfer.bytes, response)) }
        else { transfer.continuation.resume(throwing: URLError(.badServerResponse)) }
    }
}
