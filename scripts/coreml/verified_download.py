"""Bounded, verified cache writes for the ONNX and Core ML development tools."""
from __future__ import annotations

import hashlib
import os
from pathlib import Path
import sys
import tempfile
import time
import urllib.error
import urllib.parse
import urllib.request


def sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    with open(path, "rb") as handle:
        for block in iter(lambda: handle.read(1 << 20), b""):
            digest.update(block)
    return digest.hexdigest()


def _https(url: str) -> None:
    parsed = urllib.parse.urlsplit(url)
    if parsed.scheme != "https" or not parsed.hostname or parsed.username is not None:
        raise RuntimeError("expected an HTTPS model URL without credentials")


class _HTTPSOnly(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        _https(newurl)
        return super().redirect_request(req, fp, code, msg, headers, newurl)


def _open(url: str):
    return urllib.request.build_opener(_HTTPSOnly()).open(url, timeout=120)


def _check_target(destination: Path) -> None:
    if destination.is_symlink() or (destination.exists() and not destination.is_file()):
        raise RuntimeError("expected a regular model cache file")


def download_verified(url: str, destination: Path, sha256: str, size: int) -> Path:
    """Publish only a complete response matching the pinned size and digest."""
    _https(url)
    destination = Path(destination)
    if size <= 0 or destination.parent.is_symlink():
        raise RuntimeError("invalid model size or cache directory")
    _check_target(destination)
    if destination.exists() and destination.stat().st_size == size and sha256_file(destination) == sha256:
        return destination
    destination.parent.mkdir(parents=True, exist_ok=True)
    print(f"downloading {destination.name}", flush=True)
    # Concurrent runs use independent files on the destination filesystem.
    with tempfile.TemporaryDirectory(dir=destination.parent) as scratch:
        partial = Path(scratch) / "model"
        remaining = size
        with _open(url) as response, partial.open("xb") as out:
            if response.status != 200:
                raise RuntimeError("expected a complete model response")
            while block := response.read(min(1 << 20, remaining + 1)):
                if len(block) > remaining:
                    raise RuntimeError("model exceeds the pinned size")
                out.write(block)
                remaining -= len(block)
        if remaining or sha256_file(partial) != sha256:
            raise RuntimeError("model does not match the pinned size and SHA-256")
        _check_target(destination)
        os.replace(partial, destination)
    return destination


if __name__ == "__main__":
    url, path, digest, count = sys.argv[1:]
    for attempt in range(4):
        try:
            verified = download_verified(url, Path(path), digest, int(count))
            print(f"verified {verified.name}")
            break
        except (urllib.error.URLError, TimeoutError) as error:
            if attempt == 3 or isinstance(error, urllib.error.HTTPError) and error.code < 500 and error.code != 429:
                raise SystemExit(f"model download failed: {type(error).__name__}") from None
            time.sleep(2 ** attempt)
