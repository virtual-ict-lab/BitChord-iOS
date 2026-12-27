"""Exercise the Automix checker's decisions without a media library or compiler."""
import os
from pathlib import Path
import subprocess
import tempfile
import unittest


SCRIPT = Path(__file__).with_name("check-automix.sh")
FAKE_CARGO = r"""#!/usr/bin/env python3
import os
import sys
args = sys.argv[1:]
assert "--locked" in args
defect = os.environ["DEFECT"]
passed = 0
if "--ignored" in args:
    assert "tests::automix_corpus_scorecard" in args and "--exact" in args
    if defect == "private":
        print("private-library-metadata")
        sys.exit(1)
    if defect != "no-scorecard":
        passed = 1
        effects = {"budget": "38", "invalid": "unknown"}.get(defect, "36")
        pairs = "49" if defect == "count" else "50"
        print(f"automix scorecard: usable 49/{pairs}, median fade 8.00s, effects {effects}/{pairs}, min fade 3.00s, min non-DropCut fade 3.00s, bridged 5/{pairs}")
        distance = {"long": "12.1", "partial": "NaN"}.get(defect, "11.0")
        print(f"automix edges: discarded out median 1.0s max {distance}s, in median 1.5s max 10.0s, cold endings 1, clipped final chords 0")
elif "playback_regions::tests::" in args:
    if defect != "no-regions":
        print("test playback_regions::tests::fixture ... ok")
        passed = 1
else:
    assert "--exact" in args
    names = [arg for arg in args if "::tests::" in arg]
    if defect == "missing": names.pop()
    if defect == "none": names.clear()
    for name in names: print(f"test {name} ... ok")
    passed = len(names)
print(f"test result: ok. {passed} passed; 0 failed; 0 ignored; 0 measured; 0 filtered out")
"""


@unittest.skipUnless(os.name == "posix", "requires bash")
class AutomixChecks(unittest.TestCase):
    def run_fixture(self, defect="", corpus=True):
        with tempfile.TemporaryDirectory(prefix="automix checks ") as folder:
            root = Path(folder)
            cargo = root / "cargo"
            cargo.write_text(FAKE_CARGO)
            cargo.chmod(0o700)
            env = dict(PATH=str(root) + os.pathsep + os.environ["PATH"], HOME=folder, DEFECT=defect,
                       AUTOMIX_CORPUS=str(root if corpus else root / "private-library-metadata"))
            result = subprocess.run(["bash", str(SCRIPT)], env=env, text=True,
                                    capture_output=True, timeout=15)
            self.assertNotIn("private-library-metadata", result.stdout + result.stderr)
            return result

    def test_complete_results_are_accepted(self):
        result = self.run_fixture()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("36 of 50", result.stdout)

    def test_missing_corpus_is_visible(self):
        result = self.run_fixture(corpus=False)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("SKIP Automix", result.stdout)

    def test_incomplete_or_failed_checks_stop_the_script(self):
        for defect in ("none", "missing", "no-regions", "no-scorecard", "private",
                       "budget", "invalid", "count", "partial", "long"):
            with self.subTest(defect=defect):
                self.assertNotEqual(self.run_fixture(defect).returncode, 0)


if __name__ == "__main__":
    unittest.main()
