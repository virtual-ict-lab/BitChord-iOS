#if os(iOS)
import UIKit
#endif

/// Keeps a single, finite load alive across the gap between audio outputs.
/// UIKit can expire an earlier request after a newer selection has started.
@MainActor
final class PlaybackLoadBackgroundTime {
    private let acquire: (@escaping () -> Void) -> (() -> Void)?
    private var release: (() -> Void)?
    private var request: UInt64 = 0

    init(_ acquire: @escaping (@escaping () -> Void) -> (() -> Void)?) {
        self.acquire = acquire
    }

    func begin() {
        // Acquire the replacement before returning the last grant.
        let previous = release
        request &+= 1
        let current = request
        release = acquire { [weak self] in
            guard let self, self.request == current else { return }
            self.end()
        }
        previous?()
    }

    func end() {
        let completion = release
        release = nil
        completion?()
    }

    static func forApplication() -> PlaybackLoadBackgroundTime {
        #if os(iOS)
        PlaybackLoadBackgroundTime { expired in
            let app = UIApplication.shared
            let token = app.beginBackgroundTask(withName: "Prepare playback") {
                expired()
                PlaybackDebugLog.shared.record("background time for playback preparation expired")
            }
            guard token != .invalid else {
                PlaybackDebugLog.shared.record("background time for playback preparation unavailable")
                return nil
            }
            return { app.endBackgroundTask(token) }
        }
        #else
        PlaybackLoadBackgroundTime { _ in nil }
        #endif
    }
}
