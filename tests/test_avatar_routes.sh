#!/usr/bin/env bash
# HTTP route tests for the avatar page and the VRM model
# (spec: docs/superpowers/specs/2026-12-23-asuna-rebrand-voice-avatar-call-
# design.md, Part C).
#
# This is the first route test in the repo, so it deliberately runs the REAL
# handler instead of slicing functions out with ast like the daemon unit
# tests: PYTHONPATH=daemon, CompanionHandler on an ephemeral loopback port,
# plain urllib requests. That covers route -> file -> header end to end,
# which is exactly what a route can get wrong.
#
# Everything the daemon resolves from HOME (~/.config/asuna: the secrets dir
# holding local-token and the deployed avatar page) points into a temp dir,
# so the test never reads or writes the real deployment. ASUNA_VRM and
# ASUNA_AVATAR are set explicitly to temp files.
#
# Assertions:
#   - /call, /call/avatar.js, /call/avatar.css: 200 without auth, the right
#     content type, the deployed bytes.
#   - /api/avatar/vrm: 401 with no token and with a wrong one, 200
#     model/gltf-binary with the local token (Cache-Control no-cache),
#     404 with the token once the file is gone -- and still 401
#     anonymously, pinning auth-before-existence.
#   - /api/avatar (profile image) stays public.
#   - Missing page files are 404s, not 500s or empty 200s.
#
# Mutation check performed while writing this (the 401 assertions are the
# reason VRM auth exists): deleting the check_auth() call from the VRM route
# turned "401 without a token" red.
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$HERE/.." && pwd)"

WORK=$(mktemp -d); trap 'rm -rf "$WORK"' EXIT

AVATAR_DIR="$WORK/.config/asuna/avatar"
SECRETS_DIR="$WORK/.config/asuna/secrets"
mkdir -p "$AVATAR_DIR" "$SECRETS_DIR"

# The local token: auth.load_tokens() reads SECRETS_DIR/local-token, and
# SECRETS_DIR is ~/.config/asuna/secrets under this HOME.
printf 'local-test-token\n' > "$SECRETS_DIR/local-token"

printf '<!doctype html>\n<title>fake avatar page</title>\n' > "$AVATAR_DIR/index.html"
printf 'console.log("fake avatar bundle");\n' > "$AVATAR_DIR/avatar.js"
printf 'body { color: #f00; }\n' > "$AVATAR_DIR/avatar.css"
printf 'FAKE-VRM-BYTES' > "$WORK/asuna.vrm"
printf 'FAKE-JPEG-BYTES' > "$WORK/asuna.jpg"

out=$(HOME="$WORK" \
  ASUNA_VRM="$WORK/asuna.vrm" \
  ASUNA_AVATAR="$WORK/asuna.jpg" \
  PYTHONDONTWRITEBYTECODE=1 \
  PYTHONPATH="$REPO/daemon" \
  python3 - "$WORK" <<'PY'
import os
import subprocess
import sys
import threading
import urllib.error
import urllib.request
from http.server import ThreadingHTTPServer

from asuna_companion import auth
from asuna_companion.config import ASUNA_VRM
from asuna_companion.web import CompanionHandler

WORK = sys.argv[1]
AVATAR_DIR = os.path.join(WORK, ".config", "asuna", "avatar")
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


def slurp(path):
    with open(path, "rb") as f:
        return f.read()


auth.load_tokens()
check("load_tokens reads local-token from the temp secrets dir",
      auth.LOCAL_TOKEN == "local-test-token", "the file was not read")

# ASUNA_VRM is an env var with a deployed default: both halves matter, and a
# hardcoded path would pass the route tests below while ignoring the env.
check("ASUNA_VRM is taken from the environment",
      ASUNA_VRM == os.environ["ASUNA_VRM"], ASUNA_VRM)
default_env = {k: v for k, v in os.environ.items() if k != "ASUNA_VRM"}
default = subprocess.run(
    [sys.executable, "-c", "from asuna_companion.config import ASUNA_VRM; print(ASUNA_VRM)"],
    env=default_env, capture_output=True, text=True,
).stdout.strip()
check("ASUNA_VRM defaults to ~/.config/asuna/avatar/asuna.vrm",
      default == os.path.join(WORK, ".config", "asuna", "avatar", "asuna.vrm"),
      default or "the config did not import")

server = ThreadingHTTPServer(("127.0.0.1", 0), CompanionHandler)
threading.Thread(target=server.serve_forever, daemon=True).start()
base = f"http://127.0.0.1:{server.server_address[1]}"


# Proxy-hermetic: an HTTP(S)_PROXY in the environment must not reroute these
# loopback requests, which would test the proxy, not the handler.
opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))


