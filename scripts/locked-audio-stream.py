"""Serve only the simulator's generated WAV, throttled so playback outlasts its buffer."""
import re
import os
import sys
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from socketserver import TCPServer

track, port_file = map(Path, sys.argv[1:])


class LoopbackServer(ThreadingHTTPServer):
    def server_bind(self):
        # Avoid HTTPServer's synchronous reverse DNS lookup on hosted runners.
        TCPServer.server_bind(self)
        self.server_name, self.server_port = self.server_address


class TrackHandler(BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path == "/ready":
            self.send_response(204)
            self.end_headers()
            return
        if self.path != "/track.wav" or not track.is_file():
            return self.send_error(404)
        size = track.stat().st_size
        start, end = 0, size - 1
        requested = self.headers.get("Range")
        if requested:
            match = re.fullmatch(r"bytes=(\d+)-(\d*)", requested)
            if not match:
                return self.send_error(416)
            start = int(match[1])
            end = min(end, int(match[2])) if match[2] else end
            if start > end:
                return self.send_error(416)
        self.send_response(206 if requested else 200)
        self.send_header("Content-Type", "audio/wav")
        self.send_header("Content-Length", str(end - start + 1))
        self.send_header("Accept-Ranges", "bytes")
        if requested:
            self.send_header("Content-Range", f"bytes {start}-{end}/{size}")
        self.end_headers()
        print(f"Sending bytes {start}-{end} of {size} at {time.time():.1f}", flush=True)
        with track.open("rb") as audio:
            audio.seek(start)
            left = end - start + 1
            started = time.monotonic()
            while left:
                chunk = audio.read(min(65536, left))
                if not chunk:
                    return
                try:
                    self.wfile.write(chunk)
                except (BrokenPipeError, ConnectionResetError):
                    return
                left -= len(chunk)
                sent = end - start + 1 - left
                if os.environ.get("CHECK_SLOW_STREAM") == "true":
                    time.sleep(len(chunk) / 550000)
                else:
                    time.sleep(max(0, started + sent / 800000 - time.monotonic()))


with LoopbackServer(("127.0.0.1", 0), TrackHandler) as server:
    port_file.write_text(str(server.server_port))
    server.serve_forever()
