import hashlib
from pathlib import Path
import plistlib
import tempfile
import unittest
from unittest.mock import patch
from zipfile import ZipFile

import ios_release as release


class ReleaseTests(unittest.TestCase):
    def test_links(self):
        original = Path("README.md").read_text(encoding="utf-8")
        result = release.readme(original, "2.1.0", 777)
        self.assertEqual(result.count("BitChord-2.1.0-build777-ios-unsigned.ipa"), 5)
        self.assertEqual(result.count("v2.1.0-build777/SHA256.txt"), 3)
        self.assertEqual(result.count("releases/tag/v2.1.0-build777"), 2)
        self.assertIn("version 2.1.0 (Build 777)", result)
        self.assertIn("bagumamartin/BitChord/releases/latest", result)
        self.assertEqual(release.readme(result, "2.1.0", 777), result)
        with self.assertRaises(ValueError):
            release.readme(original.replace(".ipa)", ".broken)", 1), "2.1.0", 777)

    def test_publish_and_retry(self):
        sha = "a" * 40
        with tempfile.TemporaryDirectory() as tmp:
            files = [Path(tmp) / n for n in ("app.ipa", "SHA256.txt", "SOURCE_COMMIT.txt")]
            for path in files:
                path.write_bytes(b"fixture")
            releases = []
            uploads = []
            def api(path, *args):
                if path.startswith("releases?"):
                    return releases
                if path == "releases":
                    self.assertIn("draft=true", args)
                    releases.append(dict(id=99, tag_name="v1.2.3-build41", draft=True,
                                         target_commitish=sha, prerelease=False, assets=[], html_url="test"))
                elif path.startswith("git/ref/"):
                    return {"object": {"sha": sha}}
                elif args:
                    self.assertEqual(len(uploads), 3)
                    self.assertIn("draft=false", args)
                    releases[0]["draft"] = False
                return releases[0]

            def run(*args):
                if args[0] == "git":
                    return ""
                self.assertEqual(args[:3], ("gh", "release", "upload"))
                path = Path(args[4])
                uploads.append(path)
                releases[0]["assets"].append({"name": path.name, "digest": "sha256:" + release.digest(path)})

            with patch.object(release, "api", api), patch.object(release, "run", run), \
                    patch.dict(release.os.environ, GITHUB_RUN_ID="123"):
                release.publish(files, "1.2.3", 41, sha)
                self.assertFalse(releases[0]["draft"])
                release.publish(files, "1.2.3", 41, sha)
                self.assertEqual(uploads, files)
                with self.assertRaises(ValueError):
                    release.publish(files, "1.2.3", 41, "b" * 40)
                files[0].write_bytes(b"changed")
                with self.assertRaises(ValueError):
                    release.publish(files, "1.2.3", 41, sha)
                self.assertEqual(uploads, files)

    def test_increment(self):
        source = '    MARKETING_VERSION: "1.2.3"\n    CURRENT_PROJECT_VERSION: "41"\n'
        self.assertEqual(release.project(source), ("1.2.3", 41))
        self.assertEqual(release.project(release.bump(source, 41)), ("1.2.3", 42))
        with self.assertRaises(ValueError):
            release.bump(source, 40)

    def test_verify(self):
        with tempfile.TemporaryDirectory() as tmp:
            folder = Path(tmp)
            ipa = folder / "BitChord-1.2.3-build41-ios-unsigned.ipa"
            sha = "a" * 40
            (folder / "SOURCE_COMMIT.txt").write_text(sha)
            def make(build="41", endpoint=""):
                with ZipFile(ipa, "w") as z:
                    for path in release.PLISTS:
                        z.writestr(path, plistlib.dumps(dict(CFBundleVersion=build,
                            CFBundleShortVersionString="1.2.3", BitChordRevision=sha[:12],
                            BitChordFriendsServiceURL=endpoint)))
                digest = hashlib.sha256(ipa.read_bytes()).hexdigest()
                (folder / "SHA256.txt").write_text(f"{digest}  {ipa.name}\n")
            make()
            release.verify(folder, "1.2.3", 41, sha)
            for args in [("40", ""), ("41", "https://example.org")]:
                make(*args)
                with self.assertRaises(ValueError):
                    release.verify(folder, "1.2.3", 41, sha)
            make()
            with self.assertRaises(ValueError):
                release.verify(folder, "1.2.3", 41, "b" * 40)
            (folder / "SHA256.txt").write_text("bad")
            with self.assertRaises(ValueError):
                release.verify(folder, "1.2.3", 41, sha)


if __name__ == "__main__":
    unittest.main()
