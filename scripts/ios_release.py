"""Publish only the verified unsigned iOS artifact from this main-branch run."""
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import subprocess
import sys
from zipfile import ZipFile

REPO = "virtual-ict-lab/BitChord-iOS"
BASE = f"https://github.com/{REPO}/releases/"
PLISTS = ("Payload/BitChord.app/Info.plist",
          "Payload/BitChord.app/PlugIns/BitChordWidget.appex/Info.plist")
SPEC = Path("AppleApp/project.yml")
README = Path("README.md")
BUILD = r'(?m)^(    CURRENT_PROJECT_VERSION: ")([1-9][0-9]*)"$'


def project(text):
    version, = re.findall(r'(?m)^    MARKETING_VERSION: "(\d+\.\d+\.\d+)"$', text)
    (_, number), = re.findall(BUILD, text)
    return version, int(number)


def bump(text, build):
    if project(text)[1] != build:
        raise ValueError("Unexpected build number")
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
    return hashlib.sha256(path.read_bytes()).hexdigest()


def verify(folder, version, build, sha):
    ipa = folder / f"BitChord-{version}-build{build}-ios-unsigned.ipa"
    checksum, source = folder / "SHA256.txt", folder / "SOURCE_COMMIT.txt"
    files = [ipa, checksum, source]
    if set(folder.iterdir()) != set(files) or source.read_text().strip() != sha:
        raise ValueError("Unexpected files or source commit")
    if checksum.read_text().strip() != f"{digest(ipa)}  {ipa.name}":
        raise ValueError("IPA checksum mismatch")
    with ZipFile(ipa) as z:
        if z.testzip() or any(n.endswith((".mobileprovision", ".provisionprofile")) for n in z.namelist()):
            raise ValueError("Damaged IPA or embedded provisioning profile")
        for name in PLISTS:
            p = plistlib.loads(z.read(name))
            if (p["CFBundleShortVersionString"] != version or str(p["CFBundleVersion"]) != str(build)
                    or p.get("BitChordRevision") != sha[:12] or p.get("BitChordFriendsServiceURL")):
                raise ValueError(f"Unexpected version, revision or Friends endpoint in {name}")
    return files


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
        notes = (f"[署名なし IPA をダウンロード]({BASE}download/{tag}/{files[0].name}) · "
                 f"[SHA-256]({BASE}download/{tag}/SHA256.txt)\n\n"
                 "iOS 18 / iPadOS 18 以降に対応しています。インストールには署名が必要です。\n\n"
                 f"[ソースコード](https://github.com/{REPO}/tree/{sha}) · "
                 f"[ビルド記録](https://github.com/{REPO}/actions/runs/{os.environ['GITHUB_RUN_ID']})")
        current = api("releases", "-f", f"tag_name={tag}", "-f", f"target_commitish={sha}",
                      "-f", f"name=BitChord iOS {version} (Build {build})",
                      "-f", f"body={notes}", "-F", "draft=true")
    if current["target_commitish"] != sha or current["prerelease"]:
        raise ValueError("Release belongs to a different source or channel")
    expected = {p.name: "sha256:" + digest(p) for p in files}
    def assets(r):
        return {a["name"]: a.get("digest") for a in r["assets"]}
    path = f"releases/{current['id']}"
    if current["draft"]:
        existing = assets(current)
        if not existing.items() <= expected.items():
            raise ValueError("Conflicting draft assets")
        for file in files:
            if file.name not in existing:
                run("gh", "release", "upload", tag, str(file), "--repo", REPO)
        if assets(api(path)) != expected:
            raise ValueError("GitHub asset verification failed")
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
    README.write_text(updated, encoding="utf-8")
    SPEC.write_text(bump(spec, build), encoding="utf-8")
    run("git", "add", "--", str(README), str(SPEC))
    run("git", "-c", "user.name=github-actions[bot]", "-c",
        "user.email=41898282+github-actions[bot]@users.noreply.github.com",
        "commit", "-m", f"Link iOS build {build} and prepare build {build + 1}")
    publish(files, version, build, sha)
    run("git", "push", "origin", "HEAD:refs/heads/main")


if __name__ == "__main__":
    main()
