import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// The same module name can occur in several indexes and at different script URLs.
/// Both the interpreter and its private cookies belong to this identity.
struct ModuleIdentity: Hashable {
    let moduleID: String
    let scriptURL: String

    init?(moduleID: String, scriptURL: String) {
        guard let url = URL(string: scriptURL), url.scheme?.lowercased() == "https",
              url.host?.isEmpty == false, url.user == nil, url.password == nil else { return nil }
        self.moduleID = moduleID
        self.scriptURL = scriptURL
    }
}

/// Give downloads, worker waits and evaluation a single monotonic deadline.
/// Permission may also be withdrawn while a request is in progress.
final class ModuleReply: @unchecked Sendable {
    private let deadline: DispatchTime
    private let authorized: () -> Bool
    private let lock = NSLock()
    private var handler: (@Sendable (String?, String?) -> Void)?

    init(timeout: TimeInterval = 60, authorized: @escaping () -> Bool = { true },
         handler: @escaping @Sendable (String?, String?) -> Void) {
        self.handler = handler
        self.authorized = authorized
        deadline = .now() + timeout
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: deadline) { [weak self] in
            self?.finish(nil, "Module timed out")
        }
    }

    var isPending: Bool {
        if DispatchTime.now() >= deadline { finish(nil, "Module timed out") }
        else if !authorized() { finish(nil, "Module permission withdrawn") }
        return lock.withLock { handler != nil }
    }

    var budgetMillis: Int64 {
        guard isPending else { return 0 }
        let now = DispatchTime.now().uptimeNanoseconds
        guard deadline.uptimeNanoseconds > now else { return 0 }
        return Int64((deadline.uptimeNanoseconds - now) / 1_000_000)
    }

    func finish(_ result: String?, _ error: String?) {
        let callback = lock.withLock {
            defer { handler = nil }
            return handler
        }
        guard let callback else { return }
        if DispatchTime.now() >= deadline { callback(nil, "Module timed out") }
        else if !authorized() { callback(nil, "Module permission withdrawn") }
        else { callback(result, error) }
    }
}

/// Eviction can leave a pool alive while its interpreters are running.
/// Keep the global slot until the real worker exits, even after a timeout.
final class ModuleWorkers: Sendable {
    private let slots: DispatchSemaphore
    init(limit: Int) { slots = DispatchSemaphore(value: limit) }

    func submit(_ reply: ModuleReply, work: @escaping @Sendable () -> Void) {
        guard reply.isPending else { return }
        guard slots.wait(timeout: .now()) == .success else {
            reply.finish(nil, "Module workers busy")
            return
        }
        DispatchQueue.global(qos: .utility).async { [slots] in
            defer { slots.signal() }
            if reply.isPending { work() }
        }
    }
}

/// A module may supply application headers. Session routing and framing stay with Foundation.
enum ModuleRequest {
    static let timeout: TimeInterval = 20
    static let byteLimit = 4 * 1024 * 1024
    private static let methods = ["GET", "HEAD", "POST", "PUT", "DELETE", "PATCH", "OPTIONS"]
    private static let managed = ["host", "content-length", "transfer-encoding", "connection", "upgrade",
                                  "proxy-authorization", "proxy-connection", "te", "trailer"]
    private static let token = CharacterSet(charactersIn:
        "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789!#$%&'*+-.^_`|~")

    static func make(
        _ url: String, relativeTo base: String, method: String, headersJSON: String, body: String?
    ) -> URLRequest? {
        guard url.utf8.count <= 16_384, method.utf8.count <= 16,
              headersJSON.utf8.count <= 65_536 else { return nil }
        let verb = method.isEmpty ? "GET" : method.uppercased()
        guard methods.contains(verb), let origin = URL(string: base),
              let endpoint = URL(string: url, relativeTo: origin)?.absoluteURL,
              endpoint.scheme?.lowercased() == "https", endpoint.host?.isEmpty == false,
              endpoint.user == nil, endpoint.password == nil,
              let headers = try? JSONSerialization.jsonObject(with: Data(headersJSON.utf8)) as? [String: Any],
              headers.count <= 128
        else { return nil }
        var request = URLRequest(url: endpoint, timeoutInterval: timeout)
        request.httpMethod = verb
        var names = Set<String>()
        for (key, value) in headers {
            guard let string = value as? String else { continue }
            let name = key.lowercased()
            guard !key.isEmpty, key.unicodeScalars.allSatisfy(token.contains),
                  names.insert(name).inserted, !managed.contains(name),
                  !string.unicodeScalars.contains(where: { $0 != "\t" && CharacterSet.controlCharacters.contains($0) })
            else { return nil }
            request.setValue(string, forHTTPHeaderField: key)
        }
        if !names.contains("user-agent") {
            request.setValue("Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 "
                + "(KHTML, like Gecko) Chrome/130.0.0.0 Safari/537.36", forHTTPHeaderField: "User-Agent")
        }
        if let body, !body.isEmpty {
            guard verb != "GET", verb != "HEAD", body.utf8.count <= byteLimit else { return nil }
            request.httpBody = Data(body.utf8)
            if !names.contains("content-type") {
                request.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
            }
        }
        return request
    }
}

enum ModuleScript {

    // MARK: - Pre-processing

