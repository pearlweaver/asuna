#!/usr/bin/env bash
# End-to-end question flow through the REAL daemon handler and the REAL
# OpenCode client code: a message parks on a question (POST /api/text), the
# app answers it (POST /api/question with tier, request_id and answers), and
# the turn's final reply comes back.
#
# The OpenCode server is faked at the HTTP level (a local ThreadingHTTPServer
# speaking the v2 routes the daemon calls), so the daemon's own curl calls,
# form parsing, answer mapping and turn bookkeeping all run for real - that is
# the code the app's Submit button exercises, and where a mismatch between the
# app's answer shape and the form's field keys would show up.
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$HERE/.." && pwd)"
WORK=$(mktemp -d); trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/.config/asuna/secrets" "$WORK/vault/Conversations"
printf 'local-test-token\n' > "$WORK/.config/asuna/secrets/local-token"
printf 'You are Asuna.\n' > "$WORK/persona.md"

out=$(HOME="$WORK" WORK="$WORK" REPO="$REPO" \
  ASUNA_SETTINGS_FILE="$WORK/.config/asuna/runtime-settings.json" \
  ASUNA_PERSONA="$WORK/persona.md" \
  ASUNA_VAULT="$WORK/vault" \
  ASUNA_OPENCODE_PASSWORD="test-password" \
  ASUNA_OPENCODE_USERNAME="opencode" \
  ASUNA_MODEL="opencode/deepseek-v4.1-flash-free" \
  ASUNA_TURN_TIMEOUT="60" \
  PYTHONDONTWRITEBYTECODE=1 \
  PYTHONPATH="$REPO/daemon" \
  python3 - <<'PY'
import json
import os
import sys
import threading
import time
import urllib.error
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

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


class FakeOpenCode(BaseHTTPRequestHandler):
    """The v2 routes the daemon's question flow calls, with just enough
    state: a prompt parks on one form, answering it resolves the turn."""

    state = {
        "prompted": False,
        "answered": False,
        "reply_body": None,
        "model_posts": [],
    }

    def log_message(self, *args):
        pass

    def _json(self, code, payload):
        data = json.dumps(payload).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        path = self.path.split("?")[0]
        st = self.state
        if path == "/api/info":
            return self._json(200, {})
        if path == "/api/session":
            return self._json(200, {"data": []})
        if path == "/api/session/ses_fake":
            return self._json(200, {
                "data": {"id": "ses_fake",
                         "model": {"id": "m", "providerID": "p"}},
            })
        if path == "/api/session/ses_fake/permission":
            return self._json(200, {"data": []})
        if path == "/api/session/ses_fake/message":
            items = []
            if st["answered"]:
                items = [
                    {"id": "idle_1", "type": "idle", "outcome": "succeeded"},
                    {"id": "msg_assistant", "type": "assistant",
                     "content": [{"type": "text", "text": "the answer is 42"}]},
                ]
            items.append({"id": "msg_user", "type": "user", "text": "hi",
                          "time": {"created": 1}})
            return self._json(200, {"data": items})
        if path == "/api/form":
            if st["prompted"] and not st["answered"]:
                return self._json(200, {"data": [{
                    "id": "form_1",
                    "sessionID": "ses_fake",
                    "title": "Pick a color",
                    "fields": [{
                        "key": "color",
                        "type": "string",
                        "title": "Which color?",
                        "options": [
                            {"value": "red", "label": "Red"},
                            {"value": "blue", "label": "Blue"},
                        ],
                    }],
                }]})
            return self._json(200, {"data": []})
        return self._json(404, {"error": "no route " + path})

    def do_POST(self):
        path = self.path.split("?")[0]
        length = int(self.headers.get("Content-Length") or 0)
        body = self.rfile.read(length) if length else b""
        st = self.state
        if path == "/api/session":
            return self._json(200, {"data": {"id": "ses_fake"}})
        if path == "/api/session/ses_fake/prompt":
            st["prompted"] = True
            return self._json(200, {
                "data": {"id": "msg_user", "time": {"created": 1}},
            })
        if path == "/api/session/ses_fake/model":
            st["model_posts"].append(json.loads(body))
            return self._json(200, {})
        if path == "/api/session/ses_fake/form/form_1/reply":
            body = json.loads(body)
            # Like OpenCode: a required field with no answer is a 400. This is
            # what turned the daemon's empty answer into the app's "failed"
            # bubble with a retry button.
            answer = (body or {}).get("answer") or {}
            if not answer.get("color"):
                return self._json(400, {"error": "missing answer for color"})
            st["reply_body"] = body
            st["answered"] = True
            return self._json(200, {})
        return self._json(404, {"error": "no route " + path})


fake = ThreadingHTTPServer(("127.0.0.1", 0), FakeOpenCode)
threading.Thread(target=fake.serve_forever, daemon=True).start()
os.environ["ASUNA_SERVER_PORT_T1"] = str(fake.server_address[1])

from asuna_companion import auth
from asuna_companion.web import CompanionHandler

auth.load_tokens()
daemon = ThreadingHTTPServer(("127.0.0.1", 0), CompanionHandler)
threading.Thread(target=daemon.serve_forever, daemon=True).start()
base = f"http://127.0.0.1:{daemon.server_address[1]}"
TOKEN = "local-test-token"


def request(method, path, body=None, token=TOKEN, timeout=120):
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(base + path, data=data, method=method)
    if token:
        req.add_header("Authorization", f"Bearer {token}")
    if data:
        req.add_header("Content-Type", "application/json")
    try:
        with urllib.request.urlopen(req, timeout=timeout) as response:
            return response.status, json.loads(response.read() or b"{}")
    except urllib.error.HTTPError as e:
        raw = e.read() or b"{}"
        try:
            return e.code, json.loads(raw)
        except ValueError:
            return e.code, {"raw": raw.decode("utf-8", "replace")}


try:
    status, question = request("POST", "/api/text", {"message": "hi", "tier": 1})
    check("the message parks on a question",
          status == 200 and question.get("question_required") is True,
          (status, question))
    check("the question carries the form's request id",
          question.get("request_id") == "form_1", question.get("request_id"))
    check("the question carries its tier for the answer",
          question.get("tier") == 1, question.get("tier"))
    fields = (question.get("questions") or [{}])[0]
    check("the question lists the form's options as labels",
          [o.get("label") for o in fields.get("options") or []] == ["Red", "Blue"],
          fields)

    # What the app's Submit sends: the picked option LABELS, per question.
    status, answer = request("POST", "/api/question", {
        "tier": question.get("tier"),
        "request_id": question.get("request_id"),
        "answers": [["Red"]],
        "dismiss": False,
    })
    check("submitting the answer succeeds (no failed bubble)",
          status == 200, (status, answer))
    check("the turn's final reply comes back",
          answer.get("text") == "the answer is 42", answer)
    check("the answer reached OpenCode mapped to the option's value",
          FakeOpenCode.state["reply_body"] == {"answer": {"color": "red"}},
          FakeOpenCode.state["reply_body"])
finally:
    daemon.shutdown()
    daemon.server_close()
    fake.shutdown()
    fake.server_close()

print()
print(f"{passed} passed, {failed} failed")
sys.exit(1 if failed else 0)
PY
)
echo "$out"
if printf '%s' "$out" | grep -q ", 0 failed"; then
  echo "PASS: test_question_flow.sh"
  exit 0
fi
echo "FAIL: test_question_flow.sh"
exit 1
