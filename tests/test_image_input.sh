#!/usr/bin/env bash
# Image turns vs. the session's model.
#
# The failure this pins: an image attached to a session whose model has no
# image input used to be handed to OpenCode as a file part anyway, and came
# back as an opaque provider error (or a bare "OpenCode server error"). The
# daemon now asks the tier's OpenCode server which model the session is
# pinned to and what that model can take, and only blocks when the answer is
# a definite no.
#
# Two behaviours are covered:
#   1. the capability parse (list and map shapes, unknown never means no)
#   2. process_message's gate: text-only model -> clear reply, no prompt
#      posted; capable OR unknown -> the turn runs with the image attached.
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
WORK=$(mktemp -d); trap 'rm -rf "$WORK"' EXIT
PY="$WORK/daemon.py"
"$HERE/daemon_source.sh" > "$PY"

pass=0; fail=0
ok()  { echo "  PASS  $1"; pass=$((pass + 1)); }
bad() { echo "  FAIL  $1"; echo "        $2"; fail=$((fail + 1)); }

echo "=== 1. model capability parsing ==="
parse=$(python3 - "$PY" <<'PY'
import sys
src = open(sys.argv[1]).read()
lines = src.split("\n")

def block(sig):
    start = next((i for i, l in enumerate(lines) if l.strip().startswith(sig)), None)
    if start is None:
        return None
    indent = len(lines[start]) - len(lines[start].lstrip())
    end = start
    for i in range(start + 1, len(lines)):
        if lines[i].strip() and (len(lines[i]) - len(lines[i].lstrip())) <= indent:
            break
        end = i
    return "\n".join(lines[start:end + 1])

b = block("def _model_accepts_images")
if not b:
    print("MISSING")
    sys.exit(0)
ns = {}
exec(b, ns)
accepts = ns["_model_accepts_images"]

def out(name, value):
    print(f"{name}:{value}")

out("list_yes", accepts({"capabilities": {"input": ["text", "image"]}}))
out("list_no", accepts({"capabilities": {"input": ["text"]}}))
out("map_yes", accepts({"capabilities": {"input": {"text": True, "image": True}}}))
out("map_no", accepts({"capabilities": {"input": {"text": True, "image": False}}}))
out("missing", accepts({"capabilities": {}}))
out("garbage", accepts({"capabilities": {"input": 7}}))
PY
)
[ "$(echo "$parse" | grep -c MISSING)" -eq 0 ] || { bad "capability parser extracted" "block missing"; exit 0; }
for want in list_yes:True list_no:False map_yes:True map_no:False missing:None garbage:None; do
  key=${want%%:*}; val=${want#*:}
  got=$(echo "$parse" | sed -n "s/^$key://p")
  if [ "$got" = "$val" ]; then ok "_model_accepts_images($key) == $val"; else
    bad "_model_accepts_images($key) == $val" "got: $got"
  fi
done

echo
echo "=== 2. session_accepts_images asks the session's own model ==="
lookup=$(python3 - "$PY" <<'PY'
import json, sys, types
src = open(sys.argv[1]).read()
lines = src.split("\n")

def block(sig):
    start = next((i for i, l in enumerate(lines) if l.strip().startswith(sig)), None)
    if start is None:
        return None
    indent = len(lines[start]) - len(lines[start].lstrip())
    end = start
    for i in range(start + 1, len(lines)):
        if lines[i].strip() and (len(lines[i]) - len(lines[i].lstrip())) <= indent:
            break
        end = i
    return "\n".join(lines[start:end + 1])

sigs = ["def _model_accepts_images", "def _server_port", "def _session_model",
        "def session_accepts_images"]
blocks = [block(s) for s in sigs]
if not all(blocks):
    print("MISSING")
    sys.exit(0)

MODELS = {"current": [
    {"id": "vision-free", "providerID": "opencode",
     "capabilities": {"input": ["text", "image"]}},
    {"id": "text-only-free", "providerID": "opencode",
     "capabilities": {"input": ["text"]}},
]}
STATE = {"model": "vision-free", "down": False}

def fake_run(argv, **kw):
    joined = " ".join(argv)
    if STATE["down"]:
        return types.SimpleNamespace(returncode=1, stdout="")
    if "/api/session/" in joined:
        return types.SimpleNamespace(returncode=0, stdout=json.dumps(
            {"data": {"id": "ses_x", "model": {"id": STATE["model"], "providerID": "opencode"}}}))
    if joined.endswith("/api/model"):
        return types.SimpleNamespace(returncode=0, stdout=json.dumps({"data": MODELS["current"]}))
    raise AssertionError("unexpected curl: " + joined)

ns = {"json": json, "subprocess": types.SimpleNamespace(run=fake_run),
      "OPENCODE_AUTH": [], "SERVER_PORT_T1": 1, "SERVER_PORT_T2": 2,
      "print": lambda *a, **k: None}
import textwrap
for chunk in blocks:
    exec(textwrap.dedent(chunk), ns)
SM = type("SM", (), {k: ns[k] for k in ("_server_port", "_session_model", "session_accepts_images")})
sm = SM()
print("vision:%s" % sm.session_accepts_images(1, "ses_x"))
STATE["model"] = "text-only-free"
print("textonly:%s" % sm.session_accepts_images(1, "ses_x"))
STATE["model"] = "not-in-the-list"
print("unknown_model:%s" % sm.session_accepts_images(1, "ses_x"))
STATE["down"] = True
print("server_down:%s" % sm.session_accepts_images(1, "ses_x"))
PY
)
[ "$(echo "$lookup" | grep -c MISSING)" -eq 0 ] || { bad "session lookup extracted" "blocks missing"; exit 0; }
for want in vision:True textonly:False unknown_model:None server_down:None; do
  key=${want%%:*}; val=${want#*:}
  got=$(echo "$lookup" | sed -n "s/^$key://p")
  if [ "$got" = "$val" ]; then ok "session_accepts_images -> $val ($key)"; else
    bad "session_accepts_images -> $val ($key)" "got: $got"
  fi
done

echo
echo "=== 3. process_message gates image turns on that answer ==="
gate=$(python3 - "$PY" <<'PY'
import json, re, sys
src = open(sys.argv[1]).read()
lines = src.split("\n")

def block(sig):
    start = next((i for i, l in enumerate(lines) if l.strip().startswith(sig)), None)
    if start is None:
        return None
    indent = len(lines[start]) - len(lines[start].lstrip())
    end = start
    for i in range(start + 1, len(lines)):
        if lines[i].strip() and (len(lines[i]) - len(lines[i].lstrip())) <= indent:
            break
        end = i
    return "\n".join(lines[start:end + 1])

b = block("def process_message")
if not b:
    print("MISSING")
    sys.exit(0)

def run_case(accepts):
    calls = {"turn": [], "deleted": [], "logged": []}

    class FakeSessions:
        def get_session(self, tier):
            return "ses_x"
        def session_accepts_images(self, tier, sid):
            return accepts

    def fake_turn(sid, port, message, tier, image_path=None, cleanup_paths=None):
        calls["turn"].append({"sid": sid, "image_path": image_path})
        return {"kind": "reply", "reply": ("model reply", False, False, False, None)}

    ns = {
        "re": re,
        "format_text_attachments": lambda files: "",
        "attachment_manifest_line": lambda typed, files: typed,
        "capture_screenshot": lambda: (None, "unavailable"),
        "is_screen_vision_request": lambda text: False,
        "is_destructive": lambda text: False,
        "session_mgr": FakeSessions(),
        "run_opencode_turn": fake_turn,
        "_delete_paths": lambda paths: calls["deleted"].extend(paths or []),
        "_permission_payload": lambda p, tier: None,
        "SERVER_PORT_T1": 1, "SERVER_PORT_T2": 2,
        "extract_reaction": lambda s: (s, None),
        "log_request": lambda *a, **k: calls["logged"].append(a[1] if len(a) > 1 else ""),
        "log_memory_mismatch": lambda *a, **k: None,
        "is_memory_worthy": lambda text: False,
        "print": lambda *a, **k: None,
    }
    exec(b, ns)
    reply = ns["process_message"](
        "look at this", 1, "local", user_image_paths=["/tmp/upload.png"])
    return reply[0], len(calls["turn"]), calls["turn"][0]["image_path"] if calls["turn"] else None, calls["deleted"]

for label, accepts in (("textonly", False), ("vision", True), ("unknown", None)):
    text, turns, image_path, deleted = run_case(accepts)
    print(f"{label}_text:{text}")
    print(f"{label}_turns:{turns}")
    print(f"{label}_image_path:{image_path}")
    print(f"{label}_deleted:{','.join(deleted)}")
PY
)
[ "$(echo "$gate" | grep -c MISSING)" -eq 0 ] || { bad "process_message extracted" "block missing"; exit 0; }
line() { echo "$gate" | sed -n "s/^$1://p"; }

case "$(line textonly_text)" in
  "This model can't see images."*) ok "text-only model gets a clear reply" ;;
  *) bad "text-only model gets a clear reply" "got: $(line textonly_text)" ;;
esac
[ "$(line textonly_turns)" = "0" ] && ok "no prompt is posted for a text-only model" \
  || bad "no prompt is posted for a text-only model" "turn calls: $(line textonly_turns)"
[ "$(line textonly_deleted)" = "/tmp/upload.png" ] && ok "temp upload is cleaned up when blocked" \
  || bad "temp upload is cleaned up when blocked" "deleted: $(line textonly_deleted)"

[ "$(line vision_turns)" = "1" ] && [ "$(line vision_image_path)" = "[\'/tmp/upload.png\']" -o "$(line vision_image_path)" = "['/tmp/upload.png']" ] \
  && ok "a vision-capable model still receives the image" \
  || bad "a vision-capable model still receives the image" "turns=$(line vision_turns) image_path=$(line vision_image_path)"

[ "$(line unknown_turns)" = "1" ] && ok "an unknown capability fails open (image still sent)" \
  || bad "an unknown capability fails open (image still sent)" "turns: $(line unknown_turns)"

echo
if [ "$fail" -eq 0 ]; then
  echo "ALL PASS ($pass checks)"
else
  echo "$fail failed, $pass passed"
  exit 1
fi
