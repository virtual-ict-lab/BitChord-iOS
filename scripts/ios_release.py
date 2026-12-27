"""Publish only the verified unsigned iOS artifact from this main-branch run."""
from datetime import datetime, timezone
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import stat
import subprocess
import sys
import unicodedata
from zipfile import ZipFile

REPO = "virtual-ict-lab/BitChord-iOS"
BASE = f"https://github.com/{REPO}/releases/"
PLISTS = ("Payload/BitChord.app/Info.plist",
          "Payload/BitChord.app/PlugIns/BitChordWidget.appex/Info.plist")
SPEC = Path("AppleApp/project.yml")
README = Path("README.md")
SOURCE = Path("sidestore.json")
RAW = f"https://raw.githubusercontent.com/{REPO}/main/"
BUNDLE = "app.bitchord.BitChord"
BUILD = r'(?m)^(    CURRENT_PROJECT_VERSION: ")([1-9][0-9]*)"$'


def project(text):
    version, = re.findall(r'(?m)^    MARKETING_VERSION: "(\d+\.\d+\.\d+)"$', text)
    (_, number), = re.findall(BUILD, text)
    return version, int(number)


def bump(text, build):
    if project(text)[1] != build:
        raise ValueError("Unexpected build number")
    # SideStore compares CFBundleShortVersionString for non-notarized apps.
    version = project(text)[0]
    prefix, patch = version.rsplit(".", 1)
    text = text.replace(f'MARKETING_VERSION: "{version}"', f'MARKETING_VERSION: "{prefix}.{int(patch)+1}"')
    return re.sub(BUILD, lambda m: f'{m[1]}{build + 1}"', text)


def readme(text, version, build):
    old, number = re.search(re.escape(BASE) + r"download/v(\d+\.\d+\.\d+)-build(\d+)/", text).groups()
    old_tag = f"v{old}-build{number}"
    tag = f"v{version}-build{build}"
    old_file = f"BitChord-{old}-build{number}-ios-unsigned.ipa"
    new_file = f"BitChord-{version}-build{build}-ios-unsigned.ipa"
    for path, replacement, count in [
        (f"download/{old_tag}/{old_file}", f"download/{tag}/{new_file}", 5),
        (f"download/{old_tag}/SHA256.txt", f"download/{tag}/SHA256.txt", 3),
        (f"tag/{old_tag}", f"tag/{tag}", 2),
    ]:
        if text.count(BASE + path) != count:
            raise ValueError(f"Check README links for {path}")
        text = text.replace(BASE + path, BASE + replacement)
    text = text.replace(f"{old} · Build {number}", f"{version} · Build {build}")
    text = text.replace(f"version {old} (Build {number})", f"version {version} (Build {build})")
    return re.sub(rf"Build {number}\b", f"Build {build}", text)


def digest(path):
    value = hashlib.sha256()
    with path.open("rb") as handle:
        for chunk in iter(lambda: handle.read(1024 * 1024), b""):
            value.update(chunk)
    return value.hexdigest()


def verify_members(archive):
    """Check the IPA received by the publisher, including names on case-insensitive volumes."""
    seen = set()
    for item in archive.infolist():
        name = item.filename
        path = name[:-1] if item.is_dir() else name
        parts = path.split("/")
        key = unicodedata.normalize("NFC", path.casefold())
        mode = stat.S_IFMT(item.external_attr >> 16)
        if (name != item.orig_filename or not path.isprintable() or "\\" in path or ":" in path
                or any(p in ("", ".", "..") for p in parts) or key in seen
                or mode not in (0, stat.S_IFDIR if item.is_dir() else stat.S_IFREG)
                or (name != "Payload/" and not name.startswith("Payload/BitChord.app/"))):
            raise ValueError("Unexpected, linked or ambiguous IPA member")
        seen.add(key)
        for i, part in enumerate(parts[2:], start=2):
            lower = part.lower()
            if (lower.endswith((".mobileprovision", ".provisionprofile", ".p8", ".p12", ".pfx"))
                    or lower == ".env" or lower.startswith(".env.")):
                raise ValueError("Signing material or private settings in IPA")
            if lower.endswith((".app", ".appex", ".xpc")) and not (
                    i == 3 and parts[2:4] == ["PlugIns", "BitChordWidget.appex"]):
                raise ValueError("Unexpected application or extension in IPA")
    if archive.testzip():
        raise ValueError("Damaged IPA")


