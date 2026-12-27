#!/bin/bash
# The remote library, against a real WebDAV server.
#
# Same reasoning as check-party-ui.sh's sibling: the parsers are unit-tested
# against fixtures, and a fixture cannot tell you that a client and a server
# disagree about a header. This starts a server that speaks the awkward parts of
# WebDAV — three href shapes, escaped names, real byte ranges, a real 401 — and
# drives the shipped bridge against it.
#
# Keep preferences in a temporary home and fixture credentials in memory.
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
repo="$(cd "$here/.." && pwd)"
port="${WEBDAV_PORT:-0}"
scratch="$(mktemp -d "${TMPDIR:-/tmp}/bitchord-webdav-check.XXXXXX")"
fixture_root="$scratch/root"
request_log="$scratch/requests.log"
upload_source="$scratch/upload.flac"
server_pid=""

cleanup() {
  if [[ -n "$server_pid" ]]; then kill "$server_pid" 2>/dev/null || true; wait "$server_pid" 2>/dev/null || true; fi
  rm -rf "$scratch"
}
trap cleanup EXIT

export WEBDAV_FIXTURE_ROOT="$fixture_root"
export WEBDAV_REQUEST_LOG="$request_log"
export WEBDAV_PORT_FILE="$scratch/port"
export TMPDIR="$scratch"
python3 "$here/webdav-fixture.py" "$port" "$fixture_root" >"$scratch/server.log" 2>&1 &
server_pid=$!

python3 - "$upload_source" <<'PY'
import sys
with open(sys.argv[1], "wb") as audio:
    audio.write(bytes(range(256)) * 64)
PY

# Wait for our own bound fixture instead of accepting an unrelated listener.
for _ in $(seq 1 40); do
  kill -0 "$server_pid" 2>/dev/null || { echo "WebDAV fixture failed to start" >&2; exit 1; }
  if [[ -s "$WEBDAV_PORT_FILE" ]]; then break; fi
  sleep 0.25
done
[[ -s "$WEBDAV_PORT_FILE" ]] || { echo "WebDAV fixture timed out" >&2; exit 1; }
port="$(cat "$WEBDAV_PORT_FILE")"
[[ "$port" =~ ^[0-9]+$ ]] && (( port > 0 && port <= 65535 )) || exit 1

fw="$repo/AppleApp/Frameworks/BitChordShared.xcframework/macos-arm64"
bin="$scratch/webdav-verify"
grep -Fq 'refreshAfterUpload: false' "$repo/AppleApp/Sources/UI/Library/DownloadsView.swift"
grep -Fq 'Upload selected to WebDAV' "$repo/AppleApp/Sources/UI/Library/DownloadsView.swift"
echo "  ok  Downloads selection uploads through the deferred-refresh batch path"
xcrun swiftc -O -o "$bin" \
  -F "$fw" -framework BitChordShared \
  -Xlinker -rpath -Xlinker "$fw/BitChordShared.framework/Versions/A" \
  "$repo/AppleApp/Sources/UI/WebDavStore.swift" \
  "$here/webdav-verify/RequestEvidence.swift" \
  "$here/webdav-verify/main.swift"

mkdir -p "$scratch/home"
HOME="$scratch/home" CFFIXED_USER_HOME="$scratch/home" \
  WEBDAV_URL="http://localhost:$port/Music" WEBDAV_UPLOAD_SOURCE="$upload_source" "$bin"
cmp "$upload_source" "$fixture_root/Music/Björk - Upload Test.flac"
cmp "$upload_source" "$fixture_root/Music/Björk - Upload Test (1).flac"
echo "  ok  streamed upload bytes are unchanged and conflicts keep both files"

echo ""
echo "requests, with how each was answered:"
awk '{print $1, $2, $3}' "$request_log" | sort | uniq -c | sed 's/^/  /'
