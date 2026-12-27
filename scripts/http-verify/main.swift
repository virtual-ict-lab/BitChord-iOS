import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#else
import BitChordShared
#endif
func check(_ value: Bool, _ message: String) {
    guard value else { fatalError(message) }; print("PASS \(message)")
}
@main struct Verify {
    static func main() async throws {
        let config = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1]))) as! [String: Int]
        let root = "http://127.0.0.1:\(config["first"]!)"
        let other = "http://127.0.0.1:\(config["other"]!)"
        let secret = ["Authorization":"Basic synthetic-fixture", "Cookie":"fixture=synthetic"]
        func swift(_ path: String, headers: [String: String], limit: Int = 8 * 1024 * 1024) async throws -> [String:Any] {
            var request = URLRequest(url: URL(string: root+path)!)
            for (name,value) in headers { request.setValue(value, forHTTPHeaderField:name) }
            let bytes = try await GuardedHTTP.shared.data(for: request, maxBytes: limit)
            return try JSONSerialization.jsonObject(with: bytes) as! [String:Any]
        }
        #if !canImport(FoundationNetworking)
        func kotlin(_ path: String, headers: [String:String]) async throws -> [String:Any] {
            let result: String = try await withCheckedThrowingContinuation { continuation in
                Http.shared.getText(url:root+path, headers:headers, query:[:], timeoutMillis:5000) { value,error in
                    if let error { continuation.resume(throwing:error) }
                    else { continuation.resume(returning:value!) }
                }
            }
            return try JSONSerialization.jsonObject(with:Data(result.utf8)) as! [String:Any]
        }
        #endif
        let swiftSame = try await swift("/same",headers:secret)
        check(swiftSame["authenticated"] as? Bool == true, "Swift same-origin redirect retains synthetic credentials")
        let swiftPublic = try await swift("/cross",headers:[:])
        check(swiftPublic["authenticated"] as? Bool == false, "Swift follows public redirects without credentials")
        let custom = try await swift("/cross", headers: ["X-Fixture": "test"])
        check(custom["custom"] as? Bool == false, "Swift strips provider-specific headers across origins")
        var post = URLRequest(url: URL(string: root + "/submit")!)
        post.httpMethod = "POST"
        do {
            _ = try await GuardedHTTP.shared.data(for: post)
            fatalError("Swift followed a POST redirect")
        } catch {
            check(true, "Swift refuses POST redirects")
        }
        #if !canImport(FoundationNetworking)
        let sharedSame = try await kotlin("/same",headers:secret)
        check(sharedSame["authenticated"] as? Bool == true, "shared HTTP same-origin redirect retains synthetic credentials")
        let sharedPublic = try await kotlin("/cross",headers:[:])
        check(sharedPublic["cookie"] as? Bool == false, "shared HTTP follows public redirects without credentials")
        let sharedCustom = try await kotlin("/cross", headers: ["X-Fixture": "test"])
        check(sharedCustom["custom"] as? Bool == false, "shared HTTP strips provider-specific headers across origins")
        #endif
        let countBefore = try await swift("/counts",headers:[:])["other"] as! Int
        func document(_ path: String, accepting: Set<Int> = [200]) async throws -> GuardedHTTP.Reply {
            try await GuardedHTTP.shared.document(for: URLRequest(url: URL(string: root + path)!),
                                                  maxBytes: 512, accepting: accepting)
        }
        let redirected = try await document("/same")
        check(redirected.status == 200 && !redirected.data.isEmpty, "restricted document accepts same-origin redirect")
        let missing = try await document("/missing", accepting: [200, 404])
        check(missing.status == 404, "restricted API preserves explicitly allowed not-found response")
        do { _ = try await document("/missing"); fatalError("document accepted 404") } catch {}
        do { _ = try await document("/cross"); fatalError("document changed origin") } catch {}
        do { _ = try await swift("/cross",headers:secret); fatalError("Swift forwarded secrets") } catch {}
        do { _ = try await swift("/cross?api_key=fixture",headers:[:]); fatalError("Swift followed a keyed redirect") } catch {}
        do { _ = try await swift("/cross",headers:["Client-Token": "fixture"]); fatalError("Swift forwarded a provider token") } catch {}
        #if !canImport(FoundationNetworking)
        do { _ = try await kotlin("/cross",headers:secret); fatalError("shared HTTP forwarded secrets") } catch {}
        do { _ = try await kotlin("/cross?api_key=fixture",headers:[:]); fatalError("shared HTTP followed a keyed redirect") } catch {}
        do { _ = try await kotlin("/cross",headers:["Client-Token": "fixture"]); fatalError("shared HTTP forwarded a provider token") } catch {}
        #endif
        let countAfter = try await swift("/counts",headers:[:])["other"] as! Int
        check(countBefore == countAfter, "authenticated redirects never reach another origin")
        check(!GuardedHTTP.sameOrigin(URL(string:root)!,URL(string:other)!), "origin includes port")
        check(!GuardedHTTP.sameOrigin(URL(string:root)!,URL(string:root.replacingOccurrences(of:"http:",with:"https:"))!), "origin includes scheme")
        check(GuardedHTTP.canSendCredentials(to: URL(string: root)!), "loopback fixtures can carry credentials")
        check(!GuardedHTTP.canSendCredentials(to: URL(string: "http://example.invalid/")!), "no credentials over public HTTP")
        for path in ["/target", "/unknown-length"] {
            do {
                _ = try await swift(path, headers: [:], limit: 16)
                fatalError("Oversized response accepted")
            } catch let error as URLError {
                check(error.code == .dataLengthExceedsMaximum, "Swift bounds response bytes on \(path)")
            }
        }
        let afterLimit = try await swift("/target", headers: [:])
        check(afterLimit["authenticated"] as? Bool == false, "a rejected download leaves ordinary requests usable")
        let delayed = Task {
            try await GuardedHTTP.shared.data(for: URLRequest(url: URL(string: root + "/delayed")!))
        }
        try await Task.sleep(for: .milliseconds(50))
        delayed.cancel()
        do {
            _ = try await delayed.value
            fatalError("A cancelled task returned a response")
        } catch let error as URLError {
            check(error.code == .cancelled, "cancellation terminates the network request")
        } catch is CancellationError {
            check(true, "cancellation terminates before submission")
        }
        #if !canImport(FoundationNetworking)
        _ = try await kotlin("/set-jar", headers:[:])
        let jar = try await kotlin("/target", headers:[:])
        check(jar["cookieValue"] as? String == "fixture=jar-stale", "provider cookie jar remains available for ordinary requests")
        let explicit = try await kotlin("/target", headers:secret)
        check(explicit["cookieValue"] as? String == "fixture=synthetic", "explicit session cookie is not replaced or duplicated by jar cookies")
        _ = try await kotlin("/clear-jar", headers:[:])
        #endif
    }
}
