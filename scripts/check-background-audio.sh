#!/usr/bin/env bash
# Exercise an actual track boundary after the app has spent ~50s in the
# background. The Simulator cannot verify a physical lock or Bluetooth route.
set -euo pipefail
phone="$(xcrun simctl list devices available -j | python3 -c '
import json, sys
devices = json.load(sys.stdin)["devices"]
print(next(d["udid"] for runtime, group in devices.items() if ".iOS-" in runtime for d in group if "iPhone" in d["name"]))
')"
xcrun simctl bootstatus "$phone" -b
app="${PLAYBACK_SIM_APP:-}"
if [[ -z "$app" ]]; then
  xcodegen generate --spec AppleApp/project.yml
  derived="$RUNNER_TEMP/background-debug"
  xcodebuild -quiet -project AppleApp/BitChord.xcodeproj -scheme BitChord \
    -configuration Debug -destination "id=$phone" -derivedDataPath "$derived" build
  app="$derived/Build/Products/Debug-iphonesimulator/BitChord.app"
fi
bundle=app.bitchord.BitChord
xcrun simctl install "$phone" "$app"
docs="$(xcrun simctl get_app_container "$phone" "$bundle" data)/Documents"
# Preserve evidence even if a diagnostic process dies before it can write its report.
if [[ "${CHECK_PREPARED_MIX:-false}" == true ]]; then
  capture_mix_exit() {
    local status=$?
    set +e
    if [[ -n "${server_pid:-}" ]]; then kill "$server_pid" 2>/dev/null; fi
    if [[ -f "$docs/mix-latest.json" ]]; then cp "$docs/mix-latest.json" "$RUNNER_TEMP/last-mix-event.json"; fi
    xcrun simctl spawn "$phone" log show --last 10m --style compact --predicate 'process == "BitChord" OR ((process == "runningboardd" OR process == "ReportCrash" OR process == "SpringBoard") AND eventMessage CONTAINS[c] "BitChord")' > "$RUNNER_TEMP/mix-process.log" 2>&1
    mkdir -p "$RUNNER_TEMP/crashes"
    for dir in "$HOME/Library/Logs/DiagnosticReports" "$HOME/Library/Developer/CoreSimulator/Devices/$phone/data/Library/Logs/CrashReporter"; do
      if [[ -d "$dir" ]]; then
        find "$dir" -type f \( -iname 'BitChord*.ips' -o -iname 'BitChord*.crash' \) -exec cp {} "$RUNNER_TEMP/crashes/" \;
      fi
    done
    grep -Ei 'fatal error|panicked at|uncaught|SIGABRT|EXC_BAD|exited with|assertion failed|AudioCheck' "$RUNNER_TEMP/mix-process.log" | tail -30
    return "$status"
  }
  trap capture_mix_exit EXIT
fi
xcrun simctl launch "$phone" "$bundle" -AppleLanguages '(ja)' -AppleLocale ja_JP
sleep 8
xcrun simctl io "$phone" screenshot "$RUNNER_TEMP/bitchord-ja.png"
xcrun simctl terminate "$phone" "$bundle"
if [[ "${CHECK_LOCKED_STREAM:-false}" == true ]]; then
  brew install cameroncooke/axe/axe
  port_file="$RUNNER_TEMP/lock-stream-port"
  python3 -I -u scripts/locked-audio-stream.py "$(dirname "$docs")/tmp/natural-end-0.wav" "$port_file" >"$RUNNER_TEMP/lock-stream.log" 2>&1 &
  server_pid=$!
  if [[ "${CHECK_PREPARED_MIX:-false}" != true ]]; then trap 'kill "$server_pid" 2>/dev/null || true' EXIT; fi
  for _ in {1..60}; do
    [[ -s "$port_file" ]] && break
    kill -0 "$server_pid" 2>/dev/null || break
    sleep 1
  done
  if [[ ! -s "$port_file" ]]; then
    cat "$RUNNER_TEMP/lock-stream.log" >&2
    echo "Local stream server failed to publish its port" >&2
    exit 1
  fi
  port=$(cat "$port_file")
  [[ "$port" =~ ^[0-9]+$ ]]
  curl --fail --silent --show-error --noproxy '*' --max-time 5 "http://127.0.0.1:$port/ready"
  export SIMCTL_CHILD_BITCHORD_LOCK_TEST_STREAM="http://127.0.0.1:$port/track.wav"
  export SIMCTL_CHILD_BITCHORD_SLOW_STREAM="${CHECK_SLOW_STREAM:-false}"
