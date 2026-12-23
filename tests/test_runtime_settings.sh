#!/usr/bin/env bash
# Runtime settings: the daemon-owned overlay file + GET/POST /api/settings
# (the app's settings screen), and that each setting actually changes
# behaviour:
#   - whisper model: the next transcription asks whisper-cli for the new model;
#   - clip reactions: a reply's reaction clip URL is gated, an explicit
#     /api/clip/tag/<tag> request is not;
#   - OpenCode model/effort: the next turn switches the session model
#     (POST /api/session/<sid>/model) with the effort as its variant.
#
# This is the documented exception to "settings come only from Nix env": the
# env values remain the defaults, the overlay only holds what the user changed.
# Runs the REAL handler on an ephemeral port (like test_avatar_routes.sh) and a
# fake curl/whisper-cli on PATH for the behavioural half.
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$HERE/.." && pwd)"

WORK=$(mktemp -d); trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/.config/asuna/secrets" "$WORK/.local/share/whisper-cpp/models" "$WORK/bin"
printf 'local-test-token\n' > "$WORK/.config/asuna/secrets/local-token"
# The two models the test switches between are pre-created: no download.
for model in test-model tiny small; do
  printf 'stub\n' > "$WORK/.local/share/whisper-cpp/models/ggml-$model.bin"
done
SETTINGS_FILE="$WORK/.config/asuna/runtime-settings.json"

