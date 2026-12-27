#!/usr/bin/env python3
"""Run the controller's offline recovery and transport decisions without Apple audio hardware."""
from pathlib import Path
import subprocess
import tempfile


root = Path(__file__).resolve().parents[1]
source = root / "AppleApp/Sources/PlaybackSession"


def between(file, start, end):
    text = (source / file).read_text(encoding="utf-8")
    first = text.index(start)
    return text[first:text.index(end, first)]


with tempfile.TemporaryDirectory(prefix="bitchord-deferred-") as tmp:
    scratch = Path(tmp)
    controller = "PlaybackController.swift"
    transport = "PlaybackController+Transport.swift"
    events = "PlaybackController+EngineEvents.swift"
    results = "PlaybackController+LoadResults.swift"
    recovery = (source / "PlaybackController+StreamRecovery.swift").read_text(encoding="utf-8")
    swift = scratch / "Production.swift"
    swift.write_text(recovery.replace("import BitChordShared\n", "") + "\nextension PlaybackController {\n" +
        between(controller, "    var canResumePartyTrack:", "    /// How deep") +
        between(transport, "    func togglePlayPause()", "        if current == nil") +
        "        ordinaryPlayAttempts += 1\n    }\n" +
        between(transport, "    func pausePlayback(", "    func deactivateAudioSessionIfIdle()") +
        between(transport, "    func seek(to ", "    func removeFromQueue(") +
        between(results, "    func finishLoadedTransport(", "    /// Legacy cached WebM") +
        between(events, "    func pauseAtSleepBoundary(", "    func finishNaturalRun()") +
        between(events, "    func handleTrackEnded(", "        if reason == .error") +
        "        acceptedEndEvents += 1\n    }\n}\n", encoding="utf-8")
    binary = scratch / "checks"
    subprocess.run(["swiftc", "-swift-version", "5", "-parse-as-library", str(swift),
                    str(source / "QueueEntry.swift"),
                    str(source / "PlaybackRecoveryPolicy.swift"),
                    str(root / "scripts/stream-recovery-verify/DeferredChecks.swift"), "-o", str(binary)], check=True)
    subprocess.run([str(binary)], check=True)
