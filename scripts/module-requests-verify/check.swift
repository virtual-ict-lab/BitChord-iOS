import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// No network connections. Exercise the transport with local URL loading fixtures.
private final class ModuleFixture: URLProtocol {
    static let started = DispatchSemaphore(value: 0)
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let url = request.url!
        if url.path == "/wait" {
            Self.started.signal()
            return
        }
        let response = HTTPURLResponse(url: url, statusCode: url.path == "/missing" ? 404 : 200,
                                       httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data("fixture".utf8))
        if url.path == "/large" {
            client?.urlProtocol(self, didLoad: Data(repeating: 0, count: ModuleRequest.byteLimit))
        }
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

private final class Replies: @unchecked Sendable {
    private let lock = NSLock()
    private var results: [(String?, String?)] = []
    let signal = DispatchSemaphore(value: 0)
    func record(_ result: String?, _ error: String?) {
        lock.withLock { results.append((result, error)) }
        signal.signal()
    }
    var count: Int { lock.withLock { results.count } }
    var first: (String?, String?)? { lock.withLock { results.first } }
}

@main struct VerifyModuleRequests {
    static func verifyDeadlines() {
        let withdrawn = Replies()
        let denied = ModuleReply(timeout: 5, authorized: { false }) { withdrawn.record($0, $1) }
        precondition(denied.budgetMillis == 0 && !denied.isPending)
        denied.finish("stale", nil)
        precondition(withdrawn.count == 1 && withdrawn.first?.0 == nil && withdrawn.first?.1 != nil)
        let workers = ModuleWorkers(limit: 1)
        let stalled = Replies()
        let reply = ModuleReply(timeout: 0.25) { stalled.record($0, $1) }
        let entered = DispatchSemaphore(value: 0)
        let resume = DispatchSemaphore(value: 0)
        let exited = DispatchSemaphore(value: 0)
        workers.submit(reply) {
            entered.signal()
            _ = resume.wait(timeout: .now() + 5)
            reply.finish("late", nil)
            exited.signal()
        }
        precondition(entered.wait(timeout: .now() + 2) == .success)
        precondition(stalled.signal.wait(timeout: .now() + 2) == .success)
        precondition(!reply.isPending && stalled.first?.0 == nil && stalled.first?.1 != nil)
        // A caller timing out must not allow another worker to bypass the live limit.
        let busy = Replies()
        let overflow = ModuleReply(timeout: 5) { busy.record($0, $1) }
        workers.submit(overflow) { fatalError("started while slot was still occupied") }
        precondition(busy.signal.wait(timeout: .now() + 1) == .success)
        precondition(busy.first?.1 != nil && !overflow.isPending)
        resume.signal()
        precondition(exited.wait(timeout: .now() + 2) == .success)
        precondition(stalled.count == 1)
        let normal = Replies()
        let fast = ModuleReply(timeout: 5) { normal.record($0, $1) }
        precondition((1...5000).contains(fast.budgetMillis))
        DispatchQueue.concurrentPerform(iterations: 20) { _ in fast.finish("ok", nil) }
        precondition(normal.first?.0 == "ok" && normal.count == 1 && !fast.isPending)
        workers.submit(fast) { fatalError("completed request was started") }
        print("PASS module timeout, occupied worker limit and single completion")
    }

    static func main() {
        verifyDeadlines()
        let first = "https://one.invalid:8443/dir/script.js?config=fixture"
        let second = "https://two.invalid/dir/script.js"
        let one = ModuleIdentity(moduleID: "one", scriptURL: first)!
        precondition(one != ModuleIdentity(moduleID: "one", scriptURL: second))
        precondition(one != ModuleIdentity(moduleID: "two", scriptURL: first))
        precondition(ModuleIdentity(moduleID: "one", scriptURL: "file:///dummy") == nil)
        precondition(ModuleIdentity(moduleID: "one", scriptURL: "http://one.invalid/script") == nil)
        func request(_ url: String, verb: String = "GET", headers: String = "{}", body: String? = nil) -> URLRequest? {
            ModuleRequest.make(url, relativeTo: first, method: verb, headersJSON: headers, body: body)
        }
        precondition(request("api")?.url?.absoluteString == "https://one.invalid:8443/dir/api")
        precondition(request("/api")?.url?.absoluteString == "https://one.invalid:8443/api")
        precondition(request("file:///dummy") == nil)
        precondition(request("https://user@one.invalid") == nil)
        precondition(request("/api", verb: "CONNECT") == nil)
        precondition(request("/api", headers: #"{"Proxy-Authorization":"fixture"}"#) == nil)
        precondition(request(String(repeating: "x", count: 16_385)) == nil)
        precondition(request("/api", headers: String(repeating: " ", count: 65_535) + "{}") == nil)
        precondition(request("/api", body: "x") == nil)
        precondition(request("/api", headers: #"{"Host":"no.invalid"}"#) == nil)
        precondition(request("/api", headers: #"{"X-Field":"a\nb"}"#) == nil)
        precondition(request("/api", verb: "post", headers: #"{"X-Field":"ok"}"#, body: "x")?.httpMethod == "POST")
        let wrapped = "export const plugin = `module.exports = {};`;"
        precondition(ModuleScript.preprocess(wrapped) == "module.exports = {};")
        precondition(ModuleScript.preprocess("export const url = `one`; var x = 1;").contains("var x = 1;"))

        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ModuleFixture.self]
        let transport = ModuleTransport(configuration: configuration)
        let denied = ModuleReply(authorized: { false }) { _, _ in }
        precondition(transport.perform(request("/ok")!, whilePending: denied) == (0, ""))
        precondition(transport.perform(request("/ok")!) == (200, "fixture"))
        precondition(transport.perform(request("/missing")!) == (404, "fixture"))
        precondition(transport.perform(request("/large")!) == (0, ""))
        precondition(transport.perform(request("/ok")!) == (200, "fixture"))
        let waiting = request("/wait")!
        let finished = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            precondition(transport.perform(waiting) == (0, ""))
            finished.signal()
        }
        precondition(ModuleFixture.started.wait(timeout: .now() + 3) == .success)
        transport.invalidate()
        precondition(finished.wait(timeout: .now() + 3) == .success)
        DispatchQueue.concurrentPerform(iterations: 16) { _ in
            transport.invalidate()
            precondition(transport.perform(waiting) == (0, ""))
        }
        precondition(ModuleFixture.started.wait(timeout: .now()) == .timedOut)
        print("PASS revocation cancels active requests and permanently rejects new ones")
        print("PASS module identity, URL resolution, HTTP framing, script wrappers and bounded transport")
    }
}
