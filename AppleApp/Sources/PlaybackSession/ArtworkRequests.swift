import Foundation

/// All artwork surfaces share raw disk bytes and one coalesced network request.
actor ArtworkRequests {
    static let shared = ArtworkRequests()
    // Profile portraits remain available when the user clears album artwork.
    static let profiles = ArtworkRequests(store: OfflineArtworkStore(audioDirectories: [],
        imageDirectory: DiskCache.cachesSubfolder("profile-images"), diskLimit: 4 * 1024 * 1024))
    private let store: OfflineArtworkStore
    private let fetch: @Sendable (String, [String: String]) async -> Data?
    private var flights: [String: [Int: Task<Data?, Never>]] = [:]
    private var failedUpgrades: [String: Date] = [:]
    init(store: OfflineArtworkStore = .shared, fetch: @escaping @Sendable (String, [String: String]) async -> Data? = { url, headers in
        guard let endpoint = URL(string: url) else { return nil }
        var request = URLRequest(url: endpoint); request.timeoutInterval = 15
        headers.forEach { request.setValue($0.value, forHTTPHeaderField: $0.key) }
        return try? await GuardedHTTP.shared.data(for: request)
    }) { self.store = store; self.fetch = fetch }
    func data(url: String, headers: [String: String], minimumPixels: Int = 0, retryAfterNetworkChange: Bool = false) async -> Data? {
        let key = OfflineArtworkStore.key(url: url, headers: headers)
        let target = SharedArtwork.pixelHint(url) == nil ? 0 : min(SharedArtwork.maximumPixels, max(0, minimumPixels))
        if let active = flights[key]?.filter({ $0.key >= target }).min(by: { $0.key < $1.key }) {
            return await active.value.value
        }
        if retryAfterNetworkChange { failedUpgrades[key] = nil }
        let task = Task<Data?, Never> {
            if LocalArtwork.isReference(url) { return await LocalArtwork.shared.data(for: url) }
            let generation = await store.cacheGeneration
            let saved = await store.cachedData(url: url, headers: headers)
            if let saved {
                if await store.satisfies(saved, url: url, headers: headers, minimumPixels: target) { return saved }
                if let expiry = failedUpgrades[key], expiry > Date() { return saved }
            }
            let request = target > 0 ? SharedArtwork.sized(url, target) ?? url : url
            if let bytes = await fetch(request, headers),
               let image = await store.cache(data: bytes, url: url, headers: headers, requestedPixels: target, generation: generation) {
                failedUpgrades[key] = nil
                return image
            }
            var fallback = saved
            if fallback == nil, request != url, let preview = SharedArtwork.pixelHint(url), preview < target {
                if let smaller = flights[key]?[preview] {
                    fallback = await smaller.value
                } else if let bytes = await fetch(url, headers) {
                    fallback = await store.cache(data: bytes, url: url, headers: headers, requestedPixels: preview, generation: generation)
                }
            }
            if fallback != nil {
                let now = Date()
                if failedUpgrades.count >= 256 {
                    failedUpgrades = failedUpgrades.filter { $0.value > now }
                    if failedUpgrades.count >= 256, let oldest = failedUpgrades.min(by: { $0.value < $1.value }) {
                        failedUpgrades[oldest.key] = nil
                    }
                }
                failedUpgrades[key] = now.addingTimeInterval(60)
            }
            return fallback
        }
        flights[key, default: [:]][target] = task
        let data = await task.value
        flights[key]?[target] = nil
        if flights[key]?.isEmpty == true { flights[key] = nil }
        return data
    }
}
