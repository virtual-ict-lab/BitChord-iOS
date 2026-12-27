import hashlib
import json
from pathlib import Path
import plistlib
import stat
import tempfile
import unittest
from unittest.mock import patch
from zipfile import ZipFile, ZipInfo

import ios_release as release


class ReleaseTests(unittest.TestCase):
    def make_archive(self, folder, sha, *, build="41", endpoint="", extra=None, widget_changes=None,
                     executable_mode=stat.S_IFREG | 0o755):
        ipa = folder / "BitChord-1.2.3-build41-ios-unsigned.ipa"
        with ZipFile(ipa, "w") as z:
            for path, name, suffix in zip(release.PLISTS, ("BitChord", "BitChordWidget"), ("", ".widget")):
                info = dict(CFBundleVersion=build, CFBundleShortVersionString="1.2.3", BitChordRevision=sha[:12],
                            BitChordFriendsServiceURL=endpoint, CFBundleIdentifier=release.BUNDLE + suffix,
                            CFBundleExecutable=name, MinimumOSVersion="18.0", DTPlatformName="iphoneos",
                            CFBundleSupportedPlatforms=["iPhoneOS"])
                if suffix:
                    info["NSExtension"] = {"NSExtensionPointIdentifier": "com.apple.widgetkit-extension"}
                    info.update(widget_changes or {})
                else:
                    info["UIBackgroundModes"] = ["audio"]
                z.writestr(path, plistlib.dumps(info))
                binary = ZipInfo(path.rsplit("/", 1)[0] + "/" + name)
                binary.create_system = 3
                binary.external_attr = executable_mode << 16
                z.writestr(binary, b"fixture")
            if extra is not None:
                z.writestr(extra, b"fixture")
        digest = hashlib.sha256(ipa.read_bytes()).hexdigest()
        (folder / "SHA256.txt").write_text(f"{digest}  {ipa.name}\n", encoding="utf-8")
        (folder / "SOURCE_COMMIT.txt").write_text(sha, encoding="utf-8")
        return ipa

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

    def test_resumed_draft_is_rechecked_before_publication(self):
        sha, other, tag = "a" * 40, "b" * 40, "v1.2.3-build41"
        with tempfile.TemporaryDirectory() as tmp:
            files = [Path(tmp) / n for n in ("app.ipa", "SHA256.txt", "SOURCE_COMMIT.txt")]
            for file in files:
                file.write_bytes(b"fixture")
            draft = dict(id=99, tag_name=tag, draft=True, target_commitish=sha, prerelease=False,
                         assets=[{"name": p.name, "digest": "sha256:" + release.digest(p)} for p in files],
                         html_url="test")
            for changed in ("tag", "head", "release tag", "release commit", "release channel",
                            "release state", "duplicate", None):
                with self.subTest(changed=changed):
                    writes = []

                    def api(path, *args):
                        if path.startswith("releases?"):
                            return [draft]
                        if path == "git/ref/heads/main":
                            return {"object": {"sha": other if changed == "head" else sha}}
                        if path == f"git/ref/tags/{tag}":
                            return {"object": {"sha": other if changed == "tag" else sha}}
                        self.assertEqual(path, "releases/99")
                        if args:
                            writes.append(args)
                            return dict(draft, draft=False)
                        return dict(draft, tag_name="other" if changed == "release tag" else tag,
                                    target_commitish=other if changed == "release commit" else sha,
                                    assets=draft["assets"] + (draft["assets"][:1] if changed == "duplicate" else []),
                                    prerelease=changed == "release channel", draft=changed != "release state")

                    def remote(*args):
                        self.assertEqual(args[:2], ("git", "ls-remote"))
                        return (other if changed == "tag" else sha) + f"\trefs/tags/{tag}"

                    with patch.object(release, "api", api), patch.object(release, "run", remote):
                        if changed:
                            with self.assertRaises(ValueError):
                                release.publish(files, "1.2.3", 41, sha)
                            self.assertEqual(writes, [])
                        else:
                            release.publish(files, "1.2.3", 41, sha)
                            self.assertEqual(len(writes), 1)

    def test_increment(self):
        source = '    MARKETING_VERSION: "1.2.3"\n    CURRENT_PROJECT_VERSION: "41"\n'
        self.assertEqual(release.project(source), ("1.2.3", 41))
        self.assertEqual(release.project(release.bump(source, 41)), ("1.2.4", 42))
        with self.assertRaises(ValueError):
            release.bump(source, 40)

    def test_source_matches_readme(self):
        feed = json.loads(release.SOURCE.read_text(encoding="utf-8"))
        entry = feed["apps"][0]["versions"][0]
        self.assertIn(entry["downloadURL"], release.README.read_text(encoding="utf-8"))
        version, build = release.project(release.SPEC.read_text(encoding="utf-8"))
        self.assertGreater(tuple(map(int, version.split("."))), tuple(map(int, entry["version"].split("."))))
        self.assertGreater(build, entry["bitChordBuild"])

    def test_source_from_ipa(self):
        with tempfile.TemporaryDirectory() as tmp:
            ipa = Path(tmp) / "BitChord-1.2.3-build41-ios-unsigned.ipa"
            with ZipFile(ipa, "w") as z:
                for name, suffix in zip(release.PLISTS, ["", ".widget"]):
                    z.writestr(name, plistlib.dumps(dict(CFBundleIdentifier=release.BUNDLE + suffix,
                        CFBundleShortVersionString="1.2.3", CFBundleVersion="41", MinimumOSVersion="18.0",
                        NSMotionUsageDescription="Motion")))
            date = "2026-01-01T00:00:00Z"
            app = release.sidestore(ipa, "1.2.3", 41, date)["apps"][0]
            self.assertEqual(app["appPermissions"]["privacy"], {"NSMotionUsageDescription": "Motion"})
            entry = app["versions"][0]
            self.assertNotIn("buildVersion", entry)
            self.assertEqual(entry["sha256"], release.digest(ipa))
            self.assertEqual(entry["size"], ipa.stat().st_size)
            self.assertEqual(entry["downloadURL"], release.BASE + "download/v1.2.3-build41/" + ipa.name)
            with self.assertRaises(ValueError):
                release.sidestore(ipa, "1.2.3", 42, date)

    def test_publish_updates_source_and_readme_together(self):
        sha = "a" * 40
        env = dict(GITHUB_REPOSITORY=release.REPO, GITHUB_REF="refs/heads/main",
                   GITHUB_EVENT_NAME="workflow_dispatch", GITHUB_SHA=sha)
        with tempfile.TemporaryDirectory() as tmp:
            folder = Path(tmp)
            spec, readme, source = [folder / p.name for p in (release.SPEC, release.README, release.SOURCE)]
            originals = {copy: original.read_bytes() for copy, original in
                         zip((spec, readme, source), (release.SPEC, release.README, release.SOURCE))}
            for copy, data in originals.items():
                copy.write_bytes(data)
            version, build = release.project(spec.read_text(encoding="utf-8"))
            ipa = folder / f"BitChord-{version}-build{build}-ios-unsigned.ipa"
            with ZipFile(ipa, "w") as z:
                for name, suffix in zip(release.PLISTS, ["", ".widget"]):
                    z.writestr(name, plistlib.dumps(dict(CFBundleIdentifier=release.BUNDLE + suffix,
                        CFBundleShortVersionString=version, CFBundleVersion=str(build), MinimumOSVersion="18.0")))
            with patch.multiple(release, SPEC=spec, README=readme, SOURCE=source), \
                    patch.dict(release.os.environ, env), patch.object(release.sys, "argv", ["ios_release.py", "publish"]), \
                    patch.object(release, "api", return_value={"object": {"sha": sha}}), \
                    patch.object(release, "verify", return_value=[ipa]), patch.object(release, "publish") as publish, \
                    patch.object(release, "run", return_value=sha) as run:
                publish.side_effect = ValueError("publication failed")
                with self.assertRaisesRegex(ValueError, "publication failed"):
                    release.main()
                self.assertFalse(any(call.args[:2] == ("git", "push") for call in run.call_args_list))
                for copy, data in originals.items():
                    copy.write_bytes(data)
                publish.side_effect = None
                release.main()
                run.assert_any_call("git", "add", "--", str(readme), str(spec), str(source))
                run.assert_called_with("git", "push", "origin", "HEAD:refs/heads/main")
                entry = json.loads(source.read_text(encoding="utf-8"))["apps"][0]["versions"][0]
                self.assertIn(entry["downloadURL"], readme.read_text(encoding="utf-8"))
                self.assertEqual(entry["bitChordBuild"], build)
                self.assertEqual(entry["localizedDescription"], release.changes(build))

    def test_verify(self):
        with tempfile.TemporaryDirectory() as tmp:
            folder = Path(tmp)
            sha = "a" * 40
            self.make_archive(folder, sha)
            release.verify(folder, "1.2.3", 41, sha)
            for changes in (dict(build="40"), dict(endpoint="https://example.org")):
                self.make_archive(folder, sha, **changes)
                with self.assertRaises(ValueError):
                    release.verify(folder, "1.2.3", 41, sha)
            self.make_archive(folder, sha)
            with self.assertRaises(ValueError):
                release.verify(folder, "1.2.3", 41, "b" * 40)
            (folder / "SHA256.txt").write_text("bad")
            with self.assertRaises(ValueError):
                release.verify(folder, "1.2.3", 41, sha)

    def test_publish_rechecks_archive_members_after_transfer(self):
        with tempfile.TemporaryDirectory() as tmp:
            folder, sha = Path(tmp), "a" * 40
            link = ZipInfo("Payload/BitChord.app/linked")
            link.create_system = 3
            link.external_attr = (stat.S_IFLNK | 0o777) << 16
            for entry in ("Payload/BitChord.app/Signing.MOBILEPROVISION", "Payload/BitChord.app/.env.local",
                          "Payload/BitChord.app/Keys.P12", "Payload/BitChord.app/info.plist",
                          "Payload/BitChord.app/../unexpected", "Payload/BitChord.app/PlugIns/Other.appex/file",
                          "another.app/file", link):
                with self.subTest(entry=entry):
                    self.make_archive(folder, sha, extra=entry)
                    with self.assertRaises(ValueError):
                        release.verify(folder, "1.2.3", 41, sha)

    def test_publish_rechecks_device_target_and_executables(self):
        with tempfile.TemporaryDirectory() as tmp:
            folder, sha = Path(tmp), "a" * 40
            for change in ({"DTPlatformName": "iphonesimulator"}, {"CFBundleIdentifier": "unrelated"},
                           {"MinimumOSVersion": "17.0"}, {"NSExtension": {}}, {"CFBundleExecutable": "wrong"}):
                with self.subTest(change=change):
                    self.make_archive(folder, sha, widget_changes=change)
                    with self.assertRaises(ValueError):
                        release.verify(folder, "1.2.3", 41, sha)
            self.make_archive(folder, sha, executable_mode=stat.S_IFREG | 0o644)
            with self.assertRaises(ValueError):
                release.verify(folder, "1.2.3", 41, sha)


if __name__ == "__main__":
    unittest.main()
