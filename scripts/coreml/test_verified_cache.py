"""Run with python3 scripts/coreml/test_verified_cache.py. No network or ML runtime."""
import hashlib
import io
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import MagicMock, patch

import verified_download

# These helpers use only the standard library. Model code is never called.
with patch.dict(sys.modules, {"numpy": MagicMock(), "torch": MagicMock(), "torch.nn": MagicMock()}):
    import beat_this_common as common


class CacheTests(unittest.TestCase):
    def setUp(self):
        root = tempfile.TemporaryDirectory()
        self.addCleanup(root.cleanup)
        self.cache = Path(root.name)
        self.file = self.cache / "checkpoint"
        self.payload = b"fixture"
        self.digest = hashlib.sha256(self.payload).hexdigest()

    def download(self, body, status=200):
        response = io.BytesIO(body)
        response.status = status
        with patch.object(verified_download, "_open", return_value=response) as open_url:
            result = common.download_verified(
                "https://example.invalid/file", self.file, self.digest, len(self.payload)
            )
        self.assertEqual(result, self.file)
        return open_url

    def test_verified_replacement_then_cache_hit(self):
        self.file.write_bytes(b"earlier")
        self.download(self.payload).assert_called_once()
        self.download(b"").assert_not_called()
        self.assertEqual(self.file.read_bytes(), self.payload)

    def test_bad_download_preserves_existing_file(self):
        self.file.write_bytes(b"earlier")
        for body in (self.payload[:-1], self.payload + b"!", b"invalid"):
            with self.subTest(body=body), self.assertRaises(RuntimeError):
                self.download(body)
            self.assertEqual(self.file.read_bytes(), b"earlier")
            self.assertEqual(list(self.cache.iterdir()), [self.file])

    def test_partial_responses_never_commit_even_if_the_bytes_match(self):
        self.file.write_bytes(b"earlier")
        with self.assertRaisesRegex(RuntimeError, "complete"):
            self.download(self.payload, status=206)
        self.assertEqual(self.file.read_bytes(), b"earlier")

    def test_rejects_non_https_and_credentials_before_any_request(self):
        for url in ("http://example.invalid/path", "file:///model", "https://user@example.invalid/file"):
            with self.subTest(url=url), patch.object(verified_download, "_open") as network:
                with self.assertRaises(RuntimeError):
                    common.download_verified(url, self.file, self.digest, len(self.payload))
                network.assert_not_called()
                with self.assertRaises(RuntimeError):
                    verified_download._HTTPSOnly().redirect_request(None, None, 302, "", {}, url)

    def test_linked_cache_entries_cannot_redirect_a_write(self):
        original = self.cache / "original"
        original.write_bytes(b"earlier")
        try:
            self.file.symlink_to(original)
        except OSError as error:
            self.skipTest(f"cannot create fixture symlink: {error}")
        with self.assertRaises(RuntimeError):
            self.download(self.payload)
        self.assertTrue(self.file.is_symlink())
        self.assertEqual(original.read_bytes(), b"earlier")

    def test_same_directory_temp_names_do_not_conflict(self):
        sentinel = self.file.with_suffix(".tmp")
        sentinel.write_bytes(b"keep")
        self.download(self.payload)
        self.assertEqual(sentinel.read_bytes(), b"keep")
        self.assertEqual(self.file.read_bytes(), self.payload)

    def test_developer_graph_hashes_match_the_app_manifest(self):
        import re
        repo = Path(__file__).resolve().parents[2]
        app = (repo / "AppleApp/Sources/PlaybackSession/AutomixModelStore.swift").read_text(encoding="utf8")
        script = (repo / "scripts/fetch-automix-models.sh").read_text(encoding="utf8")
        for key, filename in (("BEAT", "beat_this.onnx"), ("VOCALS", "vocals_umxhq_int8.onnx")):
            spec = app.split(f'fileName: "{filename}"', 1)[1].split("url: URL(string:", 1)
            self.assertTrue(spec[1].lstrip().startswith('"' + re.search(key + r'_URL="([^"]+)"', script).group(1) + '"'))
            self.assertIn(re.search(key + r'_SHA="([^"]+)"', script).group(1), spec[0])
            self.assertIn("byteCount: " + re.search(key + r'_BYTES=(\d+)', script).group(1), spec[0].replace("_", ""))

    def test_non_checkout_is_never_removed(self):
        path = self.cache / "beat_this-src"
        path.mkdir()
        (path / "keep").write_bytes(b"original")
        with self.assertRaises(RuntimeError):
            common.ensure_source(self.cache)
        self.assertEqual((path / "keep").read_bytes(), b"original")

    def test_model_loader_reads_only_a_verified_snapshot(self):
        def load(snapshot):
            self.file.write_bytes(b"changed")
            self.assertEqual(snapshot.read(), self.payload)
            self.assertEqual(snapshot.seek(0), 0)
            return MagicMock()

        with patch.object(common, "CHECKPOINT_SHA256", self.digest), \
                patch.object(common, "CHECKPOINT_SIZE", len(self.payload)), \
                patch.object(common, "patch_rotary"), \
                patch.object(common, "import_beat_this", return_value=MagicMock(side_effect=load)) as get:
            self.file.write_bytes(self.payload)
            checkpoint = common.ensure_checkpoint(self.cache, self.file)
            common.load_patched_model(checkpoint, self.cache)
            with self.assertRaisesRegex(RuntimeError, "changed"):
                common.load_patched_model(checkpoint, self.cache)
            self.file.unlink()
            with self.assertRaises(FileNotFoundError):
                common.load_patched_model(checkpoint, self.cache)
            get.return_value.assert_called_once()

    def test_pinned_source_and_local_edits(self):
        source = self.cache / "fixture"
        source.mkdir()

        def git(*args):
            return subprocess.check_output(["git", "-C", str(source), *args], text=True).strip()

        git("init", "-q")
        (source / "model.py").write_text("# fixture")
        git("add", "model.py")
        git("-c", "user.name=Test", "-c", "user.email=test@example.invalid",
            "-c", "commit.gpgsign=false", "-c", "core.hooksPath=/dev/null",
            "commit", "-q", "-m", "fixture")
        with patch.object(common, "SOURCE_REPO", str(source)), \
                patch.object(common, "SOURCE_COMMIT", git("rev-parse", "HEAD")):
            checkout = common.ensure_source(self.cache)
            self.assertEqual(common.ensure_source(self.cache), checkout)
            with patch.object(common, "SOURCE_COMMIT", "0" * 40), self.assertRaises(RuntimeError):
                common.ensure_source(self.cache)
            for name in ("new.py", "model.py"):
                path = checkout / name
                path.write_text("# local change")
                with self.assertRaises(RuntimeError):
                    common.ensure_source(self.cache)
                self.assertEqual(path.read_text(), "# local change")
                path.unlink()


if __name__ == "__main__":
    unittest.main()
