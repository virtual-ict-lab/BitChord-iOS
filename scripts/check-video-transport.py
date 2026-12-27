#!/usr/bin/env python3
"""Exercise the production media transport with two loopback origins, no media or SDK needed."""
from contextlib import ExitStack
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
import subprocess
import tempfile
import threading
import time


class Fixture(BaseHTTPRequestHandler):
    def do_GET(self):
        if self.headers.get("Cookie") or self.headers.get("Accept-Encoding") != "identity":
            self.send_error(400)
            return
        if self.path in ("/same", "/other"):
            port = self.server.server_port if self.path == "/same" else other.server_port
            self.send_response(302)
            self.send_header("Location", f"http://127.0.0.1:{port}/ok")
            self.send_header("Content-Length", "0")
            self.end_headers()
            return
        if self.path == "/slow":
            time.sleep(2)
        data = bytes([1, 2, 3, 4] if self.path in ("/long", "/unknown-length") else [1, 2, 3])
        self.send_response(206 if self.path == "/range-long" else 200)
        if self.path == "/range-long":
            self.send_header("Content-Range", "bytes 0-2/3")
        elif self.path != "/unknown-length":
            self.send_header("Content-Length", str(len(data)))
        self.send_header("Set-Cookie", "fixture=sent; Path=/")
        self.end_headers()
        try:
            self.wfile.write(data)
        except (BrokenPipeError, ConnectionResetError):
            pass

    def log_message(self, *args):
        pass


root = Path(__file__).resolve().parents[1]
with tempfile.TemporaryDirectory(prefix="video-transport-") as work, ExitStack() as stack:
    binary = Path(work) / "verify"
    subprocess.run(["swiftc", "-swift-version", "5", "-parse-as-library", "-o", str(binary),
                    str(root / "AppleApp/Sources/PlaybackSession/VideoRangeDelivery.swift"),
                    str(root / "scripts/video-transport-verify/main.swift")], check=True)
    first, other = [stack.enter_context(ThreadingHTTPServer(("127.0.0.1", 0), Fixture)) for _ in range(2)]
    for server in (first, other):
        threading.Thread(target=server.serve_forever, daemon=True).start()
        stack.callback(server.shutdown)
    subprocess.run([str(binary), str(first.server_port)], check=True, timeout=45)
