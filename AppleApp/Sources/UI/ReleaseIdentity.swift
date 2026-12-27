import Foundation

enum ReleaseChannel {
    case iOSStability, macUpstream

    static var current: Self {
        #if os(iOS)
        .iOSStability
        #else
        .macUpstream
        #endif
    }

    var latestPage: URL {
        switch self {
        case .iOSStability: URL(string: "https://github.com/virtual-ict-lab/BitChord-iOS/releases")!
        case .macUpstream: URL(string: "https://github.com/bagumamartin/BitChord/releases/latest")!
        }
    }

    var publicAPI: URL? {
        switch self {
        case .iOSStability: SideStoreSource.url
        case .macUpstream: URL(string: "https://api.github.com/repos/bagumamartin/BitChord/releases/latest")!
        }
    }
}

struct SideStoreSource: Decodable {
    static let url = URL(string: "https://raw.githubusercontent.com/virtual-ict-lab/BitChord-iOS/main/sidestore.json")!
    static let releases = "https://github.com/virtual-ict-lab/BitChord-iOS/releases"
    struct App: Decodable {
        let bundleIdentifier: String
        let versions: [Version]
    }
    struct Version: Decodable {
        let version, date, localizedDescription, downloadURL, sha256, minOSVersion: String
        let bitChordBuild: Int
        let size: Int64
    }
    let apps: [App]

