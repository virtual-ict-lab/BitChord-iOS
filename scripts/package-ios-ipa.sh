#!/usr/bin/env bash
set -euo pipefail
unset CDPATH

usage() {
  cat <<'USAGE'
Build an unsigned Release IPA for sideloading or signing with your own team.

Usage:
  scripts/package-ios-ipa.sh <version> [--output-dir DIR] [--overwrite]

The script archives the iOS app with code signing disabled. Python 3 checks
both bundles and builds the IPA without provisioning profiles. A successful
run writes BitChord-VERSION-buildBUILD-ios-unsigned.ipa. Existing files are
only replaced after validation and only when --overwrite is supplied.
For no-overwrite builds, choose a directory on a volume supporting hard links.
USAGE
}
fail() { printf 'Error: %s\n' "$*" >&2; exit 1; }
if [[ $# -eq 1 && ( "$1" == '-h' || "$1" == '--help' ) ]]; then usage; exit 0; fi
[[ $# -ge 1 ]] || { usage >&2; exit 2; }
version="$1"; shift
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail 'version must look like 1.0.0'
repo_root="$(cd -P -- "$(dirname "$0")/.." && pwd -P)"
output_dir="$repo_root/build/release"
overwrite=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --output-dir) [[ $# -ge 2 && "$2" != --* ]] || fail '--output-dir needs a path'; output_dir="$2"; shift 2 ;;
    --overwrite) overwrite=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) fail "Unknown option: $1" ;;
  esac
done
for tool in git xcodebuild python3 codesign lipo; do
  command -v "$tool" >/dev/null 2>&1 || fail "$tool is required"
done
[[ -n "$output_dir" && "$output_dir" != *$'\n'* && "$output_dir" != *$'\r'* ]] || fail "invalid output directory"
tmp_parent="$(cd -P -- "${TMPDIR:-/tmp}" && pwd -P)"
stage="$(mktemp -d "$tmp_parent/bitchord-ipa.XXXXXX")"
trap 'rm -rf -- "$stage"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
archive="$stage/BitChord.xcarchive"
app="$archive/Products/Applications/BitChord.app"

head_sha="$(git -C "$repo_root" rev-parse HEAD)"
[[ "$head_sha" =~ ^[0-9a-f]{40}$ || "$head_sha" =~ ^[0-9a-f]{64}$ ]] || fail 'could not identify source revision'
build_revision="${head_sha:0:12}"
changes="$(git -C "$repo_root" status --porcelain=v1 --untracked-files=normal)"
if [[ -n "$changes" ]]; then build_revision="$build_revision-dirty"; fi
xcodebuild \
  -project "$repo_root/AppleApp/BitChord.xcodeproj" \
  -scheme BitChord \
  -configuration Release \
  -sdk iphoneos \
  -destination 'generic/platform=iOS' \
  -archivePath "$archive" \
  -derivedDataPath "$stage/DerivedData" \
  archive \
  BITCHORD_BUILD_REVISION="$build_revision" \
  CODE_SIGNING_ALLOWED=NO \
  CODE_SIGNING_REQUIRED=NO \
  CODE_SIGN_IDENTITY=
[[ "$(git -C "$repo_root" rev-parse HEAD)" == "$head_sha" ]] || fail 'source changed during the archive'
if [[ -z "$changes" ]]; then
  changes="$(git -C "$repo_root" status --porcelain=v1 --untracked-files=normal)"
  [[ -z "$changes" ]] || fail 'source tree became dirty during the archive'
fi

# Read the archive without modifying it. Build a private candidate on the
# destination volume so an error can never leave a partial IPA at the final path.
python3 -I - "$app" "$version" "$build_revision" "$output_dir" "$overwrite" "$repo_root/AppleApp/project.yml" <<'PY_IPA'
import os
from pathlib import Path
import plistlib
import re
import stat
import subprocess
import sys
import tempfile
import unicodedata
import zipfile


def require(ok, reason):
    if not ok:
        raise SystemExit("Error: " + reason)


app = Path(sys.argv[1])
version, revision = sys.argv[2:4]
output, overwrite = Path(sys.argv[4]), sys.argv[5] == "1"
spec = Path(sys.argv[6]).read_text(encoding="utf-8")
# Same XcodeGen scalar convention as scripts/ios_release.py.
require(re.findall(r'(?m)^    MARKETING_VERSION: "([0-9.]+)"$', spec) == [version],
        "version does not match AppleApp/project.yml")
builds = re.findall(r'(?m)^    CURRENT_PROJECT_VERSION: "([1-9][0-9]*)"$', spec)
require(len(builds) == 1, "missing or ambiguous XcodeGen build number")
build = builds[0]
targets = re.findall(r'(?m)^    iOS: "([0-9]+(?:\.[0-9]+){1,2})"$', spec)
require(len(targets) == 1, "missing or ambiguous XcodeGen deployment target")
require(app.is_dir() and app.resolve(strict=True) == app, "missing or linked BitChord.app")
require(not output.is_symlink(), "output directory must not be a link")
if output == Path(sys.argv[6]).parent.parent / "build/release":
    require(not output.parent.is_symlink(), "default build directory must not be a link")
output = output.resolve()
require(app != output and app not in output.parents, "output must stay outside BitChord.app")
output.mkdir(parents=True, exist_ok=True)
ipa = output / f"BitChord-{version}-build{build}-ios-unsigned.ipa"


def check_destination():
    require(not ipa.is_symlink() and (not ipa.exists() or ipa.is_file()),
            "IPA destination must be a regular file")
    require(overwrite or not ipa.exists(), "IPA already exists (pass --overwrite to replace it)")


def check_code(path):
    result = subprocess.run(["codesign", "-dv", "--verbose=4", str(path)],
                            stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    lines = [line.strip() for line in result.stdout.splitlines()]
    require(not any(line.startswith("Authority=") or
                    (line.startswith("TeamIdentifier=") and line != "TeamIdentifier=not set")
                    for line in lines), "unexpected signing identity on " + path.name)
    if result.returncode == 0:
        require("Signature=adhoc" in lines, "non-ad-hoc signature on " + path.name)
    else:
        require(any(line.endswith(": code object is not signed at all") for line in lines),
                "cannot confirm unsigned code for " + path.name)


def check_bundle(bundle, name, identifier):
    with (bundle / "Info.plist").open("rb") as source:
        info = plistlib.load(source)
    require(isinstance(info, dict) and info.get("CFBundleIdentifier") == identifier and
            info.get("CFBundleShortVersionString") == version and str(info.get("CFBundleVersion")) == build and
            info.get("BitChordRevision") == revision and info.get("CFBundleExecutable") == name,
            "unexpected identity, version, build or revision in " + bundle.name)
    require(info.get("DTPlatformName") == "iphoneos" and info.get("CFBundleSupportedPlatforms") == ["iPhoneOS"],
            "expected an iOS device build for " + bundle.name)
    require(info.get("MinimumOSVersion") == targets[0], "wrong minimum iOS version for " + bundle.name)
    require(not info.get("BitChordFriendsServiceURL"), "unexpected default Friends endpoint")
    binary = bundle / name
    require(binary.is_file() and binary.stat().st_size and os.access(binary, os.X_OK),
            "missing or non-executable " + name)
    subprocess.run(["lipo", "-verify_arch", "arm64", str(binary)], check=True)
    check_code(bundle)
    return info


def scan_error(error):
    raise error


def fingerprint(path):
    details = path.lstat()
    return details.st_dev, details.st_ino, details.st_mode, details.st_size, details.st_mtime_ns


check_destination()
widget = app / "PlugIns/BitChordWidget.appex"
require(widget.is_dir(), "missing BitChordWidget.appex")
entries = {"Payload/": app.parent, "Payload/BitChord.app/": app}
names = set()
other_code = []
for directory, children, files in os.walk(app, onerror=scan_error):
    for name in sorted(children + files):
        item = Path(directory) / name
        # iOS uses flat bundles. Do not follow links or include other targets.
        require(not item.is_symlink() and (item.is_dir() or item.is_file()),
                "linked or special file in BitChord.app")
        require(name.isprintable() and "\\" not in name and ":" not in name, "invalid bundle member name")
        key = name.lower()
        require(not key.endswith((".p8", ".p12", ".pfx")) and key != ".env" and not key.startswith(".env."),
                "signing material or private settings in BitChord.app")
        if key.endswith((".appex", ".app", ".xpc")):
            require(item == widget, "unexpected nested application or extension")
        if key.endswith((".mobileprovision", ".provisionprofile")):
            require(item.is_file(), "invalid profile entry")
            continue
        if key.endswith((".dylib", ".framework")):
            other_code.append(item)
        archive_name = "Payload/" + item.relative_to(app.parent).as_posix()
        normalized = unicodedata.normalize("NFC", archive_name.casefold())
        require(normalized not in names, "duplicate path in application bundle")
        names.add(normalized)
        entries[archive_name + ("/" if item.is_dir() else "")] = item

original = {item: fingerprint(item) for item in entries.values()}
for code in other_code:
    if code.suffix.lower() == ".dylib" or (code / code.stem).is_file():
        check_code(code)
main = check_bundle(app, "BitChord", "app.bitchord.BitChord")
extension = check_bundle(widget, "BitChordWidget", "app.bitchord.BitChord.widget")
require(isinstance(main.get("UIBackgroundModes"), list) and "audio" in main["UIBackgroundModes"],
        "missing background audio mode")
require(extension.get("NSExtension", {}).get("NSExtensionPointIdentifier") == "com.apple.widgetkit-extension",
        "invalid WidgetKit extension")

with tempfile.TemporaryDirectory(dir=output, prefix=".bitchord-ipa-") as work:
    candidate = Path(work) / "candidate.ipa"
    with zipfile.ZipFile(candidate, "x", compression=zipfile.ZIP_DEFLATED) as package:
        for name, item in sorted(entries.items()):
            require(fingerprint(item) == original[item], "bundle changed during inspection")
            package.write(item, name)
            require(fingerprint(item) == original[item], "bundle changed while archiving")
    with zipfile.ZipFile(candidate) as package:
        require(package.namelist() == sorted(entries) and package.testzip() is None,
                "unexpected IPA members or checksum failure")
        for bundle, expected in ((app, main), (widget, extension)):
            prefix = "Payload/" + bundle.relative_to(app.parent).as_posix() + "/"
            require(plistlib.loads(package.read(prefix + "Info.plist")) == expected,
                    "bundle metadata changed during packaging")
            binary = package.getinfo(prefix + expected["CFBundleExecutable"])
            mode = binary.external_attr >> 16
            require(stat.S_ISREG(mode) and mode & 0o111 and binary.file_size, "invalid packaged executable")
    check_destination()
    if overwrite:
        os.replace(candidate, ipa)
    else:
        # Unlike rechecking existence followed by rename, link cannot overwrite
        # another successful build published immediately before this one.
        os.link(candidate, ipa)
print("Created unsigned IPA:", ipa)
PY_IPA
printf 'No developer signature or provisioning profile is included. iCloud sync requires signing with your own team and the relevant iCloud capabilities.\n'
