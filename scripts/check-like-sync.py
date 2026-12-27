#!/usr/bin/env python3
"""Run the production rating store with isolated preferences and controlled network replies."""
from pathlib import Path
import os
import subprocess
import tempfile
import uuid


root = Path(__file__).resolve().parents[1]
with tempfile.TemporaryDirectory(prefix="bitchord-like-sync-") as temp:
    binary = Path(temp) / "checks"
    subprocess.run(["swiftc", "-swift-version", "5", "-parse-as-library",
                    str(root / "AppleApp/Sources/App/LikeStore.swift"),
                    str(root / "scripts/like-sync-verify/Checks.swift"),
                    "-o", str(binary)], check=True)
    env = dict(os.environ, HOME=temp, CFFIXED_USER_HOME=temp, XDG_CONFIG_HOME=temp)
    suite = "BitChord.LikeSync.Relaunch." + uuid.uuid4().hex
    for arguments in (["seed", suite], ["restore", suite], []):
        subprocess.run([str(binary), *arguments], check=True, timeout=35, env=env)

    playback = root / "AppleApp/Sources/PlaybackSession"
    subprocess.run(["swiftc", "-swift-version", "5", "-parse-as-library",
                    str(playback / "QueueEntry.swift"), str(playback / "CurrentRatingRefresh.swift"),
                    str(root / "scripts/like-sync-verify/PlaybackChecks.swift"), "-o", str(binary)], check=True)
    subprocess.run([str(binary)], check=True, timeout=10, env=env)