    func release() -> AppReleaseUpdate? {
        guard apps.count == 1, apps[0].bundleIdentifier == "app.bitchord.BitChord",
              let item = apps[0].versions.first, item.bitChordBuild > 0, item.size > 0,
              item.version.range(of: #"\A[0-9]+\.[0-9]+\.[0-9]+\z"#, options: .regularExpression) != nil,
              item.sha256.utf8.count == 64, item.sha256.allSatisfy({ $0.isASCII && $0.isHexDigit }),
              let date = ISO8601DateFormatter().date(from: item.date) else { return nil }
        let identity = ReleaseIdentity(version: item.version, build: item.bitChordBuild)
        let tag = "v\(identity.key)"
        let name = "BitChord-\(identity.key)-ios-unsigned.ipa"
        guard item.downloadURL == "\(Self.releases)/download/\(tag)/\(name)",
              let page = URL(string: "\(Self.releases)/tag/\(tag)") else { return nil }
        return AppReleaseUpdate(identity: identity, releaseUrl: page, notes: item.localizedDescription,
            publishedAt: date, download: ReleaseAsset(name: name, browser_download_url: item.downloadURL, size: item.size),
            artifact: .init(platform: "ios", name: name, sha256: item.sha256,
                            minimumOS: "iOS \(item.minOSVersion)", installation: "sign-and-install"), revision: nil)
    }

    static func link(ipa: URL? = nil) -> URL {
        var parts = URLComponents()
        parts.scheme = "sidestore"
        parts.host = ipa == nil ? "source" : "install"
        parts.queryItems = [URLQueryItem(name: "url", value: (ipa ?? url).absoluteString)]
        return parts.url!
    }
}

struct ReleaseIdentity: Equatable {
    let version: String
    let build: Int?
    var label: String { build.map { "\(version) (build \($0))" } ?? version }
    var key: String { build.map { "\(version)-build\($0)" } ?? version }
    enum Comparison { case newer, same, older, unknownBuild }
    func compared(to current: ReleaseIdentity) -> Comparison? {
        guard let latestParts = Self.parts(version), let currentParts = Self.parts(current.version) else { return nil }
        for index in 0..<max(latestParts.count, currentParts.count) {
            let latest = index < latestParts.count ? latestParts[index] : 0
            let installed = index < currentParts.count ? currentParts[index] : 0
            if latest != installed { return latest > installed ? .newer : .older }
        }
        guard let build, let installed = current.build else { return .unknownBuild }
        return build == installed ? .same : build > installed ? .newer : .older
    }
    private static func parts(_ raw: String) -> [Int]? {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let text = value.hasPrefix("v") || value.hasPrefix("V") ? String(value.dropFirst()) : value
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard (2...4).contains(parts.count) else { return nil }
        let numbers = parts.compactMap { part -> Int? in
            guard !part.isEmpty, part.allSatisfy(\.isNumber), let number = Int(part), number >= 0 else { return nil }
            return number
        }
        return numbers.count == parts.count ? numbers : nil
    }
}

struct ReleaseAsset: Decodable {
    let name: String
    let browser_download_url: String
    let size: Int64
    var url: URL? {
        if browser_download_url.hasPrefix(SideStoreSource.releases + "/download/") {
            guard name.range(of: #"^BitChord-[0-9]+\.[0-9]+\.[0-9]+-build[0-9]+-ios-unsigned\.ipa$"#, options: .regularExpression) != nil else { return nil }
            let key = name.dropFirst("BitChord-".count).dropLast("-ios-unsigned.ipa".count)
            guard browser_download_url == "\(SideStoreSource.releases)/download/v\(key)/\(name)" else { return nil }
            return URL(string: browser_download_url)
        }
        guard let url = URL(string: browser_download_url), url.scheme == "https",
              url.host == "github.com", url.user == nil, url.password == nil, url.port == nil,
              url.query == nil, url.fragment == nil, url.lastPathComponent == name,
              url.pathComponents.count == 7,
              url.path.hasPrefix("/bagumamartin/BitChord/releases/download/"), !url.path.contains("..") else { return nil }
        return url
    }
}

struct GitHubReleasePayload: Decodable {
    let tag_name: String
    let html_url: String
    let body: String?
    let draft: Bool
    let prerelease: Bool
    let published_at: String?
    let assets: [ReleaseAsset]
}

struct ReleaseManifest: Codable {
    let schema: Int
    let version: String
    let build: Int
    let revision: String
    let artifacts: [Artifact]
    struct Artifact: Codable {
        let platform: String
        let name: String
        let sha256: String
        let minimumOS: String
        let installation: String
    }
    func artifact(for platform: String, assets: [ReleaseAsset]) -> Artifact? {
        guard schema == 1, build > 0,
              artifacts.filter({ $0.platform == platform }).count == 1,
              let artifact = artifacts.first(where: { $0.platform == platform }),
              artifact.sha256.utf8.count == 64, artifact.sha256.allSatisfy({ $0.isASCII && $0.isHexDigit }),
              assets.filter({ $0.name == artifact.name && $0.url != nil && $0.size > 0 }).count == 1 else { return nil }
        let suffix = platform == "ios" ? ".ipa" : ".dmg"
        return artifact.name.lowercased().hasSuffix(suffix) ? artifact : nil
    }
}

struct AppReleaseUpdate: Identifiable {
    let identity: ReleaseIdentity
    let releaseUrl: URL
    let notes: String?
    let publishedAt: Date?
    let download: ReleaseAsset?
    let artifact: ReleaseManifest.Artifact?
    let revision: String?
    var id: String { identity.key }
    var version: String { identity.version }

    var displayNotes: String {
        let text = (notes ?? "").split(separator: "\n", omittingEmptySubsequences: false).filter { line in
            let value = line.trimmingCharacters(in: .whitespaces)
            return !(value.hasPrefix("![") && value.contains("](") && value.hasSuffix(")"))
        }.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? "No release notes were supplied." : text
    }

    /// Ambiguous legacy packages are deliberately left for the release page.
    static func legacyAsset(platform: String, assets: [ReleaseAsset], version: String? = nil) -> ReleaseAsset? {
        let suffix = platform == "ios" ? ".ipa" : ".dmg"
        let matches = assets.filter { asset in
            let name = asset.name.lowercased()
            if let version {
                let prefix = "bitchord-" + version.lowercased()
                guard name == prefix + suffix || name.hasPrefix(prefix + "-") else { return false }
            }
            return name.hasPrefix("bitchord-") && name.hasSuffix(suffix) && asset.size > 0 && asset.url != nil
                && !name.contains("x64") && !name.contains("x86") && !name.contains("intel")
                && !name.contains("debug") && !name.contains("simulator")
        }
        return matches.count == 1 ? matches[0] : nil
    }
}
