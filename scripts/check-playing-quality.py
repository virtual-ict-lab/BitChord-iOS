#!/usr/bin/env python3
"""Verify source-bound player quality and the actual status caption without an Apple SDK."""
from pathlib import Path
import subprocess
import tempfile

root = Path(__file__).resolve().parents[1]
playback = root / "AppleApp/Sources/PlaybackSession"
with tempfile.TemporaryDirectory(prefix="bitchord-playing-quality-") as temp:
    work = Path(temp)
    def method(path, signature):
        text = path.read_text(encoding="utf-8")
        first = text.index(signature)
        return text[first:text.index("\n    }", text.index("{", first)) + 6]

    player = "\n".join([method(playback / "PlaybackController.swift", "    var currentSourceQuality:"),
                        method(playback / "PlaybackController+LoadResults.swift", "    func adoptSourceQuality(")])
    caption = method(root / "AppleApp/Sources/UI/NowPlaying/NowPlayingView.swift", "    var songStatusLine:")
    (work / "Production.swift").write_text("import Foundation\nextension Player {\n" + player + "\n}\nextension Layout {\n" + caption + "\n}", encoding="utf-8")
    binary = work / "checks"
    subprocess.run(["swiftc", str(playback / "PlayingSourceQuality.swift"), str(work / "Production.swift"),
                    str(root / "scripts/playing-quality-verify/main.swift"), "-o", str(binary)], check=True)
    subprocess.run([str(binary)], check=True)
