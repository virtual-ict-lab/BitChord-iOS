#!/usr/bin/env python3
"""Exercise the Swift Friends store against the real HTTP service on loopback."""
import importlib.util
from pathlib import Path
import subprocess
import tempfile
import threading

root = Path(__file__).resolve().parents[1]
session = root / "AppleApp/Sources/PlaybackSession"
spec = importlib.util.spec_from_file_location("friends_server", root / "services/friends/server.py")
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)
with tempfile.TemporaryDirectory(prefix="bitchord-friends-client-") as tmp:
    work = Path(tmp)
    # Keep the test service clock fixed. This gives the client exactly one
    # second of visibility per read, even across a wall-clock second boundary.
    module.PRESENCE_TTL = module.INVITE_TTL = 1
    app = module.Store(str(work / "social.sqlite"), clock=lambda: 1_900_000_000)
    server = module.Server(("127.0.0.1", 0), app)
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    try:
        binary = work / "verify"
        subprocess.run(["swiftc", "-swift-version", "5", "-parse-as-library", str(session / "QueueEntry.swift"),
                        str(session / "FriendsAPI.swift"), str(session / "FriendsStore.swift"),
                        str(root / "scripts/friends-client-verify/Checks.swift"), "-o", str(binary)], check=True)
        subprocess.run([str(binary), str(server.server_address[1])], check=True, timeout=90)
    finally:
        server.shutdown()
        server.server_close()
        thread.join()
