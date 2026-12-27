#!/usr/bin/env bash
set -euo pipefail
unset CDPATH

usage() {
  cat <<'USAGE'
Package an unsigned Release export of BitChord.app as an ad-hoc-signed DMG.

Usage:
  scripts/package-mac-dmg.sh <version> <export-folder> [options]

Options:
  --output-dir DIR  Write BitChord-VERSION-buildBUILD-mac-arm64.dmg to DIR (default: export-folder)
  --overwrite       Replace an existing local DMG with the same name
  --publish         Upload an asset to an existing GitHub release
  --replace-asset   Replace the same-named asset (requires --publish)
  --create-release  Create a new GitHub release from an existing vVERSION tag
  --notes FILE      Release notes (required for --create-release)
  -h, --help        Show this help

The export is copied before processing and remains untouched. The DMG contains
no provisioning profile, Developer ID signature, or iCloud entitlement. GitHub
changes require confirmation; new releases require an existing pushed tag.
Run XcodeGen first. Python 3 is used to inspect binary and XML property lists.
USAGE
}

fail() { printf 'Error: %s\n' "$*" >&2; exit 1; }
if [[ $# -eq 1 && ( "$1" == "-h" || "$1" == "--help" ) ]]; then usage; exit 0; fi
[[ $# -ge 2 ]] || { usage >&2; exit 2; }
version="$1"; export_dir="$2"; shift 2
repo_root="$(cd "$(dirname "$0")/.." && pwd)"
output_dir=""; overwrite=0; publish=0; create_release=0; replace_asset=0; notes_file=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --output-dir) [[ $# -ge 2 ]] || fail "--output-dir needs a path"; output_dir="$2"; shift 2 ;;
    --overwrite) overwrite=1; shift ;;
    --publish) publish=1; shift ;;
    --replace-asset) replace_asset=1; shift ;;
    --create-release) create_release=1; shift ;;
    --notes) [[ $# -ge 2 ]] || fail "--notes needs a Markdown file"; notes_file="$2"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) fail "Unknown option: $1" ;;
  esac
done
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail "version must look like 1.0.0"
[[ "$publish" -eq 0 || "$create_release" -eq 0 ]] || fail "choose either --publish or --create-release"
[[ "$replace_asset" -eq 0 || "$publish" -eq 1 ]] || fail "--replace-asset requires --publish"
[[ -d "$export_dir" ]] || fail "export folder does not exist: $export_dir"
export_dir="$(cd -P -- "$export_dir" && pwd -P)"
app_source="$export_dir/BitChord.app"
[[ -d "$app_source" ]] || fail "expected BitChord.app inside: $export_dir"
if [[ -z "$output_dir" ]]; then output_dir="$export_dir"; fi
command -v python3 >/dev/null 2>&1 || fail 'required tool not found: python3'

# Validate both the export and the copy before running any tool that rewrites
# nested code. Frameworks use relative symlinks within the app bundle.
inspect_bundle() {
  python3 -I - "$1" "$version" "$output_dir" "$repo_root/AppleApp/project.yml" <<'PY_BUNDLE'
import base64
import binascii
import os
from pathlib import Path
import plistlib
import re
import sys
from urllib.parse import urlsplit

def require(ok, message):
    if not ok:
        raise SystemExit("Error: " + message)

def component(value):
    require(isinstance(value, str) and value not in ("", ".", "..") and
            "/" not in value and "\\" not in value and value.isprintable(),
            "invalid executable or icon name in Info.plist")
    return value

def inspect(app, identifier):
    contents = app / "Contents"
    require(not app.is_symlink() and not contents.is_symlink(), "linked bundle or Contents: " + app.name)
    require((contents / "Info.plist").is_file(), "missing Info.plist for " + app.name)
    with (contents / "Info.plist").open("rb") as source:
        info = plistlib.load(source)
    require(isinstance(info, dict), "invalid Info.plist for " + app.name)
    require(info.get("CFBundleIdentifier") == identifier, "unexpected bundle identifier for " + app.name)
    require(info.get("CFBundleShortVersionString") == sys.argv[2], "wrong version for " + app.name)
    build = str(info.get("CFBundleVersion", ""))
    require(re.fullmatch(r"[0-9]+", build) and int(build) > 0, "invalid build for " + app.name)
    executable = component(info.get("CFBundleExecutable"))
    binary = contents / "MacOS" / executable
    require(binary.is_file() and not binary.is_symlink() and os.access(binary, os.X_OK),
            "missing, linked or non-executable binary for " + app.name)
    return info, build, executable

def scan_error(error):
    raise error

bundle = Path(sys.argv[1])
require(not bundle.is_symlink(), "BitChord.app must be a directory, not a link")
root = bundle.resolve(strict=True)
widget = root / "Contents" / "PlugIns" / "BitChordWidget.appex"
require(widget.is_dir() and not widget.parent.is_symlink(), "missing or linked widget plug-in directory")
for directory in (sys.argv[3], os.getenv("TMPDIR") or "/tmp"):
    target = Path(directory).resolve()
    require(root != target and root not in target.parents, "output and temporary files must stay outside BitChord.app")
for parent, children, files in os.walk(root, onerror=scan_error):
    for name in children + files:
        item = Path(parent) / name
        if name.lower().endswith(".appex"):
            require(item == widget, "unexpected extension in BitChord.app")
        if item.is_symlink():
            require(not os.path.isabs(os.readlink(item)) and root in item.resolve(strict=True).parents,
                    "bundle link must resolve inside BitChord.app")
        else:
            require(item.is_file() or item.is_dir(), "unsupported file in BitChord.app")
        if name.lower() in ("embedded.mobileprovision", "embedded.provisionprofile"):
            require(item.is_file() and not item.is_symlink(), "invalid embedded profile")

app, build, executable = inspect(root, "app.bitchord.BitChord")
widget_info, widget_build, widget_executable = inspect(widget, "app.bitchord.BitChord.widget")
require(widget_build == build, "widget build does not match BitChord.app")
revision = app.get("BitChordRevision", "unknown")
require(isinstance(revision, str) and revision.isprintable() and
        widget_info.get("BitChordRevision", "unknown") == revision, "widget revision does not match BitChord.app")
require((root / "Contents/Frameworks/Sparkle.framework/Sparkle").is_file(), "missing Sparkle runtime")
require(app.get("SUVerifyUpdateBeforeExtraction") is True and app.get("SURequireSignedFeed") is True,
        "missing Sparkle update verification settings")
# XcodeGen declares these two fields once as plain, single-line scalars.
# Reject a stale export or ambiguous manifest before granting updater trust.
manifest = Path(sys.argv[4]).read_text(encoding="utf-8")
for field in ("SUFeedURL", "SUPublicEDKey"):
    matches = re.findall(r"(?m)^[ \t]*" + field + r":[ \t]+([^ \t\r\n]+)[ \t]*$", manifest)
    require(len(matches) == 1 and app.get(field) == matches[0], "unexpected Sparkle " + field)
feed = urlsplit(app["SUFeedURL"])
require(feed.scheme == "https" and feed.hostname and feed.username is None and feed.password is None and
        not feed.query and not feed.fragment, "invalid Sparkle feed URL")
try:
    key = base64.b64decode(app["SUPublicEDKey"], validate=True)
except (ValueError, binascii.Error):
    raise SystemExit("Error: invalid Sparkle key encoding")
require(len(key) == 32, "invalid Sparkle key length")
icon = component(app.get("CFBundleIconFile") or "AppIcon")
if not icon.endswith(".icns"):
    icon += ".icns"
require((root / "Contents/Resources" / icon).is_file(), "missing app icon")
print(build, executable, widget_executable, icon, revision, sep="\n")
PY_BUNDLE
}
bundle_info="$(inspect_bundle "$app_source")"
{ IFS= read -r build_version; IFS= read -r executable; IFS= read -r widget_executable; IFS= read -r icon_name; } <<<"$bundle_info"
mkdir -p -- "$output_dir"; output_dir="$(cd -P -- "$output_dir" && pwd -P)"
dmg_name="BitChord-$version-build$build_version-mac-arm64.dmg"
dmg_path="$output_dir/$dmg_name"
check_destination() {
  [[ ! -L "$dmg_path" && ( ! -e "$dmg_path" || -f "$dmg_path" ) ]] || fail "DMG destination must be a regular file: $dmg_path"
  [[ ! -e "$dmg_path" || "$overwrite" -eq 1 ]] || fail "DMG already exists: $dmg_path (pass --overwrite to replace it)"
}
check_destination
[[ -z "$notes_file" || -f "$notes_file" ]] || fail "release notes file does not exist: $notes_file"
[[ -z "$notes_file" || "$publish" -eq 1 || "$create_release" -eq 1 ]] || fail "--notes requires --publish or --create-release"
[[ "$create_release" -eq 0 || -n "$notes_file" ]] || fail "--create-release requires --notes FILE"

for tool in ditto codesign otool install_name_tool sips tiffutil hdiutil create-dmg osascript file lipo; do
  command -v "$tool" >/dev/null 2>&1 || fail "required tool not found: $tool"
done
source_entitlements="$repo_root/AppleApp/BitChord.entitlements"
source_widget_entitlements="$repo_root/AppleApp/BitChordWidget.entitlements"
for source_plist in "$source_entitlements" "$source_widget_entitlements"; do
  [[ -f "$source_plist" && ! -L "$source_plist" ]] || fail 'generate the app and widget entitlements with xcodegen generate --spec AppleApp/project.yml first'
done
if [[ "$publish" -eq 1 || "$create_release" -eq 1 ]]; then
  command -v gh >/dev/null 2>&1 || fail "GitHub CLI (gh) is required for --publish"
  gh auth status >/dev/null 2>&1 || fail "sign in to GitHub CLI first (gh auth login)"
  github_repo="$(cd "$repo_root" && gh repo view --json nameWithOwner --jq '.nameWithOwner')" || fail "could not determine GitHub repository"
  github_repo_url="$(cd "$repo_root" && gh repo view --json url --jq '.url')" || fail "could not determine GitHub repository URL"
  tag="v$version"
  if [[ "$publish" -eq 1 ]]; then
    release_assets="$(gh release view "$tag" --repo "$github_repo" --json assets --jq '.assets[].name')" || fail "GitHub release $tag does not exist; use --create-release for a new release"
    if printf '%s\n' "$release_assets" | grep -Fxq "$dmg_name" && [[ "$replace_asset" -ne 1 ]]; then
      fail "release already has $dmg_name; pass --replace-asset to replace it"
    fi
  elif gh release view "$tag" --repo "$github_repo" >/dev/null 2>&1; then
    fail "GitHub release $tag already exists; use --publish to add or update its asset"
  fi
fi

background_source="$repo_root/artwork/cover-exports/DMG-background.png"
[[ -f "$background_source" ]] || fail "DMG background not found: $background_source"

tmp_parent="$(cd -P -- "${TMPDIR:-/tmp}" && pwd -P)"
stage="$(mktemp -d "$tmp_parent/bitchord-dmg.XXXXXX")"
mounted_device=""; mountpoint=""
cleanup() {
  if [[ -n "$mounted_device" ]]; then hdiutil detach "$mounted_device" -quiet >/dev/null 2>&1 || true; fi
  rm -rf "$stage"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
mkdir -p "$stage/payload"
ditto "$app_source" "$stage/payload/BitChord.app"
app="$stage/payload/BitChord.app"
staged_info="$(inspect_bundle "$app")"
[[ "$staged_info" == "$bundle_info" ]] || fail 'app metadata changed while copying the export'
widget="$app/Contents/PlugIns/BitChordWidget.appex"
icon_source="$app/Contents/Resources/$icon_name"
rw_image="$stage/BitChord-$version-rw.dmg"
created_image="$stage/BitChord-$version-created.dmg"
candidate="$stage/BitChord-$version.dmg"
safe_entitlements="$stage/ad-hoc-entitlements.plist"
widget_entitlements="$stage/widget-ad-hoc-entitlements.plist"

printf 'Preparing BitChord %s (build %s) as an unsigned, ad-hoc package…\n' "$version" "$build_version"
# Use only the generated project permissions. Never decode a personal signing
# profile into a temporary file or inherit new privileges without reviewing them.
check_entitlements() {
  python3 -I - "$@" <<'PY_ENTITLEMENTS'
from pathlib import Path
import plistlib
import sys

role, source, destination, *signed = sys.argv[1:]
sandbox = "com.apple.security.app-sandbox"
allowed = {sandbox}
if role == "app":
    allowed.update(("com.apple.security.network.client", "com.apple.security.files.user-selected.read-write"))

def read(path):
    with Path(path).open("rb") as data:
        values = plistlib.load(data)
    if not isinstance(values, dict):
        raise SystemExit("Error: invalid " + role + " entitlement plist")
    return values

expected = read(source)
if not signed:
    for key in ("com.apple.developer.ubiquity-kvstore-identifier", "com.apple.security.application-groups"):
        if key in expected:
            del expected[key]
            print("Dropped " + key + " for the ad-hoc " + role + ".")
if (set(expected) != allowed or any(type(value) is not bool for value in expected.values())
        or (role == "widget" and not expected[sandbox])):
    raise SystemExit("Error: unexpected " + role + " entitlements. Review AppleApp/project.yml and regenerate.")
if signed:
    actual = read(destination)
    if actual != expected or any(type(value) is not bool for value in actual.values()):
        raise SystemExit("Error: signed " + role + " entitlements differ from the reviewed settings")
else:
    if not expected[sandbox]:
        print("Warning: the generated macOS app settings disable App Sandbox.", file=sys.stderr)
    with Path(destination).open("xb") as output:
        plistlib.dump(expected, output)
PY_ENTITLEMENTS
}
check_entitlements app "$source_entitlements" "$safe_entitlements"
check_entitlements widget "$source_widget_entitlements" "$widget_entitlements"

# Strip both profile formats only from the private staging copy.
find "$app" \( -iname embedded.provisionprofile -o -iname embedded.mobileprovision \) -type f -delete
# A partial list from a failed process substitution would silently skip nested code.
find "$app/Contents" -depth \( -name '*.appex' -o -name '*.framework' -o -name '*.xpc' -o -name '*.app' \) -print0 \
  > "$stage/bundles" || fail 'could not enumerate nested code bundles'
find "$app/Contents" -type f -name '*.dylib' -print0 > "$stage/dylibs" || fail 'could not enumerate dylibs'
while IFS= read -r -d '' code_bundle; do
  codesign --remove-signature "$code_bundle" >/dev/null 2>&1 || true
done < "$stage/bundles"
codesign --remove-signature "$app" >/dev/null 2>&1 || true

load_commands="$(otool -l "$app/Contents/MacOS/$executable")"
if [[ "$load_commands" != *'@executable_path/../Frameworks'* ]]; then
  install_name_tool -add_rpath '@executable_path/../Frameworks' "$app/Contents/MacOS/$executable"
fi

# Sign standalone dylibs first, then named nested code deepest-first, then
# remaining bundles and the containing app. Bundle executables are signed as
# part of their enclosing code bundle. No --deep signing: each nested bundle
# gets its own seal.
while IFS= read -r -d '' binary; do
  kind="$(file -b "$binary")"
  if [[ "$kind" == *Mach-O* ]]; then
    codesign --force --sign - --timestamp=none "$binary"
  fi
done < "$stage/dylibs"
sign_nested() {
  local bundle="$1" entitlements="${2:-}"
  [[ -e "$bundle" ]] || return 0
  if [[ -n "$entitlements" ]]; then
    codesign --force --sign - --timestamp=none --entitlements "$entitlements" "$bundle"
  else
    codesign --force --sign - --timestamp=none "$bundle"
  fi
}
sparkle="$app/Contents/Frameworks/Sparkle.framework/Versions/B"
sign_nested "$sparkle/XPCServices/Downloader.xpc"
sign_nested "$sparkle/XPCServices/Installer.xpc"
sign_nested "$sparkle/Autoupdate"
sign_nested "$sparkle/Updater.app"
sign_nested "$app/Contents/Frameworks/Sparkle.framework"
sign_nested "$app/Contents/Frameworks/BitChordShared.framework"
sign_nested "$app/Contents/Frameworks/NativeCoreFFI.framework"
sign_nested "$app/Contents/PlugIns/BitChordWidget.appex" "$widget_entitlements"
while IFS= read -r -d '' code_bundle; do
  case "$code_bundle" in
    "$app/Contents/Frameworks/Sparkle.framework"|"$app/Contents/Frameworks/BitChordShared.framework"|"$app/Contents/Frameworks/NativeCoreFFI.framework"|"$app/Contents/PlugIns/BitChordWidget.appex"|*/Sparkle.framework/Versions/B/XPCServices/Downloader.xpc|*/Sparkle.framework/Versions/B/XPCServices/Installer.xpc|*/Sparkle.framework/Versions/B/Autoupdate|*/Sparkle.framework/Versions/B/Updater.app) ;;
    *.appex) fail 'unexpected extension in staged copy' ;;
    *) sign_nested "$code_bundle" ;;
  esac
