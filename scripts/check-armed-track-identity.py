#!/usr/bin/env python3
"""Source wiring regressions; Swift behavior tests run in check-playback-policies.sh."""
from pathlib import Path
import unittest

ROOT = Path(__file__).resolve().parents[1]
SESSION = ROOT / "AppleApp/Sources/PlaybackSession"

def source(name):
    return (SESSION / name).read_text(encoding="utf-8")

class ArmedTrackIdentityWiring(unittest.TestCase):
    def test_skip_checks_queue_identity_before_and_after_engine_promotion(self):
        body = source("PlaybackController+Transport.swift").split("func trySkipToArmed", 1)[1].split("func previous", 1)[0]
        self.assertEqual(body.count("PlaybackEngineEventPolicy.matchesEntry("), 2)
        self.assertIn("source: queued.source, entryID: entry.id", body)
        self.assertIn("source: info.source, entryID: entry.id", body)
        self.assertNotIn("queued.title ==", body)
        self.assertNotIn("info.title ==", body)

    def test_each_preparation_path_records_the_queue_id(self):
        loads = source("PlaybackController+LoadResults.swift")
        self.assertIn("sourceEntryIDsByPath = [repeated.source: entry.id]", loads)
        self.assertIn("sourceEntryIDsByPath = [outcome.source.source: nextId]", loads)
        upgrade = source("PlaybackController+QualityUpgrade.swift")
        self.assertIn("sourceEntryIDsByPath[path] = mediaId", upgrade)

    def test_clearing_source_headers_also_clears_identities(self):
        for name in ["PlaybackController+Loading.swift", "PlaybackController+Queue.swift"]:
            text = source(name)
            self.assertEqual(text.count("sourceHeadersByPath.removeAll(keepingCapacity: true)"),
                             text.count("sourceEntryIDsByPath.removeAll(keepingCapacity: true)"), name)

    def test_handoff_does_not_match_display_metadata(self):
        body = source("PlaybackController+EngineEvents.swift").split("func handleHandoff", 1)[1].split("func handleTrackEnded", 1)[0]
        self.assertIn("PlaybackEngineEventPolicy.matchesEntry(", body)
        self.assertIn("loadedSourcePath == info.source", body)
        self.assertNotIn("info.title ==", body)

if __name__ == "__main__":
    unittest.main()
