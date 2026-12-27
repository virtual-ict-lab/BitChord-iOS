"""Offline packaging tests. Run with python3 scripts/test_package_mac_dmg.py on macOS or Linux."""

import base64
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import sys
import tempfile
import unittest


# The mock toolchain never accesses a real signing identity, DMG, volume, or remote.
APPLE_TOOLS = r"""#!/usr/bin/env bash
set -euo pipefail
last="${!#}"
case "${0##*/}" in
  ditto) cp -R "$1" "$2" ;;
  find)
    if [[ "$fault" == enumeration && "$2" == -depth ]]; then exit 83; fi
    exec "$HOME/tools/real-find" "$@" ;;
  file) echo "Mach-O" ;;
  codesign)
    role=app
    if [[ "$last" == *.appex ]]; then role=widget; fi
    case "$1" in
      --force)
        [[ "$2" == --sign && "$3" == - && "$4" == --timestamp=none ]]
        if [[ "$5" == --entitlements ]]; then cp "$6" "$HOME/$role.plist"; fi ;;
      --verify|--remove-signature) ;;
      -dv)
        printf 'Signature=adhoc\nTeamIdentifier=not set\n' >&2
        if [[ "$fault" == authority-"$role" ]]; then printf 'Authority=unexpected\n' >&2; fi ;;
      -d)
        if [[ "$fault" == entitlement-"$role" ]]; then cat "$HOME/wrong.plist"
        else cat "$HOME/$role.plist"; fi ;;
      *) exit 80 ;;
    esac ;;
  lipo)
    [[ "$1" == -verify_arch && "$2" == arm64 && -f "$last" ]]
    printf '%s\n' "${last##*/}" >> "$HOME/archs" ;;
  otool) echo '@executable_path/../Frameworks' ;;
  sips|tiffutil) echo image > "$last" ;;
  create-dmg)
    [[ -z "$(find "$last" \( -iname embedded.provisionprofile -o -iname embedded.mobileprovision \) -print)" ]]
    echo created > "${@: -2:1}" ;;
  hdiutil)
    case "$1" in
      convert) [[ -s "$2" ]]; echo converted > "$last" ;;
      attach)
        volume="BitChord 7.2.3"
        if [[ "$fault" == wrong-volume ]]; then volume="$volume 1"; fi
        mkdir -p "$HOME/Volumes/$volume"
        printf '/dev/diskTEST\tApple_HFS\t/Volumes/%s\n' "$volume" ;;
      detach) [[ "$2" == /dev/diskTEST ]]; echo detached > "$HOME/detached" ;;
      verify)
        [[ -s "$last" ]]
        if [[ "$fault" == race ]]; then echo earlier > "$destination"; fi ;;
      *) exit 81 ;;
    esac ;;
  osascript)
    [[ "$3" == "$HOME/Volumes/BitChord 7.2.3" ]]
    cat >/dev/null
    echo saved > "$3/.DS_Store" ;;
  *) exit 82 ;;
esac
"""


