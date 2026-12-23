#!/usr/bin/env bash
# Route smoke test: EVERY /api route in the daemon's dispatcher, with and
# without a bearer token.
#
# The route table is not maintained by hand alone: this test extracts every
# `path == "..."` / `path.startswith("...")` literal from do_GET/do_POST in
# web.py and fails when one has no entry below - so a new route cannot ship
# untested, and a deleted one cannot linger in the table.
#
# Expectations per route:
#   anon  - the status WITHOUT a token. Every private route answers 401; the
#           page shells and /api/health /api/avatar /manifest are public.
#   auth  - the status WITH the local token and a minimal request. It pins
#           the auth gate (never 401) and "not a crash" (< 500); the exact
#           codes pin what each route does with an empty request.
#
# Side effects are stubbed in-process: no service restart, no real screen
# capture and no system action runs. Everything else is the real handler.
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$HERE/.." && pwd)"
WORK=$(mktemp -d); trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/.config/asuna/secrets"
printf 'local-test-token\n' > "$WORK/.config/asuna/secrets/local-token"

out=$(HOME="$WORK" WORK="$WORK" REPO="$REPO" \
  ASUNA_SETTINGS_FILE="$WORK/.config/asuna/runtime-settings.json" \
  ASUNA_GATE_PASSWORD="test-gate" \
  ASUNA_OPENCODE_PASSWORD="test-opencode" \
  ASUNA_OPENCODE_USERNAME="opencode" \
  ASUNA_PERSONA="$WORK/persona.md" \
  ASUNA_VAULT="$WORK/vault" \
  ASUNA_FILES_DIR="$WORK/files" \
  ASUNA_SCREENSHOT_DIR="$WORK/shots" \
  ASUNA_VOICE_DIR="$WORK/voice" \
  ASUNA_SENT_FILES_DIR="$WORK/sent" \
  ASUNA_CLIPS_DIR="$WORK/clips" \
  ASUNA_TURN_TIMEOUT="30" \
  PYTHONDONTWRITEBYTECODE=1 \
  PYTHONPATH="$REPO/daemon" \
  python3 - <<'PY'
import json
import os
import re
import sys
import threading
import urllib.error
import urllib.request
from http.server import ThreadingHTTPServer

WORK = os.environ["WORK"]
REPO = os.environ["REPO"]
TOKEN = "local-test-token"

passed = 0
failed = 0


def check(label, cond, detail=""):
    global passed, failed
    if cond:
        passed += 1
        print(f"PASS\t{label}")
    else:
        failed += 1
        print(f"FAIL\t{label}\t{detail}")


# --- the expectations table ------------------------------------------------
# key: (method, concrete sample path); anon/auth: accepted status sets.
ROUTES = {
    ("GET", "/api/health"): ((200,), (200,)),
    ("GET", "/api/avatar"): ((200, 404), (200, 404)),
    ("GET", "/call"): ((200, 404), (200, 404)),
    ("GET", "/call/avatar.js"): ((200, 404), (200, 404)),
    ("GET", "/call/avatar.css"): ((200, 404), (200, 404)),
    ("GET", "/"): ((200, 404), (200, 404)),
    ("GET", "/manifest.webmanifest"): ((200,), (200,)),
    ("GET", "/api/avatar/vrm"): ((401,), (404,)),
    ("GET", "/api/voice/sample.webm"): ((401,), (400, 404)),
    ("GET", "/api/clip/1"): ((401,), (404,)),
    ("GET", "/api/clip/tag/greeting"): ((401,), (404,)),
    ("GET", "/api/screenshot/none.png"): ((401,), (400, 404)),
    ("GET", "/api/files/1/none.txt"): ((401,), (400, 404)),
    ("GET", "/api/history/days"): ((401,), (200,)),
    ("GET", "/api/history/day"): ((401,), (400,)),
    ("GET", "/api/settings"): ((401,), (200,)),
    ("GET", "/api/reactions"): ((401,), (200,)),
    ("GET", "/api/session/check"): ((401,), (200,)),
    ("GET", "/api/scoped-commands"): ((401,), (200,)),
    ("GET", "/api/reminders"): ((401,), (200,)),
    ("GET", "/api/drive/list"): ((401,), (400, 200)),
    ("GET", "/api/drive/download"): ((401,), (400, 404)),
    ("GET", "/api/drive/view"): ((401,), (400, 404)),
    ("POST", "/api/gate"): ((400, 401, 403), (400, 401, 403)),
    ("POST", "/api/text"): ((401,), (400,)),
    ("POST", "/api/voice"): ((401,), (400,)),
    ("POST", "/api/elevate"): ((401,), (403,)),
    ("POST", "/api/internal/restart"): ((401,), (200,)),
    ("POST", "/api/internal/screenshot"): ((401,), (200,)),
    ("POST", "/api/internal/send-file"): ((401,), (200,)),
    ("POST", "/api/internal/list-files"): ((401,), (200, 400)),
    ("POST", "/api/drive/mkdir"): ((401,), (200, 400)),
    ("POST", "/api/drive/delete"): ((401,), (200, 400, 404)),
    ("POST", "/api/drive/restore"): ((401,), (200, 400, 404)),
    ("POST", "/api/drive/copy"): ((401,), (200, 400)),
    ("POST", "/api/drive/move"): ((401,), (200, 400)),
    ("POST", "/api/drive/upload"): ((401,), (400,)),
    ("POST", "/api/drive/add-to-chat"): ((401,), (200, 400, 404)),
    ("POST", "/api/internal/system-action"): ((401,), (200,)),
    ("POST", "/api/reminders"): ((401,), (200, 400)),
    ("POST", "/api/quick-action"): ((401,), (400, 404)),
    ("POST", "/api/question"): ((401,), (404,)),
    ("POST", "/api/permission"): ((401,), (404,)),
    ("POST", "/api/transcribe"): ((401,), (400,)),
    ("POST", "/api/interrupt"): ((401,), (200,)),
    ("POST", "/api/scoped-command"): ((401,), (400, 404)),
    ("POST", "/api/settings"): ((401,), (400,)),
}

# --- source vs table coverage ----------------------------------------------
source = open(os.path.join(REPO, "daemon", "asuna_companion", "web.py")).read()
get_block = source[source.index("def do_GET"):source.index("def do_POST")]
post_block = source[source.index("def do_POST"):source.index("def handle_gate")]
declared = set()
for method, block in (("GET", get_block), ("POST", post_block)):
    for match in re.finditer(r'path\s*(==|\.startswith\()\s*"([^"]+)"', block):
        declared.add((method, match.group(2)))

def covered(route, table):
    """Whether [route] is exercised: exactly, or - for a prefix route - by a
    sample path under it."""
    if route in table:
        return True
    return any(
        method == route[0] and path.startswith(route[1])
        for method, path in table
    )


uncovered = sorted(route for route in declared if not covered(route, ROUTES))
check("every route in the dispatcher has an expectation", not uncovered, uncovered)
stale = sorted(
    route for route in ROUTES
    if not any(
        method == route[0] and (path == route[1] or route[1].startswith(path))
        for method, path in declared
    )
)
check("no expectation names a route the dispatcher no longer has", not stale, stale)

# --- the handler -----------------------------------------------------------
from asuna_companion import auth  # noqa: E402
import asuna_companion.web as web  # noqa: E402

# Side effects that must not hit the real machine from a smoke test.
web.restart_self_delayed = lambda: None
web.capture_screenshot = lambda: (None, "no display in the route smoke test")
system_actions = []
web.execute_system_action = lambda action, target=None: (
    system_actions.append((action, target)) or (False, "unknown action")
)

auth.load_tokens()
daemon = ThreadingHTTPServer(("127.0.0.1", 0), web.CompanionHandler)
threading.Thread(target=daemon.serve_forever, daemon=True).start()
base = f"http://127.0.0.1:{daemon.server_address[1]}"


def request(method, path, token=None):
    # POSTs carry an empty JSON object: every handler either validates it
    # first or treats it as a no-op, which is exactly what this pins.
    data = b"{}" if method == "POST" else None
    req = urllib.request.Request(base + path, data=data, method=method)
    if token:
        req.add_header("Authorization", f"Bearer {token}")
    if data:
        req.add_header("Content-Type", "application/json")
    try:
        with urllib.request.urlopen(req, timeout=60) as response:
            return response.status, response.read()
    except urllib.error.HTTPError as e:
        return e.code, e.read()


try:
    for (method, path), (anon_ok, auth_ok) in ROUTES.items():
        status, _ = request(method, path)
        check(f"{method} {path} anonymously", status in anon_ok,
              f"got {status}, want one of {anon_ok}")
        status, _ = request(method, path, token=TOKEN)
        check(f"{method} {path} with a token", status in auth_ok,
              f"got {status}, want one of {auth_ok}")
    check("the system-action smoke request ran nothing dangerous",
          system_actions == [(None, None)], system_actions)
finally:
    daemon.shutdown()
    daemon.server_close()

print()
print(f"{passed} passed, {failed} failed")
sys.exit(1 if failed else 0)
PY
)
echo "$out"
if printf '%s' "$out" | grep -q ", 0 failed"; then
  echo "PASS: test_api_routes.sh"
  exit 0
fi
echo "FAIL: test_api_routes.sh"
exit 1