done < "$stage/bundles"
codesign --force --sign - --timestamp=none --entitlements "$safe_entitlements" "$app"
codesign --verify --deep --strict "$app"
lipo -verify_arch arm64 "$app/Contents/MacOS/$executable"
lipo -verify_arch arm64 "$widget/Contents/MacOS/$widget_executable"
lipo -verify_arch arm64 "$app/Contents/Frameworks/Sparkle.framework/Sparkle"
verify_signature() {
  local role="$1" bundle="$2" expected="$3" signature_info
  signature_info="$(codesign -dv --verbose=4 "$bundle" 2>&1)"
  grep -Fxq 'Signature=adhoc' <<<"$signature_info" || fail "staged $role is not ad-hoc signed"
  grep -Fxq 'TeamIdentifier=not set' <<<"$signature_info" || fail "ad-hoc $role unexpectedly has a Team ID"
  if grep -E '^CodeDirectory .*flags=.*\(.*runtime' <<<"$signature_info" >/dev/null; then
    fail "ad-hoc $role unexpectedly enables the hardened runtime"
  fi
  if grep -q '^Authority=' <<<"$signature_info"; then fail "ad-hoc $role unexpectedly has a signing authority"; fi
  codesign -d --entitlements :- "$bundle" > "$stage/$role-signed.plist" 2>/dev/null
  check_entitlements "$role" "$expected" "$stage/$role-signed.plist" signed
}
verify_signature app "$app" "$safe_entitlements"
verify_signature widget "$widget" "$widget_entitlements"

