#!/usr/bin/env bash
# Exercise the production Library route in a fresh simulator with synthetic month files.
# Requires Xcode and XcodeGen. AXe can apply the simulator accessibility settings.
set -euo pipefail
cd "$(dirname "$0")/.."
out="${1:?pass an output directory for simulator evidence}"
mkdir -p "$out"
work="$(mktemp -d)"
if ! read -r kind runtime < <(xcrun simctl list runtimes -j | python3 -c '
import json,sys
options=[]
for runtime in json.load(sys.stdin)["runtimes"]:
    if ".iOS-" not in runtime["identifier"] or not runtime["isAvailable"]: continue
    for device in runtime.get("supportedDeviceTypes", []):
        name=device["name"]
        if "iPhone" not in name: continue
        priority=next((i for i,part in enumerate(("SE (3rd", "13 mini", "16e", "17e", "iPhone 17", "iPhone 18")) if part in name), 9)
        options.append((priority, "Max" in name, device["identifier"], runtime["identifier"]))
if options: print(*min(options)[2:])'); then
  read -r kind runtime < <(xcrun simctl list devices available -j | python3 -c '
import json,sys
print(*next((d["deviceTypeIdentifier"],r) for r,ds in json.load(sys.stdin)["devices"].items()
            if ".iOS-" in r for d in ds if "iPhone" in d["name"]))')
fi
phone="$(xcrun simctl create AnnualReplay "$kind" "$runtime")"
cleanup() {
  local status=$?
  if [[ -n "${watcher:-}" ]]; then kill "$watcher" 2>/dev/null || true; fi
  if [[ $status != 0 ]]; then
    if [[ -n "${CM_BUILD_ID:-}" && -d "$work/build/Build/Products/Debug-iphonesimulator/BitChord.app" ]]; then
      ditto -c -k --keepParent "$work/build/Build/Products/Debug-iphonesimulator/BitChord.app" "$out/simulator-app.zip" || true
    fi
    xcrun simctl io "$phone" screenshot "$out/failure-screen.png" || true
  fi
  xcrun simctl delete "$phone"
  rm -rf -- "$work"
}
trap cleanup EXIT
echo "Testing $kind / $runtime"
xcrun simctl boot "$phone"
xcrun simctl bootstatus "$phone" -b
app="${REPLAY_SIM_APP:-}"
if [[ -z "$app" ]]; then
  xcodegen generate --spec AppleApp/project.yml
  xcodebuild -quiet -project AppleApp/BitChord.xcodeproj -scheme BitChord -configuration Debug \
    -destination "id=$phone" -derivedDataPath "$work/build" CODE_SIGNING_ALLOWED=NO build
  app="$work/build/Build/Products/Debug-iphonesimulator/BitChord.app"
fi
bundle=app.bitchord.BitChord
xcrun simctl install "$phone" "$app"
container="$(xcrun simctl get_app_container "$phone" "$bundle" data)"
python3 - "$container" <<'PY'
import json, pathlib, sys
folder = pathlib.Path(sys.argv[1]) / "Library/Application Support/BitChord/listening"
folder.mkdir(parents=True, exist_ok=True)
# Distinct current-year history exercises the ordinary cards in Jan/Feb 2027.
for year, m in [(2026, m) for m in (2, 4, 6, 9)] + [(2027, 1)]:
    key = f"{year}-{m:02}"
    rows = [dict(id=f"fixture{year}-{i:04}", title=("夜明け前の長い帰り道で聴いた音楽" * 4 if i == 0 else f"雨上がり {i}"),
                 artist=f"音の庭 {i}", album=f"水面 {i}", ms=(5-i)*60000*m, plays=m) for i in range(5)]
    total = sum(t["ms"] for t in rows)
    names = lambda field: [dict(name=t[field], ms=t["ms"], plays=m) for t in rows]
    payload = dict(version=1, month=key, tracks=rows, artists=names("artist"), albums=names("album"),
                   days={"12":total}, hours=[total if h==21 else 0 for h in range(24)], dayTracks={key+"-12":rows})
    (folder/(key+".json")).write_text(json.dumps(payload))
PY
# Build the small UI test runner separately from the already installed app.
runnerProject="$work/ui"
mkdir -p "$runnerProject"
cp scripts/annual-replay-ui/* "$runnerProject/"
(cd "$runnerProject" && xcodegen generate)
testArgs=(-project "$runnerProject/ReplayVerification.xcodeproj" -scheme ReplayVerification
  -configuration Debug -destination "id=$phone" -derivedDataPath "$work/runner"
  -parallel-testing-enabled NO CODE_SIGNING_ALLOWED=NO)
xcodebuild "${testArgs[@]}" build-for-testing > "$out/test-runner-build.log" || {
  tail -70 "$out/test-runner-build.log"; exit 1;
}
# The app removes its temporary poster when its share sheet closes.
(
  while [[ ! -s "$out/replay-poster.png" ]]; do
    poster="$(find "$container/tmp" -name 'BitChord-Replay-*.png' -size +0c -print -quit)"
    if [[ -n "$poster" ]]; then cp "$poster" "$out/replay-poster.png"; fi
    sleep 1
  done
) &
watcher=$!
failures=0
run_tests() {
  local mode="$1"; shift
  local result="$work/$mode.xcresult"
  if ! xcodebuild "${testArgs[@]}" test-without-building -resultBundlePath "$result" "$@" 2>&1 | tee "$out/$mode.log"; then
    failures=$((failures+1))
  fi
  local homes="$HOME/Library/Developer/CoreSimulator/Devices/$phone/data/Containers/Data/Application"
  find "$homes" -path '*/Documents/AnnualReplayEvidence/*' -type f -exec mv {} "$out/" \;
  if [[ -e "$out/accessible-page.png" ]]; then
    mv "$out/accessible-page.png" "$out/$mode.png"
    mv "$out/accessible-page.txt" "$out/$mode.txt"
  fi
}
accessible=ReplayVerificationUITests/ReplayVerificationTests/testAccessiblePaging
run_tests gestures-and-sharing "-skip-testing:$accessible"
# Check the bytes in the Files provider's container, independently of button
# labels and the app's temporary share file.
python3 - "$phone" "$container" "$out" <<'PY' || failures=$((failures+1))
import hashlib, os, pathlib, sys, time
phone, app, output = sys.argv[1:]
out = pathlib.Path(output)
poster = out / "replay-poster.png"
if not poster.is_file():
    sys.exit("No rendered PNG to compare")
expected = hashlib.sha256(poster.read_bytes()).digest()
size = poster.stat().st_size
data = pathlib.Path.home() / "Library/Developer/CoreSimulator/Devices" / phone / "data/Containers"
for _ in range(3):
    for root, dirs, names in os.walk(data):
        if pathlib.Path(root).resolve() == pathlib.Path(app).resolve():
            dirs.clear()
            continue
        for name in names:
            path = pathlib.Path(root) / name
            if not name.startswith("BitChord Replay") and "File Provider Storage" not in root:
                continue
            try:
                if path.is_file() and path.stat().st_size == size and hashlib.sha256(path.read_bytes()).digest() == expected:
                    (out / "files-save-result.txt").write_text(f"{name}\nSHA256 {expected.hex()}\n")
                    print("Verified exported PNG in Files:", name)
                    sys.exit(0)
            except OSError:
                pass
    time.sleep(1)
sys.exit("Could not verify the exported copy outside the app container")
PY
if command -v axe >/dev/null && axe settings set --udid "$phone" --reduce-motion on --text-size accessibility-large; then
  run_tests reduced-motion "-only-testing:$accessible"
  axe settings set --udid "$phone" --reduce-motion off --text-size large || true
else
  echo 'Reduce Motion could not be enabled on the simulator.'
fi
if command -v axe >/dev/null && axe settings set --udid "$phone" --voiceover on; then
  run_tests voiceover "-only-testing:$accessible"
else
  echo 'VoiceOver could not be enabled on the simulator.'
fi
if [[ -s "$out/replay-poster.png" ]]; then
  sips -g pixelWidth -g pixelHeight "$out/replay-poster.png" | tee "$out/poster-size.txt"
  grep -q 'pixelWidth: 1080' "$out/poster-size.txt"
  grep -q 'pixelHeight: 1920' "$out/poster-size.txt"
else
  echo 'Missing 9:16 Replay poster.'
  failures=$((failures+1))
fi
echo "Replay UI test suites with failures: $failures"
test "$failures" -eq 0