def verify_bundles(archive, version, build, sha):
    minimum, = re.findall(r'(?m)^    iOS: "([0-9]+(?:\.[0-9]+){1,2})"$', SPEC.read_text(encoding="utf-8"))
    for name, executable, suffix in zip(PLISTS, ("BitChord", "BitChordWidget"), ("", ".widget")):
        try:
            p = plistlib.loads(archive.read(name))
            binary = archive.getinfo(name.rsplit("/", 1)[0] + "/" + executable)
        except (KeyError, plistlib.InvalidFileException) as error:
            raise ValueError(f"Missing executable or bad metadata for {executable}") from error
        mode = binary.external_attr >> 16
        if not (stat.S_ISREG(mode) and mode & 0o111 and binary.file_size):
            raise ValueError(f"Invalid packaged executable for {executable}")
        if (not isinstance(p, dict) or p.get("CFBundleIdentifier") != BUNDLE + suffix
                or p.get("CFBundleExecutable") != executable or p.get("MinimumOSVersion") != minimum
                or p.get("DTPlatformName") != "iphoneos" or p.get("CFBundleSupportedPlatforms") != ["iPhoneOS"]
                or p.get("CFBundleShortVersionString") != version or str(p.get("CFBundleVersion")) != str(build)
                or p.get("BitChordRevision") != sha[:12] or p.get("BitChordFriendsServiceURL")):
            raise ValueError(f"Unexpected bundle, version, revision or Friends endpoint in {name}")
        if suffix:
            extension = p.get("NSExtension")
            if not isinstance(extension, dict) or extension.get("NSExtensionPointIdentifier") != "com.apple.widgetkit-extension":
                raise ValueError("Unexpected WidgetKit extension")
        elif not isinstance(p.get("UIBackgroundModes"), list) or "audio" not in p["UIBackgroundModes"]:
            raise ValueError("Missing background audio mode")


def verify(folder, version, build, sha):
    ipa = folder / f"BitChord-{version}-build{build}-ios-unsigned.ipa"
    checksum, source = folder / "SHA256.txt", folder / "SOURCE_COMMIT.txt"
    files = [ipa, checksum, source]
    if (folder.is_symlink() or set(folder.iterdir()) != set(files)
            or any(p.is_symlink() or not p.is_file() for p in files)
            or source.read_text(encoding="utf-8-sig").strip() != sha):
        raise ValueError("Unexpected files or source commit")
    if checksum.read_text(encoding="utf-8-sig").strip() != f"{digest(ipa)}  {ipa.name}":
        raise ValueError("IPA checksum mismatch")
    with ZipFile(ipa) as z:
        verify_members(z)
        verify_bundles(z, version, build, sha)
    return files


def changes(build):
    path = Path(f"release-notes/ios-build{build}.txt")
    return path.read_text(encoding="utf-8").strip() if path.exists() else f"BitChord iOS · Build {build}"


def sidestore(ipa, version, build, date):
    with ZipFile(ipa) as z:
        app, widget = (plistlib.loads(z.read(name)) for name in PLISTS)
    if (app["CFBundleIdentifier"] != BUNDLE or widget["CFBundleIdentifier"] != BUNDLE + ".widget"
            or app["CFBundleShortVersionString"] != version or str(app["CFBundleVersion"]) != str(build)):
        raise ValueError("Unexpected SideStore app identity")
    privacy = {k: v for info in (app, widget) for k, v in info.items() if k.endswith("UsageDescription")}
    icon = RAW + "AppleApp/Assets.xcassets/AppIcon.appiconset/AppIcon.png"
    entry = dict(version=version, bitChordBuild=build, date=date,
                 localizedDescription=changes(build), minOSVersion=app["MinimumOSVersion"],
                 downloadURL=f"{BASE}download/v{version}-build{build}/{ipa.name}",
                 size=ipa.stat().st_size, sha256=digest(ipa))
    # Unsigned archives have no developer entitlements. SideStore signs on device.
    item = dict(name="BitChord", bundleIdentifier=BUNDLE, developerName="virtual-ict-lab",
                localizedDescription="iPhone・iPad用の音楽プレーヤー。", iconURL=icon,
                appPermissions=dict(entitlements=[], privacy=privacy), versions=[entry])
    return dict(name="BitChord iOS", identifier="app.bitchord.ios.source",
                sourceURL=RAW + SOURCE.name, iconURL=icon, apps=[item], news=[])


def run(*args):
    return subprocess.check_output(args, text=True).strip()


def api(path, *args):
    return json.loads(run("gh", "api", f"repos/{REPO}/{path}", *args))