# Finder uses a 2x TIFF representation on Retina. Keep the source artwork intact.
# Preserve both requested PNG renditions, then convert them to TIFF because
# tiffutil's HiDPI combiner consumes TIFF representations.
sips -z 512 768 -s format png "$background_source" --out "$stage/dmg-background-1x.png" >/dev/null
cp "$background_source" "$stage/dmg-background-2x.png"
sips -s format tiff "$stage/dmg-background-1x.png" --out "$stage/dmg-background-1x.tiff" >/dev/null
sips -s format tiff "$stage/dmg-background-2x.png" --out "$stage/dmg-background-2x.tiff" >/dev/null
tiffutil -cathidpicheck "$stage/dmg-background-1x.tiff" "$stage/dmg-background-2x.tiff" -out "$stage/dmg-background.tiff" >/dev/null

# Use a read/write staging image so the Finder layout can be saved and loaded
# again from its .DS_Store before making the compressed, read-only distribution.
volume_mountpoint="/Volumes/BitChord $version"
check_mountpoint() {
  [[ ! -e "$volume_mountpoint" && ! -L "$volume_mountpoint" ]] || fail "a BitChord volume already occupies: $volume_mountpoint"
}
check_mountpoint
create-dmg \
  --overwrite \
  --volname "BitChord $version" \
  --background "$stage/dmg-background.tiff" \
  --volicon "$icon_source" \
  --window-pos 200 120 \
  --window-size 768 540 \
  --text-size 13 \
  --icon-size 128 \
  --icon "BitChord.app" 192 311 \
  --hide-extension "BitChord.app" \
  --app-drop-link 576 311 \
  --hdiutil-quiet \
  "$created_image" "$stage/payload"

