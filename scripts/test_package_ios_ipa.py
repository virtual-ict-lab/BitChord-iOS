"""Offline checks for the unsigned IPA builder. No Apple tools, network or signing identity."""

import hashlib
import os
from pathlib import Path
import plistlib
import shutil
import stat
import subprocess
import sys
import tempfile
import unittest
import zipfile

import ios_release


MOCK = r"""#!/usr/bin/env python3
import os
from pathlib import Path
import shutil
import sys

tools = Path(sys.argv[0]).name
home, fault = Path(os.environ['HOME']), os.environ['FAULT']
args = sys.argv[1:]
if tools == 'git':
    if args[2:] == ['rev-parse', 'HEAD']:
        print('bc' * 20 if fault == 'revision-moved' and (home / 'archived').exists() else os.environ['SHA'])
    elif args[2] == 'status':
        if fault == 'status':
            sys.exit(1)
        if fault == 'dirty' or (fault == 'modified' and (home / 'archived').exists()):
            print(' M AppleApp/project.yml')
    else:
        sys.exit(71)
elif tools == 'xcodebuild':
    assert 'CODE_SIGN_IDENTITY=' in args and 'CODE_SIGNING_ALLOWED=NO' in args and 'CODE_SIGNING_REQUIRED=NO' in args
    assert args[args.index('-sdk')+1] == 'iphoneos' and args[args.index('-configuration')+1] == 'Release'
    revision = os.environ['SHA'][:12] + ('-dirty' if fault == 'dirty' else '')
    assert 'BITCHORD_BUILD_REVISION=' + revision in args
    if fault == 'archive':
        sys.exit(72)
    folder = Path(args[args.index('-archivePath')+1]) / 'Products/Applications/BitChord.app'
    shutil.copytree(home / 'Input.app', folder, symlinks=True)
    (home / 'archived').touch()
    if fault == 'fifo':
        os.mkfifo(folder / 'pipe')
elif tools == 'lipo':
    assert args[:-1] == ['-verify_arch', 'arm64'] and Path(args[-1]).is_file()
    if fault == 'arch-' + Path(args[-1]).name:
        sys.exit(73)
elif tools == 'codesign':
    assert args[:-1] == ['-dv', '--verbose=4']
    path = Path(args[-1])
    if fault == 'signed-' + path.name:
        print('Signature=adhoc\nAuthority=unexpected', file=sys.stderr)
    elif fault == 'team-' + path.name:
        print('Signature=adhoc\nTeamIdentifier=developer', file=sys.stderr)
    elif fault == 'adhoc':
        print('Signature=adhoc\nTeamIdentifier=not set', file=sys.stderr)
    elif fault == 'unreadable':
        print('could not read the file', file=sys.stderr)
        sys.exit(1)
    else:
        if fault == 'newer-output' and path.suffix == '.appex':
            Path(os.environ['DESTINATION']).write_bytes(b'concurrent build')
        if fault == 'changed' and path.suffix == '.appex':
            (path / 'Info.plist').write_bytes(b'stale')
        print(str(path) + ': code object is not signed at all', file=sys.stderr)
        sys.exit(1)
else:
    sys.exit(74)
"""


