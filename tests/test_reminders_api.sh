#!/usr/bin/env bash
# Tests for the reminders mutation route (POST /api/reminders) as a REMOTE
# caller - the phone's gated session token, not the local token
# (spec: docs/superpowers/specs/2026-12-23-asuna-rebrand-voice-avatar-call-
# design.md; the route used to be local-only).
#
# The daemon is the only writer to Reminders.md, so this drives the REAL
# CompanionHandler on an ephemeral loopback port with a temp HOME and vault,
# and checks the file after every action:
#
#   1. no token (GET and POST) is 401; a wrong token is 401,
#   2. a remote session bearer (never the local token) can create, list,
#      edit and cancel,
#   3. edit keeps the fields it was not given, updates the ones it was,
#      clears a repeat with an empty token, and touches no other row,
#   4. invalid edit inputs (unknown id, bad due, empty text, bad repeat,
#      missing id, nothing to change) are rejected with ok:false and leave
#      the file byte-identical,
#   5. the local token still works (the MCP tool's path).
#
# Mutation check performed while writing this (the edit assertions are why
# the action exists): removing the `edit` branch from the handler turned the
# remote edit checks red; deleting the id lookup in _edit_reminder turned
# "editing an unknown id is rejected" red.
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$HERE/.." && pwd)"

WORK=$(mktemp -d); trap 'rm -rf "$WORK"' EXIT

SECRETS_DIR="$WORK/.config/asuna/secrets"
VAULT="$WORK/vault"
mkdir -p "$SECRETS_DIR" "$VAULT"
printf 'local-test-token\n' > "$SECRETS_DIR/local-token"

out=$(HOME="$WORK" \
  ASUNA_VAULT="$VAULT" \
  PYTHONDONTWRITEBYTECODE=1 \
  PYTHONPATH="$REPO/daemon" \
  python3 - "$WORK" <<'PY' 2>&1
import json
import os
import sys
import threading
import urllib.error
import urllib.request
from http.server import ThreadingHTTPServer

from asuna_companion import auth, web
from asuna_companion.config import ASUNA_VAULT

passed = failed = 0


def check(label, cond, detail=""):
    global passed, failed
    if cond:
        passed += 1
        print(f"PASS\t{label}")
    else:
        failed += 1
        print(f"FAIL\t{label}\t{detail}")


def group(name):
    print(f"\n=== {name} ===")


def reminders_file():
    return os.path.join(ASUNA_VAULT, "Reminders.md")


def file_text():
    try:
        with open(reminders_file()) as f:
            return f.read()
    except FileNotFoundError:
        return ""


auth.load_tokens()
check("load_tokens reads local-token from the temp secrets dir",
      auth.LOCAL_TOKEN == "local-test-token", "the file was not read")

server = ThreadingHTTPServer(("127.0.0.1", 0), web.CompanionHandler)
threading.Thread(target=server.serve_forever, daemon=True).start()
base = f"http://127.0.0.1:{server.server_address[1]}"

# A gated phone session: created by the session store exactly like /api/gate
# does, and NOT the local token.
REMOTE = web.session_tokens.create()
check("the remote token is not the local token", REMOTE != auth.LOCAL_TOKEN,
      "the session store handed back the local token")

# Proxy-hermetic: an HTTP(S)_PROXY in the environment must not reroute these
# loopback requests, which would test the proxy, not the handler.
opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))


def request(body=None, token=None, raw=None, method=None):
    data = raw if raw is not None else (
        json.dumps(body).encode() if body is not None else None
    )
    req = urllib.request.Request(
        base + "/api/reminders", data=data, method=method or (
            "POST" if data is not None else "GET"
        )
    )
    if data is not None:
        req.add_header("Content-Type", "application/json")
    if token is not None:
        req.add_header("Authorization", f"Bearer {token}")
    try:
        with opener.open(req, timeout=10) as resp:
            return resp.status, json.loads(resp.read() or b"{}")
    except urllib.error.HTTPError as err:
        try:
            payload = json.loads(err.read() or b"{}")
        except ValueError:
            payload = {}
        return err.code, payload


def pending_rows():
    from asuna_companion.reminders import get_reminders
    return get_reminders()["pending"]


# ------------------------------------------------------------------- auth
group("authentication")
status, _ = request({"action": "list"})
check("POST /api/reminders is 401 without a token", status == 401, status)
status, _ = request()
check("GET /api/reminders is 401 without a token", status == 401, status)
status, _ = request({"action": "list"}, token="not-a-real-token")
check("a wrong token is 401", status == 401, status)
status, _ = request({"action": "list"}, token=REMOTE)
check("a remote session bearer is accepted", status == 200, status)

# ------------------------------------------------- remote create + list
group("remote create and list")
status, body = request(
    {"action": "create", "text": "water plants",
     "due": "2026-12-21T18:00", "repeat": "daily"},
    token=REMOTE,
)
check("a remote session can create a reminder", status == 200 and body.get("ok") is True,
      (status, body))
rid = body.get("id")
check("create returns the new id", isinstance(rid, str) and rid, rid)
check("the row is in Reminders.md",
      f"| id:{rid} | repeat:daily | water plants" in file_text(), file_text())

status, body = request({"action": "list"}, token=REMOTE)
listed = body.get("pending") or []
check("a remote session can list", status == 200 and body.get("ok") is True,
      (status, body))