hdiutil convert "$created_image" -format UDRW -o "$rw_image" >/dev/null

check_mountpoint
attach_output="$(hdiutil attach -readwrite "$rw_image")"
mounted_device="$(printf '%s\n' "$attach_output" | awk '/^\/dev\// {print $1; exit}')"
mountpoint="$(printf '%s\n' "$attach_output" | awk '/\/Volumes\// { sub(/^.*\/Volumes\//, "/Volumes/"); print; exit }')"
[[ -n "$mounted_device" && "$mountpoint" == "$volume_mountpoint" ]] || fail 'writable DMG did not mount at the expected Finder path'
osascript - "$version" "$mountpoint" <<'APPLESCRIPT'
on run argv
  set volumeName to "BitChord " & item 1 of argv
  set mountPath to item 2 of argv
  tell application "Finder"
    set mountedDisk to disk volumeName
    open mountedDisk
    delay 1
    set targetWindow to container window of mountedDisk
    set current view of targetWindow to icon view
    set toolbar visible of targetWindow to false
    set statusbar visible of targetWindow to false
    set pathbar visible of targetWindow to false
    try
      set sidebar width of targetWindow to 0
    end try
    set bounds of targetWindow to {200, 120, 968, 660}
    set icon size of icon view options of targetWindow to 128
    set text size of icon view options of targetWindow to 13
    set position of item "BitChord.app" of mountedDisk to {192, 311}
    set position of item "Applications" of mountedDisk to {576, 311}
    close targetWindow
    delay 2
    open mountedDisk
    delay 1
    set targetWindow to container window of mountedDisk
    set measuredBounds to bounds of targetWindow
    set measuredToolbar to toolbar visible of targetWindow
    set measuredStatus to statusbar visible of targetWindow
    set measuredPath to pathbar visible of targetWindow
    set measuredSidebarWidth to sidebar width of targetWindow
    if (item 3 of measuredBounds) - (item 1 of measuredBounds) is not equal to 768 then error "Finder did not restore a 768-point content window"
    if (item 4 of measuredBounds) - (item 2 of measuredBounds) is not equal to 540 then error "Finder did not restore the title-bar-adjusted 540-point frame"
    if measuredToolbar or measuredStatus or measuredPath or measuredSidebarWidth is not equal to 0 then error "Finder restored a visible toolbar, status bar, path bar, or sidebar"
    close targetWindow
    return "Finder .DS_Store readback: bounds=" & (measuredBounds as text) & ", toolbar=false, statusbar=false, pathbar=false, sidebarWidth=" & measuredSidebarWidth
  end tell
