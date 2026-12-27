#!/bin/bash
# Run controller checks on the host Mac, with silent local audio and mocked next replies.
set -euo pipefail
umask 077
app="${1:?Pass the path to a Debug macOS BitChord.app}"
validation_dir="$(mktemp -d "${TMPDIR:-/tmp}/bitchord-queue.XXXXXXXX")"
validation_dir="$(cd -P "$validation_dir" && pwd -P)"
trap 'rm -rf -- "$validation_dir"' EXIT
validation_app="$validation_dir/BitChordQueueValidation.app"
ditto "$app" "$validation_app"
info="$validation_app/Contents/Info.plist"
binary="$validation_app/Contents/MacOS/BitChord"
if [[ -L "$validation_app" || -L "$validation_app/Contents" || -L "$validation_app/Contents/MacOS" ||
      -L "$info" || ! -f "$info" || -L "$binary" || ! -f "$binary" || ! -x "$binary" ]] ||
   [[ "$(/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" "$info")" != app.bitchord.BitChord ||
      "$(/usr/libexec/PlistBuddy -c "Print :BitChordBuildConfiguration" "$info")" != Debug ]]; then
    echo "Queue validation requires a Debug BitChord.app built from the current project spec." >&2
    exit 1
fi
/usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier app.bitchord.BitChord.queuevalidation.run-$RANDOM-$RANDOM" "$info"
codesign --force --deep --sign - "$validation_app" > "$validation_dir/sign.log" 2>&1
source "$(dirname "$0")/verification-home.sh"
prepare_verification_home "$validation_dir"
BITCHORD_QUEUE_VALIDATION_DIR="$validation_dir" \
  "$binary" --verify-queue > "$validation_dir/runtime.log" 2>&1
python3 -I - "$validation_dir/bitchord-queue-runtime.json" <<'PY'
import json
import os
from pathlib import Path
import re
import sys
import tempfile

path = Path(sys.argv[1])
if path.is_symlink() or not path.is_file() or path.stat().st_size > 1 << 20:
    raise SystemExit("Missing or invalid queue results")
report = json.loads(path.read_text(encoding="utf8"))
checks = report.get("checks") if isinstance(report, dict) else None
if not isinstance(checks, dict) or not checks or not all(
    re.fullmatch(r"[A-Za-z0-9_]{1,128}", name) and isinstance(passed, bool)
    for name, passed in checks.items()
):
    raise SystemExit("Invalid queue check results")
failed = [name for name, passed in checks.items() if not passed]
passed = report.get("passed") is True and not failed
# Only the typed check summary leaves the private working directory. Raw app
# and signing logs are never published, including on failure.
if os.environ.get("GITHUB_ACTIONS") == "true" and os.environ.get("GITHUB_OUTPUT"):
    with tempfile.NamedTemporaryFile(mode="w", prefix="queue-", suffix=".json",
                                     dir=os.environ["RUNNER_TEMP"], delete=False) as out:
        json.dump({"checks": checks, "passed": passed}, out, sort_keys=True)
    with open(os.environ["GITHUB_OUTPUT"], "a", encoding="utf8") as output:
        print(f"report={out.name}", file=output)
if not passed:
    raise SystemExit(f"Queue runtime checks failed: {failed}")
print(f"PASS {len(checks)} Mac controller/runtime checks")
PY