@unittest.skipUnless(os.name == "posix", "Requires bash on macOS or Linux")
class PackageIOSTests(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory(prefix="bitchord-test-ipa-")
        self.addCleanup(scratch.cleanup)
        self.home = Path(scratch.name).resolve()
        tools = self.home / "tools"
        tools.mkdir()
        # Only these standard programs and our explicit mocks are on PATH.
        for name in ("bash", "dirname", "mktemp", "rm", "cat"):
            (tools / name).symlink_to(shutil.which(name))
        (tools / "python3").symlink_to(sys.executable)
        for name in ("xcodebuild", "git", "codesign", "lipo"):
            (tools / name).write_text(MOCK, encoding="utf-8")
            (tools / name).chmod(0o700)
        self.spec = self.home / "AppleApp/project.yml"
        self.spec.parent.mkdir()
        self.spec.write_text('    MARKETING_VERSION: "2.1.0"\n    CURRENT_PROJECT_VERSION: "88"\n    iOS: "18.0"\n',
                             encoding="utf-8")
        self.script = self.home / "scripts/package-ios-ipa.sh"
        self.script.parent.mkdir()
        shutil.copyfile(Path(__file__).with_name(self.script.name), self.script)
        self.sha = "af" * 20
        self.app = self.home / "Input.app"
        self.widget = self.app / "PlugIns/BitChordWidget.appex"
        self.widget.mkdir(parents=True)
        for bundle, name, suffix in ((self.app, "BitChord", ""), (self.widget, "BitChordWidget", ".widget")):
            info = dict(CFBundleIdentifier="app.bitchord.BitChord" + suffix,
                        CFBundleShortVersionString="2.1.0", CFBundleVersion="88", BitChordRevision=self.sha[:12],
                        CFBundleExecutable=name, MinimumOSVersion="18.0", CFBundleSupportedPlatforms=["iPhoneOS"],
                        DTPlatformName="iphoneos")
            if suffix:
                info["NSExtension"] = {"NSExtensionPointIdentifier": "com.apple.widgetkit-extension"}
            else:
                info["UIBackgroundModes"] = ["audio"]
            fmt = plistlib.FMT_BINARY if suffix else plistlib.FMT_XML
            (bundle / "Info.plist").write_bytes(plistlib.dumps(info, fmt=fmt))
            (bundle / name).write_bytes(b"offline executable fixture")
            (bundle / name).chmod(0o755)
        (self.app / "embedded.mobileprovision").write_bytes(b"app profile")
        (self.widget / "embedded.provisionprofile").write_bytes(b"widget profile")
        (self.widget / "Other.MOBILEPROVISION").write_bytes(b"other profile")
        self.output = self.home / "Release folder"
        self.output.mkdir()
        self.ipa = self.output / "BitChord-2.1.0-build88-ios-unsigned.ipa"

        self.env = dict(HOME=str(self.home), TMPDIR=str(self.home), PATH=str(tools), SHA=self.sha,
                        DESTINATION=str(self.ipa), PYTHONDONTWRITEBYTECODE="1")

    def change(self, bundle, **values):
        path = bundle / "Info.plist"
        info = plistlib.loads(path.read_bytes())
        info.update(values)
        path.write_bytes(plistlib.dumps(info))

    def package(self, *options, fault="", success=False):
        (self.home / "archived").unlink(missing_ok=True)
        result = subprocess.run(["bash", str(self.script), "2.1.0", "--output-dir", str(self.output), *options],
                                cwd=self.home, env=dict(self.env, FAULT=fault), text=True, capture_output=True,
                                timeout=15)
        self.assertEqual(result.returncode == 0, success, result.stdout + result.stderr)
        self.assertEqual(list(self.home.glob("bitchord-ipa.*")), [])
        self.assertEqual(list(self.output.glob(".bitchord-ipa-*")), [])
        return result

    def test_unsigned_package_and_publisher_agree(self):
        self.package(success=True)
        with zipfile.ZipFile(self.ipa) as archive:
            self.assertIsNone(archive.testzip())
            self.assertNotIn("profile", " ".join(archive.namelist()).lower())
            self.assertFalse(any(name.lower().endswith(".mobileprovision") for name in archive.namelist()))
            for prefix, name in [("", "BitChord"), ("PlugIns/BitChordWidget.appex/", "BitChordWidget")]:
                mode = archive.getinfo("Payload/BitChord.app/" + prefix + name).external_attr >> 16
                self.assertTrue(stat.S_ISREG(mode) and mode & 0o111)
        self.assertTrue((self.app / "embedded.mobileprovision").exists())
        (self.output / "SHA256.txt").write_text(hashlib.sha256(self.ipa.read_bytes()).hexdigest() + "  " + self.ipa.name)
        (self.output / "SOURCE_COMMIT.txt").write_text(self.sha)
        files = ios_release.verify(self.output, "2.1.0", 88, self.sha)
        self.assertEqual(files[0], self.ipa)

    def test_workflow_defaults_and_linked_build_directory(self):
        default = self.home / "build"
        default.symlink_to(self.output, target_is_directory=True)
        args = ["bash", str(self.script), "2.1.0"]
        options = dict(cwd=self.home, env=dict(self.env, FAULT=""), text=True, capture_output=True, timeout=15)
        self.assertNotEqual(subprocess.run(args, **options).returncode, 0)
        self.assertEqual(list(self.output.iterdir()), [])
        default.unlink()
        subprocess.run(args, check=True, **options)
        self.assertEqual(list((default / "release").iterdir()), [default / "release" / self.ipa.name])

    def test_invalid_cli_arguments_never_start_the_archive(self):
        for args in ([], ["2.1"], ["2.1.0", "--output-dir"], ["2.1.0", "--output-dir", "--overwrite"]):
            result = subprocess.run(["bash", str(self.script), *args], cwd=self.home, env=dict(self.env, FAULT=""),
                                    text=True, capture_output=True, timeout=15)
            self.assertNotEqual(result.returncode, 0)
            self.assertFalse((self.home / "archived").exists())

    def test_dirty_build_retains_marker_and_adhoc_is_supported(self):
        self.package(fault="adhoc", success=True)
        for bundle in (self.app, self.widget):
            self.change(bundle, BitChordRevision=self.sha[:12] + "-dirty")
        self.package("--overwrite", fault="dirty", success=True)

    def test_earlier_ipa_survives_failed_overwrite(self):
        self.ipa.write_bytes(b"previous")
        for fault in ("archive", "status", "modified", "revision-moved", "signed-BitChord.app", "signed-BitChordWidget.appex",
                      "team-BitChordWidget.appex", "unreadable", "arch-BitChord", "arch-BitChordWidget", "changed"):
            with self.subTest(fault=fault):
                self.package("--overwrite", fault=fault)
                self.assertEqual(self.ipa.read_bytes(), b"previous")

    def test_repeat_requires_explicit_overwrite_and_removes_stale_members(self):
        stale = self.app / "retired.dat"
        stale.write_bytes(b"fixture")
        self.package(success=True)
        previous = self.ipa.read_bytes()
        stale.unlink()
        self.package()
        self.assertEqual(self.ipa.read_bytes(), previous)
        self.package("--overwrite", success=True)
        with zipfile.ZipFile(self.ipa) as archive:
            self.assertNotIn("Payload/BitChord.app/retired.dat", archive.namelist())

    def test_competing_output_cannot_be_replaced_implicitly(self):
        self.package(fault="newer-output")
        self.assertEqual(self.ipa.read_bytes(), b"concurrent build")

    def test_app_and_widget_metadata_are_checked_independently(self):
        for bundle in (self.app, self.widget):
            path = bundle / "Info.plist"
            saved = path.read_bytes()
            for key, value in [
                ("CFBundleIdentifier", "invalid"), ("CFBundleExecutable", "../bad"),
                ("CFBundleShortVersionString", "2.0.0"), ("CFBundleVersion", "89"),
                ("BitChordRevision", "unknown"), ("BitChordFriendsServiceURL", "https://example.invalid"),
                ("DTPlatformName", "iphonesimulator"), ("CFBundleSupportedPlatforms", ["iPhoneSimulator"]),
                ("MinimumOSVersion", "17.0"),
            ]:
                with self.subTest(bundle=bundle.name, key=key):
                    self.change(bundle, **{key: value})
                    self.package()
                    self.assertFalse(self.ipa.exists())
                    path.write_bytes(saved)

    def test_widget_is_required_with_the_correct_extension_and_executable(self):
        self.change(self.widget, NSExtension={})
        self.package()
        self.change(self.widget, NSExtension={"NSExtensionPointIdentifier": "com.apple.widgetkit-extension"})
        (self.widget / "BitChordWidget").chmod(0o644)
        self.package()
        self.widget.rename(self.home / "missing-widget")
        self.package()

    def test_unexpected_nested_extension_is_rejected(self):
        (self.widget.parent / "other.appex").mkdir()
        self.package()

    def test_signed_nested_code_is_rejected(self):
        (self.app / "extra.dylib").write_bytes(b"fixture")
        self.package(fault="signed-extra.dylib")

    def test_links_and_special_files_in_bundle_are_rejected(self):
        self.package(fault="fifo")
        (self.app / "linked").symlink_to(self.spec)
        self.package()
        self.assertFalse(self.ipa.exists())
        (self.app / "linked").unlink()
        (self.app / "linked").symlink_to(self.spec.parent)
        self.package()

    def test_destination_links_and_directories_are_never_replaced(self):
        target = self.home / "other"
        target.write_bytes(b"other")
        self.ipa.symlink_to(target)
        self.package("--overwrite")
        self.assertTrue(self.ipa.is_symlink())
        self.assertEqual(target.read_bytes(), b"other")
        target.unlink()
        self.package("--overwrite")
        self.assertTrue(self.ipa.is_symlink())
        self.ipa.unlink()
        self.ipa.mkdir()
        self.package("--overwrite")
        self.assertTrue(self.ipa.is_dir())

    def test_credentials_and_private_settings_are_not_packaged(self):
        for name in (".env", ".env.production", "Signing.P12", "Account.p8"):
            with self.subTest(name=name):
                (self.widget / name).write_bytes(b"fixture")
                self.package()
                (self.widget / name).unlink()
                self.assertEqual(list(self.output.iterdir()), [])

    def test_stale_deployment_target_in_both_bundles_is_rejected(self):
        for bundle in (self.app, self.widget):
            self.change(bundle, MinimumOSVersion="17.0")
        self.package()
        self.assertEqual(list(self.output.iterdir()), [])

    def test_stale_generated_project_is_rejected(self):
        for bundle in (self.app, self.widget):
            self.change(bundle, CFBundleVersion="87")
        self.package()
        self.assertEqual(list(self.output.iterdir()), [])


if __name__ == "__main__":
    unittest.main()
