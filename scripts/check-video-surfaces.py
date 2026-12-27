#!/usr/bin/env python3
"""Run the real PiP and Canvas observer callbacks against in-memory UI events."""
from pathlib import Path
import subprocess
import tempfile

root = Path(__file__).resolve().parents[1]
ui = root / "AppleApp/Sources/UI"
video = (ui / "VideoSurface.swift").read_text()
canvas = (ui / "CanvasPlayer.swift").read_text()


def between(source, start, end):
    return source[source.index(start):source.index(end, source.index(start))]


with tempfile.TemporaryDirectory(prefix="bitchord-surface-check-") as directory:
    scratch = Path(directory)
    code = r'''import Foundation
import Observation

// Only the surface callbacks selected by check-video-surfaces.py run here.
// Set readiness explicitly so every ordering is deterministic.
private enum Event { case initial, new }
private final class ObservationToken {}
private final class MockPlayerItem {
    var presentationSize = CGSize.zero { didSet { updated?(self, ()) } }
    var isReadyForDisplay = false { didSet { updated?(self, ()) } }
    var isPictureInPicturePossible = false { didSet { updated?(self, ()) } }
    weak var delegate: VideoPlayback?
    private var updated: ((MockPlayerItem, Void) -> Void)?
    init() {}
    init?(playerLayer: AVPlayerLayer) {}
    static func isPictureInPictureSupported() -> Bool { true }
    func stopPictureInPicture() {}
    func observe<T>(_ key: KeyPath<MockPlayerItem, T>, options: [Event], changeHandler: @escaping (MockPlayerItem, Void) -> Void) -> ObservationToken {
        updated = changeHandler
        if options.contains(.initial) { changeHandler(self, ()) }
        return ObservationToken()
    }
}

private typealias AVPictureInPictureController = MockPlayerItem
private typealias AVPlayerLayer = MockPlayerItem
private typealias NSKeyValueObservation = ObservationToken

@MainActor @Observable private final class VideoPlayback {
    // PIP_PROPERTIES
    // PIP_REGISTRATION
    func didStopPictureInPicture() { pictureInPictureActive = false }
    var observedController: MockPlayerItem? { pictureInPictureController }
}

@MainActor private final class CanvasVideoView {
    private var readyObserver: ObservationToken?
    private var sizeObserver: ObservationToken?
    private var clipAspect: CGFloat = 0
    private var configuration: CanvasVideoView? { self }
    private var player: CanvasVideoView { self }
    let currentItem = MockPlayerItem()
    let playerLayer = AVPlayerLayer()
    var rendered = false
    private func onAspect(_ value: CGFloat) {}
    private func layoutVideo() {}
    private func revealIfReady() {
        if playerLayer.isReadyForDisplay, clipAspect > 0 { rendered = true }
    }
    func mount() {
        let item = currentItem
        // CANVAS_SIZE
        // CANVAS_DISPLAY
    }
}

private final class Flag: @unchecked Sendable { var changed = false }

@main struct SurfaceChecks {
    @MainActor static func waitFor(_ change: () -> Bool) async throws {
        for _ in 0..<200 where !change() { try await Task.sleep(for: .milliseconds(5)) }
    }
    @MainActor static func main() async throws {
        let video = VideoPlayback()
        let layer = AVPlayerLayer()
        let change = Flag()
        withObservationTracking { _ = video.canStartPictureInPicture } onChange: { change.changed = true }
        video.registerPictureInPictureLayer(layer)
        let first = video.observedController!
        first.isPictureInPicturePossible = true
        try await waitFor { change.changed && video.canStartPictureInPicture }
        precondition(change.changed && video.canStartPictureInPicture, "PiP button stayed disabled after preparation")
        first.isPictureInPicturePossible = false
        try await waitFor { !video.canStartPictureInPicture }
        precondition(!video.canStartPictureInPicture)
        first.isPictureInPicturePossible = true
        video.unregisterPictureInPictureLayer(layer)
        let replacement = AVPlayerLayer()
        video.registerPictureInPictureLayer(replacement)
        await Task { @MainActor in }.value
        precondition(!video.canStartPictureInPicture, "a detached layer re-enabled PiP")
        print("PASS PiP availability updates the view and ignores a detached layer")
        for sizeFirst in [false, true] {
            let canvas = CanvasVideoView()
            canvas.mount()
            let size = CGSize(width: 160, height: 90)
            if sizeFirst { canvas.currentItem.presentationSize = size }
            else { canvas.playerLayer.isReadyForDisplay = true }
            await Task { @MainActor in }.value
            precondition(!canvas.rendered)
            if sizeFirst { canvas.playerLayer.isReadyForDisplay = true }
            else { canvas.currentItem.presentationSize = size }
            try await waitFor { canvas.rendered }
            precondition(canvas.rendered, "Canvas never revealed its first frame")
        }
        print("PASS Canvas reveals the first frame in both notification orders")
    }
}
'''
    code = code.replace("// PIP_PROPERTIES", between(video, "@ObservationIgnored private var pictureInPictureController:", "private func say("))
    code = code.replace("// PIP_REGISTRATION", between(video, "var pictureInPictureSupported:", "func startPictureInPicture()"))
    code = code.replace("// CANVAS_SIZE", between(canvas, "sizeObserver = item.observe(", "statusObserver = item.observe("))
    code = code.replace("// CANVAS_DISPLAY", between(canvas, "readyObserver = playerLayer.observe(", "endObserver = NotificationCenter"))
    (scratch / "Test.swift").write_text(code)
    binary = scratch / "verify"
    subprocess.run(["swiftc", "-swift-version", "5", "-parse-as-library", "-module-cache-path", str(scratch / "modules"),
                    str(scratch / "Test.swift"), "-o", str(binary)], check=True)
    subprocess.run([str(binary)], check=True, timeout=15)