end run
APPLESCRIPT
# The close/open round-trip above reads back Finder's persisted window state.
# Confirm the saved directory entry exists before detaching the disk image.
[[ -f "$mountpoint/.DS_Store" ]] || fail 'Finder did not save a .DS_Store layout'
hdiutil detach "$mounted_device" -quiet
mounted_device=""
hdiutil convert "$rw_image" -format UDZO -imagekey zlib-level=9 -o "$candidate" >/dev/null
hdiutil verify "$candidate" >/dev/null
check_destination
if [[ "$overwrite" -eq 1 ]]; then
  mv -f "$candidate" "$dmg_path"
else
  mv -n "$candidate" "$dmg_path"
fi
[[ ! -e "$candidate" && -f "$dmg_path" && ! -L "$dmg_path" ]] || fail 'DMG could not be placed at the requested destination'
printf 'Created and verified: %s\n' "$dmg_path"

if [[ "$publish" -eq 1 ]]; then
  tag="v$version"
  if [[ "$replace_asset" -eq 1 ]]; then printf 'This will replace %s on GitHub release %s.\n' "$dmg_name" "$tag";
  else printf 'This will add %s to GitHub release %s.\n' "$dmg_name" "$tag"; fi
  read -r -p 'Continue? [y/N] ' answer
  [[ "$answer" == "y" || "$answer" == "Y" ]] || fail 'publishing cancelled'
  if [[ "$replace_asset" -eq 1 ]]; then gh release upload "$tag" "$dmg_path" --repo "$github_repo" --clobber
  else gh release upload "$tag" "$dmg_path" --repo "$github_repo"; fi
  if [[ -n "$notes_file" ]]; then gh release edit "$tag" --repo "$github_repo" --notes-file "$notes_file"; fi
  printf 'Updated GitHub release: %s/releases/tag/%s\n' "$github_repo_url" "$tag"
elif [[ "$create_release" -eq 1 ]]; then
  tag="v$version"
  printf 'This will create and publish GitHub release %s with the DMG and supplied notes.\n' "$tag"
  read -r -p 'Continue? [y/N] ' answer
  [[ "$answer" == "y" || "$answer" == "Y" ]] || fail 'publishing cancelled'
  gh release create "$tag" "$dmg_path" --repo "$github_repo" --verify-tag --title "BitChord $version" --notes-file "$notes_file"
  printf 'Created GitHub release: %s/releases/tag/%s\n' "$github_repo_url" "$tag"
fi