@unittest.skipUnless(os.name == "posix", "Packaging tests need bash on macOS or Linux")
class PackageTests(unittest.TestCase):
    def write(self, path, data):
        path.parent.mkdir(exist_ok=True, parents=True)
        path.write_bytes(plistlib.dumps(data) if isinstance(data, dict) else data)

    def setUp(self):
        scratch = tempfile.TemporaryDirectory(prefix="bitchord-test-", dir="/tmp")
        self.addCleanup(scratch.cleanup)
        self.home = Path(scratch.name)
        tools = self.home / "tools"
        tools.mkdir()
        for name in "bash cat cp dirname mkdir rm grep mktemp awk mv".split():
            (tools / name).symlink_to(shutil.which(name))
        (tools / "real-find").symlink_to(shutil.which("find"))
        (tools / "python3").symlink_to(sys.executable)
        mock = tools / "mock"
        mock.write_text(APPLE_TOOLS)
        mock.chmod(0o700)
        for name in "ditto codesign otool install_name_tool sips tiffutil hdiutil create-dmg osascript file lipo find".split():
            (tools / name).symlink_to(mock)

        # Redirect both the expected Finder path and the path parsed from the mock attach output.
        script = Path(__file__).with_name("package-mac-dmg.sh").read_text(encoding="utf-8")
        self.assertEqual(script.count('"/Volumes/'), 2)
        self.script = self.home / "scripts/package-mac-dmg.sh"
        self.write(self.script, script.replace('"/Volumes/', f'"{self.home}/Volumes/').encode())
        self.write(self.home / "artwork/cover-exports/DMG-background.png", b"artwork")
        self.export = self.home / "Export folder"
        self.app = self.export / "BitChord.app/Contents"
        self.widget = self.app / "PlugIns/BitChordWidget.appex/Contents"
        self.destination = self.export / "BitChord-7.2.3-build19-mac-arm64.dmg"
        self.permissions = self.home / "AppleApp/BitChord.entitlements"
        self.widget_permissions = self.home / "AppleApp/BitChordWidget.entitlements"
        self.info = dict(CFBundleIdentifier="app.bitchord.BitChord", CFBundleVersion="19",
                         BitChordRevision="123456789abc", SUVerifyUpdateBeforeExtraction=True, SURequireSignedFeed=True,
                         SUFeedURL="https://updates.example.invalid/appcast.xml",
                         SUPublicEDKey=base64.b64encode(bytes(range(32))).decode("ascii"),
                         CFBundleShortVersionString="7.2.3", CFBundleExecutable="BitChord")
        self.manifest = self.home / "AppleApp/project.yml"
        self.write(self.manifest, self.update_fields(self.info))
        self.widget_info = dict(self.info, CFBundleIdentifier="app.bitchord.BitChord.widget",
                                CFBundleExecutable="BitChordWidget")
        self.write(self.app / "Info.plist", plistlib.dumps(self.info, fmt=plistlib.FMT_BINARY))
        self.write(self.widget / "Info.plist", self.widget_info)
        for binary in (self.app / "MacOS/BitChord", self.widget / "MacOS/BitChordWidget"):
            self.write(binary, b"binary")
            binary.chmod(0o755)
        self.write(self.app / "Resources/AppIcon.icns", b"icon")
        self.write(self.app / "Frameworks/Sample.dylib", b"helper")
        self.write(self.app / "embedded.provisionprofile", b"app fixture")
        self.write(self.widget / "embedded.mobileprovision", b"widget fixture")
        framework = self.app / "Frameworks/Sparkle.framework"
        self.write(framework / "Versions/B/Sparkle", b"Sparkle")
        (framework / "Versions/Current").symlink_to("B")
        (framework / "Sparkle").symlink_to("Versions/Current/Sparkle")
        self.app_expected = {"com.apple.security.app-sandbox": False,
                             "com.apple.security.network.client": True,
                             "com.apple.security.files.user-selected.read-write": True}
        self.widget_expected = {"com.apple.security.app-sandbox": True}
        group = {"com.apple.security.application-groups": ["group.example"]}
        self.write(self.permissions, {**self.app_expected, **group,
                                       "com.apple.developer.ubiquity-kvstore-identifier": "fixture"})
        self.write(self.widget_permissions, {**self.widget_expected, **group})

    def package(self, *options, fault="", error=None):
        env = dict(PATH=str(self.home / "tools"), HOME=str(self.home), TMPDIR=str(self.home),
                   destination=str(self.destination), fault=fault)
        result = subprocess.run(["bash", str(self.script), "7.2.3", str(self.export), *options],
                                cwd=self.home, env=env, timeout=15, stdin=subprocess.DEVNULL,
                                text=True, capture_output=True)
        if error:
            self.assertNotEqual(result.returncode, 0)
            self.assertIn(error, result.stderr)
        else:
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertFalse(list(self.home.glob("bitchord-dmg.*")))

    def test_staged_export(self):
        self.package()
        self.assertEqual(self.destination.read_bytes(), b"converted\n")
        self.assertEqual((self.app / "embedded.provisionprofile").read_bytes(), b"app fixture")
        self.assertEqual((self.widget / "embedded.mobileprovision").read_bytes(), b"widget fixture")
        self.assertEqual((self.home / "archs").read_text().splitlines(), ["BitChord", "BitChordWidget", "Sparkle"])
        for role, expected in (("app", self.app_expected), ("widget", self.widget_expected)):
            self.assertEqual(plistlib.loads((self.home / (role + ".plist")).read_bytes()), expected)

    def test_enumeration_failure(self):
        self.package(fault="enumeration", error="could not enumerate nested code bundles")
        self.assertFalse((self.home / "app.plist").exists())

    def test_explicit_replacement(self):
        self.write(self.destination, b"synthetic older image")
        self.package(error="DMG already exists")
        self.assertEqual(self.destination.read_bytes(), b"synthetic older image")
        self.package("--overwrite")
        self.assertEqual(self.destination.read_bytes(), b"converted\n")

    def test_mismatched_metadata(self):
        for field, value, error in (("CFBundleVersion", "20", "widget build"),
                                    ("BitChordRevision", "bbbbbbbbbbbb", "widget revision"),
                                    ("CFBundleShortVersionString", "7.2.4", "wrong version"),
                                    ("CFBundleIdentifier", "wrong.app", "unexpected bundle identifier"),
                                    ("CFBundleExecutable", "../invalid", "invalid executable")):
            with self.subTest(field=field):
                self.write(self.widget / "Info.plist", {**self.widget_info, field: value})
                self.package(error=error)

    def test_update_verification_settings(self):
        for flag in ("SUVerifyUpdateBeforeExtraction", "SURequireSignedFeed"):
            with self.subTest(flag=flag):
                self.write(self.app / "Info.plist", {**self.info, flag: False})
                self.package(error="Sparkle update verification")

    @staticmethod
    def update_fields(info):
        return "".join(f"        {key}: {info[key]}\n" for key in ("SUFeedURL", "SUPublicEDKey")).encode()

    def test_unexpected_update_channel_or_key(self):
        for field, value in (("SUFeedURL", "https://other.example.invalid/appcast.xml"),
                             ("SUPublicEDKey", base64.b64encode(b"b" * 32).decode("ascii"))):
            with self.subTest(field=field):
                self.write(self.app / "Info.plist", {**self.info, field: value})
                self.package(error="unexpected Sparkle " + field)

    def test_malformed_update_configuration(self):
        for field, value, problem in (("SUFeedURL", "http://updates.example.invalid", "feed URL"),
                                      ("SUPublicEDKey", "MA==", "key length"),
                                      ("SUPublicEDKey", "?", "key encoding")):
            with self.subTest(field=field, problem=problem):
                info = {**self.info, field: value}
                self.write(self.manifest, self.update_fields(info))
                self.write(self.app / "Info.plist", info)
                self.package(error="invalid Sparkle " + problem)

    def test_extra_extension(self):
        (self.app / "PlugIns/Unknown.appex").mkdir()
        self.package(error="unexpected extension")

    def test_output_inside_source(self):
        target = self.app / "New folder"
        self.package("--output-dir", str(target), error="outside BitChord.app")
        self.assertFalse(target.exists())

    def test_external_link(self):
        (self.app / "Resources/link").symlink_to("../../..")
        self.package(error="bundle link")

    def test_unreviewed_permissions(self):
        self.write(self.permissions, {**self.app_expected, "com.apple.security.get-task-allow": True})
        self.package(error="unexpected app entitlements")
        self.write(self.permissions, self.app_expected)
        self.write(self.widget_permissions, {"com.apple.security.app-sandbox": False})
        self.package(error="unexpected widget entitlements")
        self.assertFalse((self.home / "app.plist").exists())

    def test_signature_readback(self):
        for role, settings in (("app", self.app_expected), ("widget", self.widget_expected)):
            with self.subTest(role=role):
                self.write(self.home / "wrong.plist", {**settings, "keychain-access-groups": ["fixture"]})
                self.package(fault="entitlement-" + role, error="signed " + role + " entitlements differ")
                self.package(fault="authority-" + role, error="signing authority")
                self.assertFalse(self.destination.exists())

    def test_conflicting_paths(self):
        self.destination.mkdir()
        self.package("--overwrite", error="regular file")
        self.assertFalse(list(self.destination.iterdir()))
        directory = self.home / "linked"
        directory.mkdir()
        (directory / self.destination.name).symlink_to(self.home / "missing")
        self.package("--output-dir", str(directory), "--overwrite", error="regular file")

    def test_late_conflict(self):
        self.package(fault="race", error="DMG already exists")
        self.assertEqual(self.destination.read_bytes(), b"earlier\n")

    def test_wrong_mount(self):
        self.package(fault="wrong-volume", error="expected Finder path")
        self.assertTrue((self.home / "detached").exists())
        self.assertFalse(self.destination.exists())


if __name__ == "__main__":
    unittest.main()