def publish(files, version, build, sha):
    tag = f"v{version}-build{build}"
    releases = api("releases?per_page=100")
    current = next((r for r in releases if r["tag_name"] == tag), None)
    for r in releases:
        match = re.fullmatch(r"v[0-9.]+-build(\d+)", r["tag_name"])
        if match and r != current and int(match[1]) >= build:
            raise ValueError("A newer or conflicting release already exists")
    if current is None:
        if run("git", "ls-remote", "origin", f"refs/tags/{tag}"):
            raise ValueError("Refusing to reuse an existing tag")
        notes = (f"{changes(build)}\n\n"
                 f"[署名なし IPA をダウンロード]({BASE}download/{tag}/{files[0].name}) · "
                 f"[SHA-256]({BASE}download/{tag}/SHA256.txt)\n\n"
                 "iOS 18 / iPadOS 18 以降に対応しています。インストールには署名が必要です。\n\n"
                 f"[ソースコード](https://github.com/{REPO}/tree/{sha}) · "
                 f"[ビルド記録](https://github.com/{REPO}/actions/runs/{os.environ['GITHUB_RUN_ID']})")
        current = api("releases", "-f", f"tag_name={tag}", "-f", f"target_commitish={sha}",
                      "-f", f"name=BitChord iOS {version} (Build {build})",
                      "-f", f"body={notes}", "-F", "draft=true")
    if current["tag_name"] != tag or current["target_commitish"] != sha or current["prerelease"]:
        raise ValueError("Release belongs to a different source or channel")
    expected = {p.name: "sha256:" + digest(p) for p in files}

    def assets(r):
        entries = {a["name"]: a.get("digest") for a in r["assets"]}
        if len(entries) != len(r["assets"]):
            raise ValueError("Duplicate release assets")
        return entries

    path = f"releases/{current['id']}"
    if current["draft"]:
        existing = assets(current)
        if not existing.items() <= expected.items():
            raise ValueError("Conflicting draft assets")
        for file in files:
            if file.name not in existing:
                run("gh", "release", "upload", tag, str(file), "--repo", REPO)
        # A resumed draft or an upload can outlive a branch update, a new tag,
        # or an edit in the release UI. Re-read before making the files public.
        ready = api(path)
        if (not ready["draft"] or ready["prerelease"] or ready["tag_name"] != tag
                or ready["target_commitish"] != sha or ready["id"] != current["id"]):
            raise ValueError("Draft changed during release preparation")
        if assets(ready) != expected:
            raise ValueError("GitHub asset verification failed")
        ref = f"refs/tags/{tag}"
        existing_tag = run("git", "ls-remote", "--refs", "origin", ref)
        if existing_tag and existing_tag != f"{sha}\t{ref}":
            raise ValueError("Tag points to a different source")
        if api("git/ref/heads/main")["object"]["sha"] != sha:
            raise ValueError("main changed before publication")
        current = api(path, "-X", "PATCH", "-F", "draft=false", "-f", "make_latest=true")
    if current["draft"] or assets(current) != expected or api(f"git/ref/tags/{tag}")["object"]["sha"] != sha:
        raise ValueError("Published assets or tag do not match this build")
    print(current["html_url"])


def main():
    spec = SPEC.read_text(encoding="utf-8")
    version, build = project(spec)
    if sys.argv[1:] == ["version"]:
        print(version)
        return
    if (sys.argv[1:] != ["publish"] or os.environ["GITHUB_REPOSITORY"] != REPO
            or os.environ["GITHUB_REF"] != "refs/heads/main" or os.environ["GITHUB_EVENT_NAME"] != "workflow_dispatch"):
        raise ValueError("Only a manual main-branch run may publish")
    sha = os.environ["GITHUB_SHA"]
    if run("git", "rev-parse", "HEAD") != sha or api("git/ref/heads/main")["object"]["sha"] != sha:
        raise ValueError("main changed during the build. Start a fresh run.")
    files = verify(Path("build/release"), version, build, sha)
    updated = readme(README.read_text(encoding="utf-8"), version, build)
    previous = json.loads(SOURCE.read_text(encoding="utf-8"))["apps"][0]["versions"][0]
    if (tuple(map(int, version.split("."))) <= tuple(map(int, previous["version"].split(".")))
            or build <= previous["bitChordBuild"]):
        raise ValueError("SideStore requires a newer version and build")
    date = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    feed = sidestore(files[0], version, build, date)
    SOURCE.write_text(json.dumps(feed, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    README.write_text(updated, encoding="utf-8")
    SPEC.write_text(bump(spec, build), encoding="utf-8")
    run("git", "add", "--", str(README), str(SPEC), str(SOURCE))
    run("git", "-c", "user.name=github-actions[bot]", "-c",
        "user.email=41898282+github-actions[bot]@users.noreply.github.com",
        "commit", "-m", f"Link iOS build {build} and prepare build {build + 1}")
    publish(files, version, build, sha)
    run("git", "push", "origin", "HEAD:refs/heads/main")


if __name__ == "__main__":
    main()
