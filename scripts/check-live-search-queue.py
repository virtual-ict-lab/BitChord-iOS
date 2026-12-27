#!/usr/bin/env python3
"""Exercise search URL preparation and queue operations without network or audio hardware."""
from pathlib import Path
import subprocess
import tempfile

root = Path(__file__).resolve().parents[1]
src = root / "AppleApp/Sources/PlaybackSession"
queue = (src / "PlaybackController+Queue.swift").read_text(encoding="utf-8")
commands = (src / "PlaybackController+Commands.swift").read_text(encoding="utf-8")
engine = (src / "PlaybackController+EngineEvents.swift").read_text(encoding="utf-8")
loading = (src / "PlaybackController+Loading.swift").read_text(encoding="utf-8")
resolution = (src / "PlaybackController+SourceResolution.swift").read_text(encoding="utf-8")
search = (src.parent / "App/InnertubeSearch.swift").read_text(encoding="utf-8")

def section(text, start, end):
    return text[text.index(start):text.index(end, text.index(start))]

with tempfile.TemporaryDirectory(prefix="bitchord-live-queue-") as temp:
    work = Path(temp)
    # Keep actual selection/party ownership. Substitute the engine load only.
    methods = section(queue, "    func play(\n", "        let useShuffle = shuffleRequested") + """
        queue = entries.enumerated().map { i, item in var value = item; value.contextOrder = i; return value }
        playingIndex = index; playbackContextID = contextID; state = .playing
    }
"""
    methods += section(queue, "    func playLiveSearch(", "    func isPlaybackContextActive(")
    methods += section(queue, "    var autoplaySectionStart:", '    /// Upstream `addToQueue`')
    methods += section(queue, "    func addToQueue(_ entry:", "    func withLocalIntentSuppressed")
    methods += section(queue, "    func playNext(_ entry:", '    /// Upstream `playRadio`')
    methods += section(commands, "    func clearUpcoming()", "    func toggleAutoplay()")
    methods += section(engine, "    func finishNaturalRun()", '    /// A "natural end"')
    # Include the synchronous production entry, before any asynchronous engine work.
    methods += section(loading, "    func loadCurrent(", "        startEngineIfNeeded()") + """
        playingIndex = index; state = .buffering
        if automatic { automaticLoads.append(queue[index].id) }
        if !holdEngineLoad { state = .playing }
    }
"""
    methods += section(resolution, "    func warmSearchResults(", "\n    }") + "\n    }\n"
    hit = section(search, "struct SearchHitDTO:", "/// One page of a search")
    (work / "Methods.swift").write_text("import Foundation\n" + hit + "extension PlaybackController {\n" + methods + "\n}", encoding="utf-8")
    binary = work / "tests"
    subprocess.run(["swiftc", str(src / "QueueEntry.swift"), str(src / "PlaybackQueuePolicy.swift"), str(src / "PlaybackEngineEventPolicy.swift"), str(src / "PlaybackRecoveryPolicy.swift"),
                    str(work / "Methods.swift"), str(root / "scripts/live-search-queue-verify/main.swift"),
                    "-o", str(binary)], check=True)
    subprocess.run([str(binary)], check=True, timeout=15)
