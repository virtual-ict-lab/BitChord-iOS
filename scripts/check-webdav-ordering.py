#!/usr/bin/env python3
"""Exercise real WebDavStore state transitions with delayed Kotlin bridge responses."""
from pathlib import Path
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import subprocess
import tempfile
import threading

repo = Path(__file__).resolve().parents[1]
with tempfile.TemporaryDirectory(prefix="bitchord-webdav-order-") as directory:
    temp = Path(directory)
    store = repo / "AppleApp/Sources/UI/WebDavStore.swift"
    source = store.read_text().replace("import SwiftUI", "").replace("import BitChordShared",
        "#if canImport(FoundationNetworking)\nimport FoundationNetworking\n#endif")
    (temp / store.name).write_text(source)
    subprocess.run(["swiftc", "-swift-version", "5", "-parse-as-library", "-o", str(temp/"checks"),
                    str(temp / store.name), str(repo / "scripts/webdav-verify/OrderingChecks.swift")], check=True)
    received = threading.Event()
    release = threading.Event()
    uploads = []

    class Share(BaseHTTPRequestHandler):
        def log_message(self, *_):
            pass

        def do_PUT(self):
            self.rfile.read(int(self.headers["Content-Length"]))
            uploads.append(self.path)
            received.set()
            release.wait(5)
            self.send_response(412 if self.path.startswith("/old/") else 201)
            self.end_headers()

        def do_GET(self):
            if self.path == "/received":
                received.wait(5)
            elif self.path == "/release":
                release.set()
            self.send_response(200)
            self.end_headers()

    with ThreadingHTTPServer(("127.0.0.1", 0), Share) as server:
        threading.Thread(target=server.serve_forever, daemon=True).start()
        try:
            subprocess.run([str(temp/"checks"), f"http://127.0.0.1:{server.server_port}"],
                           check=True, timeout=15)
            assert uploads == ["/old/clip.mp3"], uploads
            print("PASS localhost received only the original upload despite its delayed conflict")
        finally:
            release.set()
            server.shutdown()
