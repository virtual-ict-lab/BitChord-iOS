#!/usr/bin/env python3
"""Exercise real WebDavStore state transitions with delayed Kotlin bridge responses."""
from pathlib import Path
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import subprocess
import sys
import tempfile
import threading
from urllib.parse import unquote

repo = Path(__file__).resolve().parents[1]
with tempfile.TemporaryDirectory(prefix="bitchord-webdav-order-") as directory:
    temp = Path(directory)
    store = repo / "AppleApp/Sources/UI/WebDavStore.swift"
    source = store.read_text(encoding="utf-8").replace("import SwiftUI", "").replace("import BitChordShared",
        "#if canImport(FoundationNetworking)\nimport FoundationNetworking\n#endif")
    library = store.with_name("WebDavLibraryView.swift").read_text(encoding="utf-8")
    source += "\n" + library[library.index("struct WebDavConflict:"):library.index("struct WebDavConflictAlert:")]
    (temp / store.name).write_text(source, encoding="utf-8")
    subprocess.run(["swiftc", "-swift-version", "5", "-parse-as-library", "-o", str(temp/"checks"),
                    str(temp / store.name), str(repo / "scripts/webdav-verify/RequestEvidence.swift"),
                    str(repo / "scripts/webdav-verify/OrderingChecks.swift")], check=True)
    if sys.argv[1:] == ["--conflicts-only"]:
        subprocess.run([str(temp/"checks"), "--conflicts-only"], check=True, timeout=15)
        sys.exit(0)
    received = threading.Event()
    release = threading.Event()
    status_read = threading.Event()
    accepted_before_body = threading.Event()
    uploads = []

    class Share(BaseHTTPRequestHandler):
        def log_message(self, *_):
            pass

        def do_PUT(self):
            self.rfile.read(int(self.headers["Content-Length"]))
            uploads.append(unquote(self.path))
            if self.path == "/retry/clip.mp3":
                self.send_response(412)
                self.end_headers()
                return
            if self.path.startswith("/retry/"):
                self.send_response(201)
                self.send_header("Content-Length", "5")
                self.end_headers()
                if status_read.wait(5):
                    accepted_before_body.set()
                else:
                    self.wfile.write(b"saved")
                return
            if self.path == "/redirect/clip.mp3":
                self.send_response(307)
                self.send_header("Location", "/unexpected/clip.mp3")
                self.end_headers()
                return
            received.set()
            release.wait(5)
            self.send_response(412 if self.path.startswith("/old/") else 201)
            self.end_headers()

        def do_GET(self):
            if self.path == "/received":
                received.wait(5)
            elif self.path == "/release":
                release.set()
            elif self.path == "/status-read":
                status_read.set()
            self.send_response(200)
            self.end_headers()

    with ThreadingHTTPServer(("127.0.0.1", 0), Share) as server:
        threading.Thread(target=server.serve_forever, daemon=True).start()
        try:
            subprocess.run([str(temp/"checks"), f"http://127.0.0.1:{server.server_port}"],
                           check=True, timeout=15)
            assert uploads == [
                "/old/clip.mp3", "/redirect/clip.mp3", "/retry/clip.mp3", "/retry/clip (1).mp3", "/refresh/clip.mp3"
            ], uploads
            assert accepted_before_body.wait(1), "An upload waited for a response body it never uses"
            print("PASS upload status is available before the server sends the body")
            print("PASS localhost received only the original upload despite its delayed conflict")
            print("PASS redirects cannot forward an upload to a different target")
        finally:
            release.set()
            status_read.set()
            server.shutdown()