    /// Strip ES-module `export` keywords so the script runs inside an IIFE that
    /// gives it a CommonJS-style `module.exports`.
    ///
    /// Also unwraps the template-literal export format some sources use —
    /// ``export const x = `…actual JS…` `` — where the payload is not JavaScript
    /// at all until the backticks come off. Without this the previous host got a
    /// `SyntaxError` on the first `export` and every such module failed to load.
    static func preprocess(_ code: String) -> String {
        let trimmed = code.trimmingCharacters(in: .whitespacesAndNewlines)

        if let open = firstMatch(of: #"^export\s+const\s+\w+\s*=\s*`"#, in: trimmed),
           let close = closingBacktick(in: trimmed, from: open.upperBound),
           ["", ";"].contains(trimmed[trimmed.index(after: close)...].trimmingCharacters(in: .whitespacesAndNewlines)) {
            return String(trimmed[open.upperBound..<close])
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }

        var result = trimmed
        result = replacing(
            #"\bexport\s+default\s+(?=function|class|const|let|var|async)"#, in: result
        ) { _ in "" }
        result = replacing(
            #"\bexport\s+(const|let|var|function|class|async)\b"#, in: result
        ) { $0.replacingOccurrences(of: "export", with: "") }
        return replacing(#"\bexport\s*\{[^}]*\}\s*;?"#, in: result) { _ in "" }
    }

    private static func firstMatch(
        of pattern: String, in text: String
    ) -> Range<String.Index>? {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let match = regex.firstMatch(
            in: text, range: NSRange(text.startIndex..., in: text)
        )
        guard let match else { return nil }
        return Range(match.range, in: text)
    }

    private static func replacing(
        _ pattern: String, in text: String, with transform: @escaping (String) -> String
    ) -> String {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return text }
        var result = ""
        var cursor = text.startIndex
        regex.enumerateMatches(in: text, range: NSRange(text.startIndex..., in: text)) {
            match, _, _ in
            guard let match, let matched = Range(match.range, in: text) else { return }
            result += text[cursor..<matched.lowerBound]
            result += transform(String(text[matched]))
            cursor = matched.upperBound
        }
        return result + text[cursor...]
    }

    private static func closingBacktick(
        in text: String, from start: String.Index
    ) -> String.Index? {
        var index = start
        while index < text.endIndex {
            if text[index] == "\\" {
                index = text.index(index, offsetBy: 2, limitedBy: text.endIndex)
                    ?? text.endIndex
                continue
            }
            if text[index] == "`" { return index }
            index = text.index(after: index)
        }
        return nil
    }
}

/// One ephemeral session per interpreter pool. The synchronous JS binding runs
/// off the caller's executor. Only the serial delegate queue mutates responses.
final class ModuleTransport: @unchecked Sendable {
    private let handler = Handler()
    private let session: URLSession
    private let lifecycle = NSLock()
    private var invalidated = false

    init(configuration: URLSessionConfiguration = .ephemeral) {
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.httpCookieAcceptPolicy = .onlyFromMainDocumentDomain
        configuration.timeoutIntervalForRequest = ModuleRequest.timeout
        configuration.timeoutIntervalForResource = ModuleRequest.timeout
        configuration.httpMaximumConnectionsPerHost = 4
        session = URLSession(configuration: configuration, delegate: handler, delegateQueue: nil)
    }

    func invalidate() {
        let cancel = lifecycle.withLock {
            guard !invalidated else { return false }
            invalidated = true
            return true
        }
        if cancel { session.invalidateAndCancel() }
    }

    deinit { invalidate() }

    func perform(_ request: URLRequest, whilePending operation: ModuleReply? = nil) -> (Int, String) {
        guard operation?.isPending != false else { return (0, "") }
        // A revoked session cannot create new tasks. Register the callback before
        // cancellation is possible, even when approval changes on another queue.
        guard let (task, reply) = lifecycle.withLock({ () -> (URLSessionDataTask, Reply)? in
            guard !invalidated else { return nil }
            let task = session.dataTask(with: request)
            let reply = handler.register(task)
            task.resume()
            return (task, reply)
        }) else { return (0, "") }
        let deadline = DispatchTime.now() + ModuleRequest.timeout + 5
        while reply.done.wait(timeout: min(.now() + .milliseconds(200), deadline)) != .success {
            if DispatchTime.now() >= deadline || operation?.isPending == false {
                task.cancel()
                return (0, "")
            }
        }
        guard operation?.isPending != false else { return (0, "") }
        return (reply.status, String(data: reply.body, encoding: .utf8) ?? "")
    }

    private final class Reply {
        let done = DispatchSemaphore(value: 0)
        var status = 0
        var body = Data()
        var rejected = false
    }

    private final class Handler: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        private let lock = NSLock()
        private var pending: [Int: Reply] = [:]

        func register(_ task: URLSessionTask) -> Reply {
            let reply = Reply()
            lock.withLock { pending[task.taskIdentifier] = reply }
            return reply
        }

        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                        completionHandler: @escaping (URLRequest?) -> Void) {
            guard let origin = task.originalRequest?.url, let target = request.url,
                  GuardedHTTP.sameOrigin(origin, target) else { completionHandler(nil); return }
            completionHandler(request)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
            guard response is HTTPURLResponse, response.expectedContentLength <= Int64(ModuleRequest.byteLimit)
            else {
                lock.withLock { pending[dataTask.taskIdentifier]?.rejected = true }
                completionHandler(.cancel)
                return
            }
            completionHandler(.allow)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            guard let reply = lock.withLock({ pending[dataTask.taskIdentifier] }) else { return }
            guard !reply.rejected, data.count <= ModuleRequest.byteLimit - reply.body.count else {
                reply.rejected = true
                dataTask.cancel()
                return
            }
            reply.body.append(data)
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            guard let reply = lock.withLock({ pending.removeValue(forKey: task.taskIdentifier) }) else { return }
            if error == nil && !reply.rejected {
                reply.status = (task.response as? HTTPURLResponse)?.statusCode ?? 0
            } else {
                reply.body.removeAll()
            }
            reply.done.signal()
        }
    }
}
