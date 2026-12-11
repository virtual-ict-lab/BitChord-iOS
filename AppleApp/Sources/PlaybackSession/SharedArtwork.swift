import Foundation

enum SharedArtwork {
    static let maximumPixels = 1200
    private static let tiers = [64, 96, 128, 192, 256, 384, 544, 768, 960, maximumPixels]
    // Only the final size option of an image URL is mutable. The identifier,
    // crop and encoding options remain byte-for-byte the same.
    private static let dimensions = try! NSRegularExpression(
        pattern: #"=(?:w([0-9]{1,6})-h([0-9]{1,6})|s([0-9]{1,6}))(?=(?:-(?:c|k|p|no|nu|rj|rw|mo|nd|v[0-9]+|l[0-9]+|c0x[0-9a-fA-F]{8}))*$)"#
    )
    private static let imageHosts = ["googleusercontent.com", "ggpht.com"]

    private struct Hint {
        let range: Range<String.Index>
        let width: Int
        let height: Int
        let longestOnly: Bool
    }

    private static func hint(_ url: String) -> Hint? {
        guard let parts = URLComponents(string: url), parts.scheme?.lowercased() == "https",
              let host = parts.host?.lowercased(), parts.user == nil, parts.password == nil,
              parts.port == nil, parts.query == nil, parts.fragment == nil,
              let labelEnd = host.firstIndex(of: "."),
              imageHosts.contains(String(host[host.index(after: labelEnd)...])) else { return nil }
        let label = host[..<labelEnd]
        let number = label.dropFirst(2)
        guard (label.hasPrefix("lh") || label.hasPrefix("yt")), !number.isEmpty,
              number.allSatisfy({ $0.isASCII && $0.isNumber }),
              let slash = url.lastIndex(of: "/"),
              let match = dimensions.firstMatch(in: url, range: NSRange(url.index(after: slash)..<url.endIndex, in: url)),
              let range = Range(match.range, in: url) else { return nil }
        if let size = Range(match.range(at: 3), in: url), let pixels = Int(url[size]) {
            return Hint(range: range, width: pixels, height: pixels, longestOnly: true)
        }
        guard let w = Range(match.range(at: 1), in: url), let h = Range(match.range(at: 2), in: url),
              let width = Int(url[w]), let height = Int(url[h]), width > 0, height > 0 else { return nil }
        return Hint(range: range, width: width, height: height, longestOnly: false)
    }

    static func pixelHint(_ url: String) -> Int? {
        hint(url).map { max($0.width, $0.height) }
    }

    static func canonicalURL(_ url: String) -> String {
        guard let info = hint(url) else { return url }
        if info.longestOnly { return url.replacingCharacters(in: info.range, with: "=s*") }
        let ratio = aspect(of: info)
        // A CDN may return genuinely different crops of the same photo.
        return url.replacingCharacters(in: info.range, with: "=w*-h*") + "\u{0}aspect=\(ratio.width):\(ratio.height)"
    }

    static func legacyCanonicalURL(_ url: String) -> String? {
        guard let info = hint(url) else { return nil }
        let expected = info.longestOnly ? url : url.replacingCharacters(in: info.range, with: "=w*-h*")
        // The old rule also rewrote arbitrary text in file identities. Never
        // adopt data from a key that would conflate two different image IDs.
        let old = url.replacingOccurrences(of: #"w\d+-h\d+"#, with: "w*-h*", options: .regularExpression)
        return old == expected ? expected : nil
    }

    static func matchesCrop(_ url: String, width: Int, height: Int) -> Bool {
        guard width > 0, height > 0 else { return false }
        guard let info = hint(url), !info.longestOnly else { return true }
        if info.width >= info.height {
            return abs(Double(height) - Double(width) * Double(info.height) / Double(info.width)) <= 0.5
        }
        return abs(Double(width) - Double(height) * Double(info.width) / Double(info.height)) <= 0.5
    }

    static func acceptsLegacyDisplayImage(_ url: String, width: Int, height: Int) -> Bool {
        if url.range(of: #"w\d+-h\d+"#, options: .regularExpression) != nil && legacyCanonicalURL(url) == nil {
            return false
        }
        return matchesCrop(url, width: width, height: height)
    }

    private static func aspect(of hint: Hint) -> (width: Int, height: Int) {
        var a = hint.width
        var b = hint.height
        while b != 0 { (a, b) = (b, a % b) }
        return (hint.width / a, hint.height / a)
    }

    static func displayPixels(points: CGFloat, scale: CGFloat) -> Int {
        let pixels = (points * scale).rounded(.up)
        return tiers.first { CGFloat($0) >= pixels } ?? maximumPixels
    }

    static func displayURL(_ url: String, width: CGFloat, height: CGFloat, scale: CGFloat) -> String {
        let info = hint(url)
        var points = max(width, height)
        if let info, !info.longestOnly {
            // scaledToFill must have enough pixels on both axes after cropping.
            points = max(width / CGFloat(info.width), height / CGFloat(info.height)) * CGFloat(max(info.width, info.height))
        }
        return sized(url, displayPixels(points: points, scale: scale), hint: info)
    }

    static func sized(_ url: String, _ px: Int) -> String? {
        sized(url, px, hint: hint(url))
    }

    private static func sized(_ url: String, _ px: Int, hint: Hint?) -> String {
        let size = min(maximumPixels, max(1, px))
        if LocalArtwork.isReference(url) { return LocalArtwork.sizedReference(url, pixels: size) }
        guard let hint else { return url }
        let token: String
        if hint.longestOnly {
            token = "=s\(size)"
        } else {
            let ratio = aspect(of: hint)
            let stride = max(ratio.width, ratio.height)
            // Keep ordinary ratios exact across tiers, without requesting a
            // giant image for a row when the source ratio has large coprime axes.
            let exact = min(maximumPixels / stride, (size + stride - 1) / stride)
            let longest = exact > 0 && abs(exact * stride - size) <= max(8, size / 16) ? exact * stride : size
            let factor = Double(longest) / Double(max(hint.width, hint.height))
            let width = max(1, Int((Double(hint.width) * factor).rounded()))
            let height = max(1, Int((Double(hint.height) * factor).rounded()))
            token = "=w\(width)-h\(height)"
        }
        return url.replacingCharacters(in: hint.range, with: token)
    }
}

/// Retry a visible preview once per restored connection, including a connection
/// that was restored while its original request was still finishing.
struct ArtworkReconnectRetry<ID: Equatable> {
    private var pending: ID?
    private var recoveries = 0
    private(set) var revision = 0

    mutating func start(_ id: ID) -> (recovery: Int, isRetry: Bool) {
        let isRetry = pending == id
        pending = nil
        return (recoveries, isRetry)
    }

    mutating func finish(_ id: ID, satisfied: Bool, startedAt: Int) {
        pending = satisfied ? nil : id
        if !satisfied, recoveries > startedAt { revision = recoveries }
    }

    mutating func reconnected(_ id: ID) {
        recoveries += 1
        if pending == id { revision = recoveries }
    }
}
