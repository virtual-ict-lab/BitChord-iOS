"""Offline checks for private build/test directories, without loading an Apple app."""
import concurrent.futures
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest


HERE = Path(__file__).resolve().parent


@unittest.skipUnless(os.name == "posix", "requires POSIX shell scripts")
class ValidationIsolationTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory(prefix="bitchord checks ")
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.output = self.root / "workflow-output"
        self.outside = self.root / "original home"
        self.outside.mkdir()
        self.sentinel = self.outside / "keep"
        self.sentinel.write_text("original")
        self.env = {
            "PATH": f"{self.root}{os.pathsep}{os.environ['PATH']}",
            "TMPDIR": str(self.root), "RUNNER_TEMP": str(self.root),
            "GITHUB_OUTPUT": str(self.output), "GITHUB_ACTIONS": "true",
            **{key: str(self.outside) for key in ("HOME", "CFFIXED_USER_HOME", "XDG_DATA_HOME",
                                                   "XDG_CONFIG_HOME", "XDG_CACHE_HOME")},
        }

    def tool(self, name, body):
        path = self.root / name
        path.write_text("#!/bin/bash\nset -eu\n" + body + "\n")
        path.chmod(0o700)
        return path

    def run_queue(self, data, configuration="Debug"):
        self.tool("PlistBuddy", """
case "$2" in
    "Print :BitChordBuildConfiguration") printf '%s\\n' "$CONFIGURATION" ;;
    "Print :CFBundleIdentifier") echo app.bitchord.BitChord ;;
    "Set :CFBundleIdentifier app.bitchord.BitChord.queuevalidation.run-"*) ;;
    *) exit 1 ;;
esac
""")
        self.tool("codesign", "echo private-signature-log")
        self.tool("ditto", """
mkdir -p "$2/Contents/MacOS"
cp "$1" "$2/Contents/MacOS/BitChord"
touch "$2/Contents/Info.plist"
""")
        bundle = self.tool("AppProbe", """
echo private-runtime-log
touch "$RUNNER_TEMP/started"
test "$1" = --verify-queue
test "$HOME" = "$BITCHORD_QUEUE_VALIDATION_DIR/home"
test "$CFFIXED_USER_HOME" = "$HOME"
printf '%s' "$FIXTURE" > "$BITCHORD_QUEUE_VALIDATION_DIR/bitchord-queue-runtime.json"
""")
        script = self.root / "check.sh"
        (self.root / "verification-home.sh").write_bytes((HERE / "verification-home.sh").read_bytes())
        script.write_text((HERE / "check-queue-runtime.sh").read_text().replace(
            "/usr/libexec/PlistBuddy", "PlistBuddy"
        ))
        run = subprocess.run(["bash", str(script), str(bundle)], capture_output=True, text=True,
                             env={**self.env, "FIXTURE": json.dumps(data), "CONFIGURATION": configuration}, timeout=15)
        self.assertFalse(list(self.root.glob("bitchord-queue.*")))
        self.assertNotIn("private-", run.stdout + run.stderr)
        return run

    def report(self):
        key, filename = self.output.read_text().strip().split("=", 1)
        self.assertEqual(key, "report")
        path = Path(filename)
        self.assertEqual(path.parent.resolve(), self.root.resolve())
        self.assertEqual(path.stat().st_mode & 0o077, 0)
        return json.loads(path.read_text())

    def test_only_typed_results_are_published(self):
        data = {"passed": True, "checks": {"local_audio_loaded": True}}
        run = self.run_queue({**data, "diagnostics": "private-data"})
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertEqual(self.report(), data)

    def test_unrecognized_and_release_builds_cannot_launch(self):
        for kind in ("Release", "", "NotDebug"):
            with self.subTest(kind=kind):
                run = self.run_queue({"passed": True, "checks": {"ok": True}}, configuration=kind)
                self.assertNotEqual(run.returncode, 0)
                self.assertFalse((self.root / "started").exists())
                self.assertFalse(self.output.exists())

    def test_failed_check_overrides_the_summary(self):
        run = self.run_queue({"passed": True, "checks": {"local_audio_loaded": False}})
        self.assertNotEqual(run.returncode, 0)
        self.assertFalse(self.report()["passed"])

    def test_unstructured_data_is_not_published(self):
        for values in ({}, {"name": 1}, {"name": "false"}, {"name\ntext": True}):
            with self.subTest(values=values):
                self.assertNotEqual(self.run_queue({"passed": True, "checks": values}).returncode, 0)
                self.assertFalse(self.output.exists())

    def test_diagnostics_and_preferences_use_a_private_home(self):
        self.tool("xcrun", r"""
while test "$#" -gt 0; do
  if [ "$1" = "-o" ]; then
    cat > "$2" <<'PROBE'
#!/bin/bash
set -eu
work="$(cd -P "$(dirname "$0")" && pwd -P)"
test "$HOME" = "$work/home"
test -d "$HOME"
test "$CFFIXED_USER_HOME" = "$HOME"
test "$XDG_CONFIG_HOME" = "$HOME/.config"
test "$XDG_DATA_HOME" = "$HOME/.local/share"
test "$XDG_CACHE_HOME" = "$HOME/.cache"
echo fixture > "$HOME/diagnostics"
PROBE
    chmod 700 "$2"
    exit 0
  fi
  shift
done
exit 2
""")
        for name in ("downloads", "headphones", "routing", "queue", "playback-settings",
                     "accounts", "auth", "lyrics", "versions", "search", "mirrors", "moods",
                     "canvas", "compute-video", "source-bridge", "player-js", "playback", "memory",
                     "session-restore", "signin-live", "signin-webview"):
            with self.subTest(name=name):
                run = subprocess.run(["bash", str(HERE / f"check-{name}.sh")], cwd=HERE.parent,
                                     capture_output=True, text=True, env=self.env, timeout=15)
                self.assertEqual(run.returncode, 0, run.stderr)
                self.assertEqual(self.sentinel.read_text(), "original")
                self.assertEqual(list(self.outside.iterdir()), [self.sentinel])
                self.assertFalse(list(self.root.rglob("diagnostics")))

    def test_parallel_model_checks_get_their_own_loopback_fixture(self):
        scripts = self.root / "scripts"
        models = scripts / "models-verify"
        models.mkdir(parents=True)
        (models / "fixture.py").write_bytes((HERE / "models-verify/fixture.py").read_bytes())
        (scripts / "verification-home.sh").write_bytes((HERE / "verification-home.sh").read_bytes())
        script = scripts / "check-models.sh"
        script.write_text((HERE / "check-models.sh").read_text().replace("/usr/bin/aa ", "mock_aa "))
        self.tool("mock_aa", r"""printf '%s' "$ID" > "$7" """)
        self.tool("xcrun", r"""
while [ "$#" -gt 0 ]; do
  if [ "$1" = "-o" ]; then
    cat > "$2" <<'PROBE'
#!/bin/bash
set -eu
[[ "$MODELS_FIXTURE" =~ ^http://127\.0\.0\.1:[0-9]+$ ]]
test "$MODELS_LIVE" = 0
test "$CFFIXED_USER_HOME" = "$HOME"
test "$(curl --noproxy '*' -sf --max-time 5 "$MODELS_FIXTURE/coreml.aar")" = "$ID"
PROBE
    chmod 700 "$2"
    exit 0
  fi
  shift
done
exit 2
""")

        def perform(identifier):
            return subprocess.run(["bash", str(script)], env={**self.env, "ID": identifier},
                                  capture_output=True, text=True, timeout=35)

        with concurrent.futures.ThreadPoolExecutor(2) as pool:
            for run in pool.map(perform, ["first", "second"]):
                self.assertEqual(run.returncode, 0, run.stderr)
        self.assertFalse(list(self.root.rglob("coreml.aar")))

    def test_parallel_compiles_preserve_existing_files(self):
        self.tool("xcrun", r"""
if [ "$1" = "--show-sdk-path" ]; then echo "sdk"; exit 0; fi
while test "$#" -gt 0; do
  if [ "$1" = "-o" ]; then
    printf '%s\n' '#!/bin/bash' 'exit 0' > "$2"
    chmod 700 "$2"
    exit 0
  fi
  shift
done
exit 2
""")
        def perform(script):
            return subprocess.run(["bash", str(script)], cwd=HERE.parent, env=self.env,
                                  capture_output=True, text=True, timeout=15)
        for label in ("signin", "signin-live", "player-layout"):
            old = self.root / ("bitchord-" + label + "-check")
            old.mkdir()
            sentinel = old / "keep"
            sentinel.write_text("original")
            with concurrent.futures.ThreadPoolExecutor(3) as pool:
                for run in pool.map(perform, [HERE / f"check-{label}.sh"] * 3):
                    self.assertEqual(run.returncode, 0, run.stderr)
            self.assertEqual(sentinel.read_text(), "original")
            self.assertFalse(list(self.root.glob(old.name + ".*")))


if __name__ == "__main__":
    unittest.main()
