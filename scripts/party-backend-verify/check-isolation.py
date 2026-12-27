#!/usr/bin/env python3
"""Run the pinned upstream backend tests, then check repeated runs in one process.

Use an initialized vendor/bitchord-upstream checkout, or pass its backend
directory. Only the repetition run uses a Go overlay for main_test.go.
Production code, request limits, and the checkout stay unchanged.
"""
import hashlib
import json
from pathlib import Path
import subprocess
import sys
import tempfile


DEFAULT = Path(__file__).resolve().parents[2] / "vendor/bitchord-upstream/backend"
# vendor/bitchord-upstream at fe198ac0bde052f8b84cfd84b1d271f8f1fcc7b2
TEST_SHA256 = "211194a6312ef3827d4658e05409fa314a473003411f87f1b90a316415c61e27"


def isolated_tests(source):
    if hashlib.sha256(source.encode("utf-8")).hexdigest() != TEST_SHA256:
        raise SystemExit("Backend tests changed. Review the test overlay for this revision.")
    # The two sequential httptest servers otherwise share the same loopback
    # creation counter. Each server should start with the production policy.
    setup = "func setupTestServer() *httptest.Server {"
    source = source.replace(setup, setup + """
	createLimiter = newIPRateLimiter(createLimiter.window, createLimiter.limit, createLimiter.maxKeys)""", 1)
    # A failed setup should name the HTTP status, never panic on missing fields.
    start = source.index("\tres, _ := http.Post(", source.index("func TestWebSocketFlow("))
    end = source.index("\n\t// Connect WebSocket", start)
    return source[:start] + """
	res, err := http.Post(ts.URL+"/api/parties", "application/json", bytes.NewReader(b))
	if err != nil {
		t.Fatal(err)
	}
	defer res.Body.Close()
	if res.StatusCode != http.StatusCreated {
		t.Fatalf("party setup returned HTTP %d", res.StatusCode)
	}
	var created struct{ Code, Token string }
	if err := json.NewDecoder(res.Body).Decode(&created); err != nil {
		t.Fatal(err)
	}
	code, token := created.Code, created.Token
	if code == "" || token == "" {
		t.Fatal("missing party membership fields")
	}
""" + source[end:]


def main(backend):
    original = backend / "main_test.go"
    if not original.is_file():
        raise SystemExit("Missing pinned backend. Supply the upstream backend directory.")
    tests = isolated_tests(original.read_text(encoding="utf-8"))
    print("Checking original Go tests and production packages", flush=True)
    subprocess.run(["go", "vet", "-mod=readonly", "./..."], cwd=backend, check=True)
    subprocess.run(["go", "test", "-mod=readonly", "-race", "-count=1", "./..."], cwd=backend, check=True)
    with tempfile.TemporaryDirectory(prefix="bitchord-party-tests-") as tmp:
        updated = Path(tmp).resolve() / "isolated_main_test.go"
        updated.write_text(tests, encoding="utf-8")
        overlay = updated.with_name("overlay.json")
        overlay.write_text(json.dumps({"Replace": {str(original): str(updated)}}), encoding="utf-8")
        print("Repeating with isolated test servers (test-only overlay)", flush=True)
        subprocess.run(["go", "test", "-mod=readonly", "-race", "-count=3", "-shuffle=on",
                        "-overlay", str(overlay), "./..."], cwd=backend, check=True)


if __name__ == "__main__":
    if len(sys.argv) > 2:
        raise SystemExit("Usage: check-isolation.py [path/to/backend]")
    main(Path(sys.argv[1]).resolve() if len(sys.argv) == 2 else DEFAULT)