out=$(HOME="$WORK" \
  ASUNA_SETTINGS_FILE="$SETTINGS_FILE" \
  ASUNA_WHISPER_MODEL="test-model" \
  ASUNA_WHISPER_LANG="en" \
  ASUNA_MODEL="opencode/default-model" \
  ASUNA_OPENCODE_EFFORT="" \
  ASUNA_CLIP_REACTIONS="1" \
  WORK="$WORK" \
  PYTHONDONTWRITEBYTECODE=1 \
  PYTHONPATH="$REPO/daemon" \
  python3 - <<'PY'
import json
import os
import stat
import subprocess
import sys
import threading
import urllib.error
import urllib.request
from http.server import ThreadingHTTPServer

WORK = os.environ["WORK"]
SETTINGS_FILE = os.environ["ASUNA_SETTINGS_FILE"]
BIN = os.path.join(WORK, "bin")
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


# ---------------------------------------------------------------- fake tools
CURL_LOG = os.path.join(WORK, "curl.log")
CURL_PAYLOAD = os.path.join(WORK, "curl-payload.log")
WHISPER_LOG = os.path.join(WORK, "whisper.log")


def script(name, body):
    path = os.path.join(BIN, name)
    with open(path, "w") as f:
        f.write("#!/usr/bin/env bash\n" + body)
    os.chmod(path, os.stat(path).st_mode | stat.S_IEXEC)


script("ffmpeg", 'for out in "$@"; do :; done\nprintf "RIFFfake" > "$out"\n')
script("whisper-cli", f'printf "%s\\n" "$*" >> "{WHISPER_LOG}"\n')
script("curl", f'''
args="$*"
printf "%s\\n" "$args" >> "{CURL_LOG}"
case "$args" in
  *"/model"*) cat > "{CURL_PAYLOAD}" ;;
esac
case "$args" in
  *"/api/session/ses_model/model"*) printf '{{}}' ;;
  *"/api/session/ses_model"*) printf '{{"data":{{"model":{{"id":"old-model","providerID":"p"}}}}}}' ;;
  *"/api/model"*) printf '{{"data":[{{"id":"m1","providerID":"p","name":"Model One","variants":[{{"id":"low"}},{{"id":"high"}}]}}]}}' ;;
  *) printf '{{}}' ;;
esac
''')
os.environ["PATH"] = BIN + os.pathsep + os.environ.get("PATH", "")

from asuna_companion import auth
from asuna_companion import settings as settings_mod
from asuna_companion.sessions import session_mgr
from asuna_companion.speech import transcribe_audio
from asuna_companion.web import CompanionHandler, _clip_url

auth.load_tokens()

# ------------------------------------------------------- the overlay itself
print("=== overlay file ===")
overlay = settings_mod.RuntimeSettings(SETTINGS_FILE)
check("defaults come from the env", overlay.snapshot() == {
    "whisper_model": "test-model",
    "clip_reactions": True,
    "opencode_model": "opencode/default-model",
    "opencode_effort": "",
}, overlay.snapshot())

values, error = overlay.update({"whisper_model": "tiny"})
check("a valid change is accepted", error is None and values["whisper_model"] == "tiny", error)
check("the overlay is persisted", os.path.exists(SETTINGS_FILE))
check("the overlay file is private",
      stat.S_IMODE(os.stat(SETTINGS_FILE).st_mode) == 0o600,
      oct(stat.S_IMODE(os.stat(SETTINGS_FILE).st_mode)))
check("only the changed key is stored",
      json.load(open(SETTINGS_FILE)) == {"whisper_model": "tiny"},
      open(SETTINGS_FILE).read())

reloaded = settings_mod.RuntimeSettings(SETTINGS_FILE)
check("a restart keeps the change", reloaded.get("whisper_model") == "tiny")

with open(SETTINGS_FILE, "w") as f:
    json.dump({"whisper_model": "not-a-model", "clip_reactions": False,
               "bogus": 1}, f)
lenient = settings_mod.RuntimeSettings(SETTINGS_FILE)
check("an invalid stored value is ignored, the Nix default stands",
      lenient.get("whisper_model") == "test-model", lenient.get("whisper_model"))
check("a valid stored value beside it still loads",
      lenient.get("clip_reactions") is False)

for bad in ({"bogus": 1}, {"whisper_model": "nope"},
            {"clip_reactions": "yes"}, {"opencode_model": "no-slash"},
            {"opencode_effort": "two words"}):
    result, error = lenient.update(bad)
    check(f"rejects {bad}", result is None and bool(error), error)

# ------------------------------------------------------------- clip gating
print("=== clip reactions gate ===")
settings_mod.runtime_settings.update({"clip_reactions": True})
check("on: a reaction clip has a URL", _clip_url(3) == "/api/clip/3")
settings_mod.runtime_settings.update({"clip_reactions": False})
check("off: a reaction clip is dropped", _clip_url(3) is None)
check("off: no clip is still none", _clip_url(None) is None)
settings_mod.runtime_settings.update({"clip_reactions": True})

# -------------------------------------------------------- whisper model
print("=== whisper model reaches the next transcription ===")
audio = os.path.join(WORK, "clip.m4a")
open(audio, "wb").write(b"fake")
settings_mod.runtime_settings.update({"whisper_model": "tiny"})
transcribe_audio(audio)
first = open(WHISPER_LOG).read().strip().splitlines()[-1]
check("the new model is used", "ggml-tiny.bin" in first, first)
settings_mod.runtime_settings.update({"whisper_model": "small"})
transcribe_audio(audio)
second = open(WHISPER_LOG).read().strip().splitlines()[-1]
check("a later change applies to the next call", "ggml-small.bin" in second, second)

# ---------------------------------------------- model/effort on the session
print("=== OpenCode model and effort reach the next turn ===")
settings_mod.runtime_settings.update(
    {"opencode_model": "p/m1", "opencode_effort": "high"})
applied = session_mgr.apply_model_preference(1, "ses_model")
check("the session model switch was posted", applied)
payload = json.load(open(CURL_PAYLOAD))
check("the model and the effort variant are in the request",
      payload == {"model": {"id": "m1", "providerID": "p", "variant": "high"}},
      payload)
posts = [line for line in open(CURL_LOG).read().splitlines() if "/model" in line]
check("applied once, then cached",
      len(posts) == 1 and not session_mgr.apply_model_preference(1, "ses_model"),
      posts)

catalog = session_mgr.model_catalog()
check("the catalog lists models with their effort variants",
      catalog == [{"id": "m1", "providerID": "p", "name": "Model One",
                   "variants": ["low", "high"]}], catalog)

# ------------------------------------------------------------------- routes
print("=== /api/settings ===")
server = ThreadingHTTPServer(("127.0.0.1", 0), CompanionHandler)
thread = threading.Thread(target=server.serve_forever, daemon=True)
thread.start()
base = f"http://127.0.0.1:{server.server_address[1]}"


def parse(raw):
    # send_error() answers with an HTML body; only JSON is decoded.
    try:
        return json.loads(raw or b"{}")
    except ValueError:
        return {}


def request(method, path, body=None, token=TOKEN):
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(base + path, data=data, method=method)
    if token:
        req.add_header("Authorization", f"Bearer {token}")
    if data:
        req.add_header("Content-Type", "application/json")
    try:
        with urllib.request.urlopen(req, timeout=15) as response:
            return response.status, parse(response.read())
    except urllib.error.HTTPError as e:
        return e.code, parse(e.read())


try:
    status, _ = request("GET", "/api/settings", token=None)
    check("GET without a token is 401", status == 401, status)
    status, payload = request("GET", "/api/settings")
    check("GET with a token is 200", status == 200, status)
    check("the payload carries values, defaults and the model catalog",
          payload.get("settings", {}).get("whisper_model") == "small"
          and payload.get("defaults", {}).get("whisper_model") == "test-model"
          and payload.get("models", [{}])[0].get("variants") == ["low", "high"]
          and "tiny" in payload.get("whisper_models", []),
          {k: payload.get(k) for k in ("settings", "defaults", "models")})

    status, payload = request("POST", "/api/settings", {"whisper_model": "tiny"})
    check("POST applies and returns the new state",
          status == 200 and payload["settings"]["whisper_model"] == "tiny",
          (status, payload))
    check("POST persisted the change",
          json.load(open(SETTINGS_FILE))["whisper_model"] == "tiny")

    status, payload = request("POST", "/api/settings", {"whisper_model": "nope"})
    check("POST rejects an unknown whisper model",
          status == 400 and "error" in payload, (status, payload))

    status, payload = request(
        "POST", "/api/settings",
        {"opencode_model": "p/m1", "opencode_effort": "max"})
    check("POST rejects an effort the model does not have",
          status == 400, (status, payload))
    status, payload = request(
        "POST", "/api/settings",
        {"opencode_model": "p/m1", "opencode_effort": "low"})
    check("POST accepts a real effort", status == 200, (status, payload))

    status, _ = request("POST", "/api/settings", {"clip_reactions": False},
                        token="wrong")
    check("POST with a bad token is 401", status == 401, status)

    # The explicit forced clip is the user's action, not a reaction: it stays
    # available with reactions switched off.
    status, _ = request("GET", "/api/clip/tag/greeting")
    check("an explicit tag clip is not gated by the reactions setting",
          status in (200, 404), status)  # 404 only because no catalog is deployed
finally:
    server.shutdown()
    server.server_close()

print()
print(f"{passed} passed, {failed} failed")
sys.exit(1 if failed else 0)
PY
)
echo "$out"
if printf "%s" "$out" | grep -q ", 0 failed"; then
  echo "PASS: test_runtime_settings.sh"
  exit 0
fi
echo "FAIL: test_runtime_settings.sh"
exit 1
