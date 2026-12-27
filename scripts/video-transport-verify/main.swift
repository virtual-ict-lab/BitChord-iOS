import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

@main struct VideoTransportVerification {
    static func main() async throws {
        let port = UInt16(CommandLine.arguments[1])!
        let base = URL(string: "http://127.0.0.1:\(port)")!
        func fetch(_ path: String, privateHeader: Bool = false) async throws -> (Data, Int) {
            var request = URLRequest(url: base.appendingPathComponent(path), timeoutInterval: 10)
            if privateHeader { request.setValue("fixture", forHTTPHeaderField: "X-Private") }
            if path == "range-long" { request.setValue("bytes=0-1", forHTTPHeaderField: "Range") }
            let (data, response) = try await VideoRangeDelivery.fetch(request, limit: 3)
            return (data, (response as! HTTPURLResponse).statusCode)
        }

        let (sample, status) = try await fetch("ok")
        precondition(sample == Data([1, 2, 3]) && status == 200)
        for path in ["long", "unknown-length", "range-long"] {
            do {
                _ = try await fetch(path)
                fatalError("Over-limit body accepted")
            } catch let error as URLError {
                precondition(error.code == .dataLengthExceedsMaximum)
            }
        }
        let (same, _) = try await fetch("same", privateHeader: true)
        let (_, refused) = try await fetch("other", privateHeader: true)
        let (publicData, _) = try await fetch("other")
        precondition(same == sample && refused == 302 && publicData == sample)

        let obsolete = Task { try await fetch("slow") }
        try await Task.sleep(for: .milliseconds(100))
        obsolete.cancel()
        do { _ = try await obsolete.value; fatalError("Cancelled request succeeded") }
        catch let error as URLError { precondition(error.code == .cancelled) }
        catch is CancellationError {}

        try await withThrowingTaskGroup(of: Data.self) { group in
            for _ in 0..<16 {
                let request = URLRequest(url: base.appendingPathComponent("ok"))
                group.addTask { try await VideoRangeDelivery.fetch(request, limit: 3).0 }
            }
            for try await bytes in group { precondition(bytes == sample) }
        }
        print("PASS media byte limits, cookie isolation, redirects, cancellation and concurrent requests")
    }
}
