#!/usr/bin/env python3
"""Exercise the production PartySync binding with deterministic socket and player stubs."""
from pathlib import Path
import subprocess
import tempfile

root = Path(__file__).resolve().parents[1]
source = root / "AppleApp/Sources/PlaybackSession"
fixtures = root / "scripts/party-playback-verify"

with tempfile.TemporaryDirectory(prefix="bitchord-party-") as directory:
    scratch = Path(directory)
    binding = scratch / "PartySync.swift"
    binding.write_text((source / binding.name).read_text(encoding="utf-8").replace(
        "import BitChordShared\n", ""
    ), encoding="utf-8")
    preferences = (source / "PlaybackController+Preferences.swift").read_text(encoding="utf-8")
    timing_start = preferences.index("enum PartyPlaybackTiming {")
    timing_end = preferences.index("\n}", timing_start) + 2
    timing = scratch / "Timing.swift"
    apply_start = preferences.index("    func applyPartyTiming()")
    apply_end = preferences.index("    /// Inference threads", apply_start)
    timing.write_text(
        "import Foundation\n" + preferences[timing_start:timing_end] +
        "\nextension PlaybackController {\n" + preferences[apply_start:apply_end] + "}\n",
        encoding="utf-8",
    )
    socket = (source / "PartySocket.swift").read_text(encoding="utf-8")
    watchdog = scratch / "Watchdog.swift"
    watchdog_start = socket.index("final class PartySocketActivity")
    watchdog_end = socket.index("\n}", watchdog_start) + 2
    watchdog.write_text("import Foundation\n" + socket[watchdog_start:watchdog_end], encoding="utf-8")
    transport = (source / "PlaybackController+Transport.swift").read_text(encoding="utf-8")
    cancel_start = transport.index("    func cancelPendingPartyLoad(")
    cancel_end = transport.index("    func pausePlayback(", cancel_start)
    cancellation = scratch / "Cancellation.swift"
    cancellation.write_text(
        "extension PlaybackController {\n" + transport[cancel_start:cancel_end] + "}\n", encoding="utf-8"
    )
    binary = scratch / "checks"
    subprocess.run([
        "swiftc", "-swift-version", "5", "-parse-as-library", str(binding), str(timing), str(watchdog), str(cancellation),
        str(source / "PlaybackLoadBackgroundTime.swift"),
        str(fixtures / "Stubs.swift"), str(fixtures / "Checks.swift"), "-o", str(binary),
    ], check=True)
    subprocess.run([str(binary)], check=True)