fi
if [[ "${CHECK_PREPARED_MIX:-false}" == true ]]; then
  xcrun simctl launch "$phone" "$bundle" --verify-natural-end
  for _ in {1..65}; do [[ -s "$docs/natural-end-verification.json" ]] && break; sleep 1; done
  if [[ -s "$docs/natural-end-verification.json" ]]; then
    mv "$docs/natural-end-verification.json" "$RUNNER_TEMP/foreground-control.json"
  fi
  xcrun simctl terminate "$phone" "$bundle" || true
  xcrun simctl launch "$phone" "$bundle" --verify-natural-end --check-prepared-mix
  for _ in {1..90}; do [[ -s "$docs/natural-end-verification.json" ]] && break; sleep 1; done
  if [[ -s "$docs/natural-end-verification.json" ]]; then
    mv "$docs/natural-end-verification.json" "$RUNNER_TEMP/foreground-mix.json"
    cat "$RUNNER_TEMP/foreground-mix.json"
  fi
  [[ ! -f "$docs/mix-latest.json" ]] || mv "$docs/mix-latest.json" "$RUNNER_TEMP/foreground-latest.json"
  xcrun simctl terminate "$phone" "$bundle" || true
fi
extra=()
if [[ "${CHECK_PREPARED_MIX:-false}" == true ]]; then extra+=(--check-prepared-mix); fi
xcrun simctl launch "$phone" "$bundle" -AppleLanguages '(ja)' -AppleLocale ja_JP \
  --verify-natural-end --check-background-audio ${extra[@]+"${extra[@]}"}
for _ in {1..60}; do [[ -f "$docs/background-audio-ready" ]] && break; sleep 1; done
test -f "$docs/background-audio-ready"
if [[ "${CHECK_LOCKED_STREAM:-false}" == true ]]; then
  axe button lock --udid "$phone"
  locked() { xcrun simctl spawn "$phone" notifyutil -g com.apple.springboard.lockstate | grep -Eq '[[:space:]]1$'; }
  for _ in {1..10}; do locked && break; sleep 1; done
  locked || { echo "Simulator did not enter screen lock"; exit 1; }
else
  xcrun simctl launch "$phone" com.apple.Preferences
fi
limit=400
if [[ "${CHECK_PREPARED_MIX:-false}" == true && "${CHECK_LOCKED_STREAM:-false}" != true ]]; then limit=100; fi
for ((i=0; i<limit; i++)); do [[ -f "$docs/natural-end-verification.json" ]] && break; sleep 1; done
if [[ "${CHECK_PREPARED_MIX:-false}" == true ]]; then
  [[ ! -f "$docs/mix-latest.json" ]] || cp "$docs/mix-latest.json" "$RUNNER_TEMP/background-latest.json"
  if [[ ! -f "$docs/natural-end-verification.json" ]]; then
    xcrun simctl spawn "$phone" launchctl list | grep -F "$bundle" || true
    xcrun simctl spawn "$phone" log show --last 5m --style compact --predicate 'eventMessage CONTAINS "[AudioCheck]" OR ((process == "runningboardd" OR process == "SpringBoard") AND eventMessage CONTAINS[c] "app.bitchord.BitChord")' > "$RUNNER_TEMP/background-lifecycle.log" || true
    tail -45 "$RUNNER_TEMP/background-lifecycle.log"
  fi
fi
if [[ "${CHECK_LOCKED_STREAM:-false}" == true ]]; then locked; fi
cp "$docs/natural-end-verification.json" "$RUNNER_TEMP/background-audio.json"
python3 - "$docs/natural-end-verification.json" <<'PY'
import json, os, sys
with open(sys.argv[1]) as stream:
    report = json.load(stream)
print(report)
if not report["passed"] or not report["checks"].get("next_track_advances_in_background"):
    raise SystemExit("Background audio verification failed")
if os.environ.get("CHECK_LOCKED_STREAM") == "true":
    assert report["checks"]["audio_output_progressed_through_four_30s_windows"]
    print("Confirmed SpringBoard lock before and after streaming and the track change.")
if os.environ.get("CHECK_PREPARED_MIX") == "true":
    with open(os.path.join(os.environ["RUNNER_TEMP"], "foreground-mix.json")) as stream:
        assert json.load(stream)["passed"], "Foreground mix verification failed"
PY