def get(path, token=None):
    req = urllib.request.Request(base + path)
    if token is not None:
        req.add_header("Authorization", f"Bearer {token}")
    try:
        with opener.open(req, timeout=10) as resp:
            return resp.status, resp.headers.get("Content-Type", ""), resp.read()
    except urllib.error.HTTPError as err:
        return err.code, err.headers.get("Content-Type", ""), err.read()


# --- the public page shell, bundle and styles ------------------------------
page = slurp(os.path.join(AVATAR_DIR, "index.html"))
bundle = slurp(os.path.join(AVATAR_DIR, "avatar.js"))
styles = slurp(os.path.join(AVATAR_DIR, "avatar.css"))

status, ctype, body = get("/call")
check("/call is 200 without a token", status == 200, status)
check("/call is text/html", ctype == "text/html", ctype)
check("/call serves the deployed page", body == page)

status, ctype, body = get("/call/avatar.js")
check("/call/avatar.js is 200 without a token", status == 200, status)
check("/call/avatar.js is application/javascript", ctype == "application/javascript", ctype)
check("/call/avatar.js serves the deployed bundle", body == bundle)

status, ctype, body = get("/call/avatar.css")
check("/call/avatar.css is 200 without a token", status == 200, status)
# text/css, not application/css: browsers refuse a stylesheet in standards
# mode unless the MIME type is text/css (the HTML spec's CSS MIME check).
check("/call/avatar.css is text/css", ctype == "text/css", ctype)
check("/call/avatar.css serves the deployed styles", body == styles)

# --- the profile image stays public: it is the page's model fallback ------
status, _, body = get("/api/avatar")
check("/api/avatar stays public", status == 200, status)
check("/api/avatar serves the avatar image", body == slurp(os.environ["ASUNA_AVATAR"]))

# --- the VRM itself is private: it is the user's model, not page code ------
vrm = slurp(ASUNA_VRM)

status, _, _ = get("/api/avatar/vrm")
check("/api/avatar/vrm is 401 without a token", status == 401, status)

status, _, _ = get("/api/avatar/vrm", "not-a-real-token")
check("/api/avatar/vrm is 401 with a wrong token", status == 401, status)

status, ctype, body = get("/api/avatar/vrm", auth.LOCAL_TOKEN)
check("/api/avatar/vrm is 200 with the local token", status == 200, status)
check("/api/avatar/vrm is model/gltf-binary", ctype == "model/gltf-binary", ctype)
check("/api/avatar/vrm serves the model bytes", body == vrm)

# The model is big and can change on a re-deploy, so it is revalidated rather
# than cached blind.
req = urllib.request.Request(base + "/api/avatar/vrm")
req.add_header("Authorization", f"Bearer {auth.LOCAL_TOKEN}")
with opener.open(req, timeout=10) as resp:
    cache = resp.headers.get("Cache-Control", "")
check("/api/avatar/vrm is served with Cache-Control no-cache", cache == "no-cache", cache)

# --- missing files are 404s, not 500s or empty 200s -----------------------
os.unlink(ASUNA_VRM)
status, _, _ = get("/api/avatar/vrm", auth.LOCAL_TOKEN)
check("/api/avatar/vrm is 404 once the model is gone", status == 404, status)
# Auth is checked BEFORE existence: an anonymous request must still be 401,
# not a 404 that would leak whether the file is there.
status, _, _ = get("/api/avatar/vrm")
check("/api/avatar/vrm is 401 anonymously once the model is gone", status == 401, status)

os.unlink(os.path.join(AVATAR_DIR, "avatar.css"))
status, _, _ = get("/call/avatar.css")
check("/call/avatar.css is 404 once the styles are gone", status == 404, status)

server.shutdown()
server.server_close()
print(f"TOTAL\t{passed}\t{failed}")
sys.exit(1 if failed else 0)
PY
); status=$?

tab=$'\t'
pass=0; fail=0
while IFS="$tab" read -r state name rest; do
  case "$state" in
    PASS) pass=$((pass + 1)); printf '  PASS  %s\n' "$name" ;;
    FAIL) fail=$((fail + 1)); printf '  FAIL  %s\n' "$name"; printf '        %s\n' "$rest" ;;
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
