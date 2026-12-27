#!/usr/bin/env python3
"""Verify the production backup entry and listening store using isolated data and a settings bridge double."""
from pathlib import Path
import os
import subprocess
import tempfile

repo = Path(__file__).resolve().parents[1]
with tempfile.TemporaryDirectory(prefix="bitchord-backup-check-") as directory:
    temp = Path(directory)
    backup = (repo / "AppleApp/Sources/UI/Settings/SettingsBackup.swift").read_text()
    (temp / "SettingsBackup.swift").write_text("import Foundation\nimport CoreFoundation\n" + backup[backup.index("@MainActor\nenum BitChordBackup"):])
    store = (repo / "AppleApp/Sources/PlaybackSession/ListeningStore.swift").read_text()
    (temp / "ListeningStore.swift").write_text(store.replace("import BitChordShared", ""))
    binary = temp / "checks"
    subprocess.run(["swiftc", "-D", "DEBUG", "-swift-version", "5", "-parse-as-library", "-o", str(binary),
                    str(temp/"SettingsBackup.swift"), str(temp/"ListeningStore.swift"),
                    str(repo/"AppleApp/Sources/UI/Library/PlaylistFileReader.swift"),
                    str(repo/"scripts/backup-import-verify/Checks.swift")], check=True)
    subprocess.run([str(binary)], check=True, timeout=15,
                   env=dict(os.environ, HOME=directory, CFFIXED_USER_HOME=directory, XDG_CONFIG_HOME=directory))