check("list shows the created reminder",
      any(r.get("id") == rid and r.get("text") == "water plants"
          and r.get("repeat") == "daily" for r in listed), listed)

# ------------------------------------------------------------- remote edit
group("remote edit")
status, body = request({"action": "edit", "id": rid, "text": "water the ferns"},
                       token=REMOTE)
check("a remote session can edit a reminder", status == 200 and body.get("ok") is True,
      (status, body))
check("edit returns the edited id", body.get("id") == rid, body)
row = next((r for r in pending_rows() if r["id"] == rid), None)
check("the text changed", row is not None and row["text"] == "water the ferns", row)
check("the untouched due is kept", row is not None and row["due"] == "2026-12-21T18:00", row)
check("the untouched repeat is kept", row is not None and row["repeat"] == "daily", row)

status, body = request(
    {"action": "edit", "id": rid, "due": "2026-12-24T07:45", "repeat": "every:2h"},
    token=REMOTE,
)
check("a remote session can edit the due and repeat",
      status == 200 and body.get("ok") is True, (status, body))
row = next((r for r in pending_rows() if r["id"] == rid), None)
check("the due changed", row is not None and row["due"] == "2026-12-24T07:45", row)
check("the repeat changed", row is not None and row["repeat"] == "every:2h", row)
check("the untouched text is kept", row is not None and row["text"] == "water the ferns", row)

status, body = request({"action": "edit", "id": rid, "repeat": ""}, token=REMOTE)
check("an empty repeat clears it", status == 200 and body.get("ok") is True, (status, body))
row = next((r for r in pending_rows() if r["id"] == rid), None)
check("the cleared repeat is gone", row is not None and row["repeat"] is None, row)
check("the cleared row has no repeat segment",
      f"id:{rid} | water the ferns" in file_text(), file_text())

# Editing one row must not disturb another.
status, other = request(
    {"action": "create", "text": "call the dentist", "due": "2026-12-22T09:00"},
    token=REMOTE,
)
other_id = other.get("id")
request({"action": "edit", "id": rid, "text": "water the ferns again"}, token=REMOTE)
row = next((r for r in pending_rows() if r["id"] == other_id), None)
check("editing one reminder leaves the others alone",
      row is not None and row["text"] == "call the dentist", row)

# ------------------------------------------------------ edit validation
group("edit validation")
before = file_text()
bad_edits = [
    ("an unknown id", {"action": "edit", "id": "ffff", "text": "x"}),
    ("a missing id", {"action": "edit", "text": "x"}),
    ("a malformed due", {"action": "edit", "id": rid, "due": "tomorrow"}),
    ("an impossible due", {"action": "edit", "id": rid, "due": "2026-02-30T25:00"}),
    ("a due with seconds", {"action": "edit", "id": rid, "due": "2026-12-24T07:45:30"}),
    ("empty text", {"action": "edit", "id": rid, "text": "   "}),
    ("an unknown repeat", {"action": "edit", "id": rid, "repeat": "sometimes"}),
    ("nothing to change", {"action": "edit", "id": rid}),
]
for label, payload in bad_edits:
    status, body = request(payload, token=REMOTE)
    check(f"editing with {label} is rejected",
          status == 200 and body.get("ok") is False and body.get("error"),
          (status, body))
check("rejected edits leave Reminders.md byte-identical", file_text() == before,
      "the file changed")

# ------------------------------------------------------------ remote cancel
group("remote cancel")
status, body = request({"action": "cancel", "id": rid}, token=REMOTE)
check("a remote session can cancel", status == 200 and body.get("ok") is True,
      (status, body))
check("the cancelled row is gone",
      all(r["id"] != rid for r in pending_rows()), pending_rows())

# ------------------------------------------------------------- local token
group("local token still works")
status, body = request(
    {"action": "create", "text": "local one", "due": "2026-12-23T10:00"},
    token=auth.LOCAL_TOKEN,
)
check("the local token can still create", status == 200 and body.get("ok") is True,
      (status, body))

# ------------------------------------------------------------ bad requests
group("bad requests")
status, body = request(raw=b"{not json", token=REMOTE)
check("invalid JSON is 400", status == 400, (status, body))
status, body = request({"action": "nonsense"}, token=REMOTE)
check("an unknown action is 400", status == 400, (status, body))

server.shutdown()
server.server_close()
print(f"\nTOTAL\t{passed}\t{failed}")
sys.exit(1 if failed else 0)
PY
); status=$?

tab=$'\t'
pass=0; fail=0
while IFS="$tab" read -r state name rest; do
  case "$state" in
    PASS) pass=$((pass + 1)); printf '  PASS  %s\n' "$name" ;;
    FAIL) fail=$((fail + 1)); printf '  FAIL  %s\n' "$name"; printf '        %s\n' "$rest" ;;
    "=== "*) printf '\n%s\n' "$state" ;;
  esac
done <<<"$out"

# A crashed driver prints a traceback and no FAIL line. That is a failure,
# not an empty pass.
if [ "$status" -ne 0 ] && [ "$fail" -eq 0 ]; then
  fail=$((fail + 1))
  printf '  FAIL  the driver ran to completion\n'
  printf '%s\n' "$out" | sed 's/^/        /'
fi

echo
echo "=================================="
echo "  $pass passed, $fail failed"
[ "$fail" -eq 0 ] || exit 1
