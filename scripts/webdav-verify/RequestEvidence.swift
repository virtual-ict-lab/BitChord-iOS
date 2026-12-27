import Foundation

/// Match each expected resource at the alternate loopback host. An unrelated
/// 401 or a rejected request that carried a header does not establish privacy.
enum WebDavRequestEvidence {
    static func sawAnonymousRefusal(of address: String, in log: String) -> Bool {
        guard let url = URL(string: address), url.host == "127.0.0.1" else { return false }
        var sawRequest = false
        for entry in log.split(separator: "\n") {
            let fields = entry.split(separator: " ")
            guard fields.count == 5, fields[0] == "GET", fields[3] == "alternate",
                  String(fields[1]).removingPercentEncoding == url.path else { continue }
            guard fields[2] == "401", fields[4] == "anonymous" else { return false }
            sawRequest = true
        }
        return sawRequest
    }
}
