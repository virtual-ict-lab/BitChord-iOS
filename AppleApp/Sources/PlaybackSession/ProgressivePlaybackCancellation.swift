import Foundation

enum ProgressivePlaybackCancellation {
    static func shouldBypassSynchronousPromotion(source: String?, currentID: String?, selectedID: String) -> Bool {
        guard let currentID, currentID != selectedID,
              let source, source.hasPrefix("/") else { return false }
        return FileManager.default.fileExists(atPath: source + ".grow")
            && !FileManager.default.fileExists(atPath: source + ".complete")
    }

    static func cancelSuperseded(source: String?, currentID: String?, selectedID: String) {
        guard let currentID, currentID != selectedID, let source,
              source.hasPrefix("/") else { return }
        guard shouldBypassSynchronousPromotion(source: source, currentID: currentID, selectedID: selectedID) else { return }
        // Stop is consumed by the same mixer thread that may be blocked in
        // GrowingFile.wait_for_len. Wake that reader before enqueueing Stop.
        // Keep the bytes/download intact; caches already reject this marker.
        try? Data().write(to: URL(fileURLWithPath: source + ".playback-cancelled"), options: .atomic)
    }
}
