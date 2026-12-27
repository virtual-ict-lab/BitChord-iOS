import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(BitChordShared)
import BitChordShared
#endif

/// Native requests use the same credential boundary as the shared HTTP
/// seam. Account cookies never enter this session's cookie storage.
final class GuardedHTTP: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    static let shared = GuardedHTTP()
    private var session: URLSession!
    struct Reply {
        let status: Int
        let data: Data
    }

    private final class Pending {
        let limit: Int
        let documentStatuses: Set<Int>?
        let continuation: CheckedContinuation<Reply, Error>
        var status: Int?
        var data = Data()

        init(limit: Int, documentStatuses: Set<Int>?, continuation: CheckedContinuation<Reply, Error>) {
            self.limit = limit
            self.documentStatuses = documentStatuses
            self.continuation = continuation
        }
    }

    // The session serializes delegate callbacks. Callers may register and
    // cancel tasks from any executor, so protect the task table separately.
    private let lock = NSLock()
    private var pending: [Int: Pending] = [:]

    override init() {
        super.init()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
    }

    func data(for request: URLRequest, maxBytes: Int = 8 * 1024 * 1024) async throws -> Data {
        try await fetch(request, maxBytes: maxBytes, documentStatuses: nil).data
    }

    /// An API or executable document must stay on its original origin.
    /// Endpoints with a defined "missing" response may explicitly accept it.
    func document(for request: URLRequest, maxBytes: Int, accepting statuses: Set<Int> = [200]) async throws -> Reply {
        try await fetch(request, maxBytes: maxBytes, documentStatuses: statuses)
    }

    private func fetch(_ request: URLRequest, maxBytes: Int, documentStatuses: Set<Int>?) async throws -> Reply {
        guard let endpoint = request.url, Self.isWebURL(endpoint) else { throw URLError(.unsupportedURL) }
        guard !Self.carriesCredentials(request) || Self.canSendCredentials(to: endpoint) else {
            throw URLError(.secureConnectionFailed)
        }
        guard maxBytes > 0 else { throw URLError(.dataLengthExceedsMaximum) }
        try Task.checkCancellation()
        let task = session.dataTask(with: request)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                lock.withLock {
                    pending[task.taskIdentifier] = Pending(limit: maxBytes, documentStatuses: documentStatuses,
                                                           continuation: continuation)
                }
                if Task.isCancelled {
                    // Cancellation may have completed before registration.
                    finish(task, error: CancellationError())
                    task.cancel()
                } else {
                    task.resume()
                }
            }
        } onCancel: {
            task.cancel()
        }
    }

    private func finish(_ task: URLSessionTask, error: Error?) {
        guard let result = lock.withLock({ pending.removeValue(forKey: task.taskIdentifier) }) else { return }
        if let error { result.continuation.resume(throwing: error) }
        else if let status = result.status { result.continuation.resume(returning: Reply(status: status, data: result.data)) }
        else { result.continuation.resume(throwing: URLError(.badServerResponse)) }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let request = lock.withLock({ pending[dataTask.taskIdentifier] }),
              let http = response as? HTTPURLResponse,
              request.documentStatuses?.contains(http.statusCode) ?? (200..<300).contains(http.statusCode) else {
            finish(dataTask, error: URLError(.badServerResponse))
            completionHandler(.cancel)
            return
        }
        guard response.expectedContentLength <= Int64(request.limit) else {
            finish(dataTask, error: URLError(.dataLengthExceedsMaximum))
            completionHandler(.cancel)
            return
        }
        request.status = http.statusCode
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard let request = lock.withLock({ pending[dataTask.taskIdentifier] }) else { return }
        // Count delivered bytes even when length is absent or compressed.
        guard data.count <= request.limit - request.data.count else {
            finish(dataTask, error: URLError(.dataLengthExceedsMaximum))
            dataTask.cancel()
            return
        }
        request.data.append(data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        finish(task, error: error)
    }

    private static func isWebURL(_ url: URL) -> Bool {
        ["http", "https"].contains(url.scheme?.lowercased() ?? "") && url.host?.isEmpty == false
            && url.user == nil && url.password == nil && (1...65535).contains(url.port ?? 443)
    }

    static func canSendCredentials(to url: URL) -> Bool {
        guard isWebURL(url) else { return false }
        #if canImport(BitChordShared)
        return CredentialPolicy.shared.canSendCredentials(url: url.absoluteString)
        #else
        // Standalone Foundation tests have no shared framework.
        return url.scheme?.lowercased() == "https" || ["127.0.0.1", "localhost", "[::1]"].contains(url.host ?? "")
        #endif
    }

    static func sameOrigin(_ first: URL, _ second: URL) -> Bool {
        guard isWebURL(first), isWebURL(second) else { return false }
        let port: (URL) -> Int = { $0.port ?? ($0.scheme?.lowercased() == "https" ? 443 : 80) }
        return first.scheme?.lowercased() == second.scheme?.lowercased() &&
            first.host?.lowercased() == second.host?.lowercased() && port(first) == port(second)
    }

    private static func carriesCredentials(_ request: URLRequest) -> Bool {
        if (request.allHTTPHeaderFields ?? [:]).keys.contains(where: {
            let name = $0.lowercased()
            return ["authorization", "proxy-authorization", "cookie", "x-api-key"].contains(name)
                || name.hasPrefix("x-goog-") || name.hasSuffix("-token")
        }) { return true }
        guard let url = request.url else { return false }
        return hasCredentialQuery(url)
    }

    static func hasCredentialQuery(_ url: URL) -> Bool {
        return URLComponents(url: url, resolvingAgainstBaseURL: true)?.queryItems?.contains {
            ["api_key", "apikey", "access_token", "token"].contains($0.name.lowercased())
        } == true
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        guard let pendingRequest = lock.withLock({ pending[task.taskIdentifier] }),
              let original = task.originalRequest, let from = original.url, let to = request.url,
              pendingRequest.documentStatuses == nil || Self.sameOrigin(from, to),
              ["GET", "HEAD"].contains(original.httpMethod?.uppercased() ?? "GET"),
              let previous = response.url, Self.isWebURL(to),
              !(previous.scheme?.lowercased() == "https" && to.scheme?.lowercased() != "https")
        else { completionHandler(nil); return }
        let carriesCredentials = Self.carriesCredentials(original)
        guard !carriesCredentials || Self.sameOrigin(from, to),
              !Self.carriesCredentials(request) || Self.canSendCredentials(to: to)
        else { completionHandler(nil); return }
        var next = request
        if carriesCredentials {
            for (key, value) in original.allHTTPHeaderFields ?? [:] { next.setValue(value, forHTTPHeaderField: key) }
        } else if !Self.sameOrigin(previous, to) {
            // A custom provider can choose any header name for a secret.
            let publicHeaders: Set<String> = ["accept", "accept-encoding", "accept-language", "range", "user-agent"]
            for key in (request.allHTTPHeaderFields ?? [:]).keys where !publicHeaders.contains(key.lowercased()) {
                next.setValue(nil, forHTTPHeaderField: key)
            }
        }
        completionHandler(next)
    }
}
