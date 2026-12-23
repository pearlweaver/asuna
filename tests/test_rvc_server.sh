#!/usr/bin/env bash
# Behavioural tests for the warm RVC conversion service
# (tools/asuna-rvc-server.py), spec: docs/superpowers/specs/
# 2026-12-23-asuna-rebrand-voice-avatar-call-design.md (Part B).
#
# Never imports torch: a stub `asuna_rvc` package earlier on PYTHONPATH stands
# in for the real inference module. The server is started with `python3 -P`
# (Python 3.11+) so the script's OWN directory - which holds the real
# tools/asuna_rvc - is not put on sys.path and cannot shadow the stub.
#
# The stub records enter/exit timestamps so the lock assertion tests the
# SERVER's serialisation, not a lock the stub brought itself.
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$HERE/.." && pwd)"
SERVER="$REPO/tools/asuna-rvc-server.py"

pass=0; fail=0
ok()  { pass=$((pass+1)); printf '  PASS  %s\n' "$1"; }
bad() { fail=$((fail+1)); printf '  FAIL  %s\n' "$1"; printf '        %s\n' "$2"; }

WORK=$(mktemp -d)
SERVER_PID=""
cleanup() {
  [ -n "$SERVER_PID" ] && kill "$SERVER_PID" 2>/dev/null
  [ -n "$SERVER_PID" ] && wait "$SERVER_PID" 2>/dev/null
  rm -rf "$WORK"
}
trap cleanup EXIT

if [ ! -f "$SERVER" ]; then
  bad "tools/asuna-rvc-server.py exists" "missing: $SERVER"
  printf '\n  %d passed, %d failed\n' "$pass" "$fail"
  exit 1
fi
ok "tools/asuna-rvc-server.py exists"

# The inference package must at least parse. py_compile only compiles source;
# it never imports torch, so this stays cheap on a machine without it. The
# bytecode cache is redirected into the work dir to keep the repo clean.
if compile_out=$(PYTHONPYCACHEPREFIX="$WORK/pycache" python3 -m py_compile \
    "$REPO"/tools/asuna_rvc/*.py "$REPO"/tools/asuna_rvc/_rvc/*.py 2>&1); then
  ok "tools/asuna_rvc compiles without importing torch"
else
  bad "tools/asuna_rvc compiles without importing torch" "$compile_out"
fi

# The HTTP server is AF_INET: "::1" cannot be bound and must be rejected up
# front as a usage error (argparse exits 2), not crash later at bind time.
timeout 5 python3 -P "$SERVER" --host ::1 --port 0 >/dev/null 2>&1
host_code=$?
if [ "$host_code" = "2" ]; then
  ok "--host ::1 is rejected (the server is IPv4-only)"
else
  bad "--host ::1 is rejected (the server is IPv4-only)" "exit $host_code"
fi

# --- stub inference module --------------------------------------------------
STUB="$WORK/stub"
mkdir -p "$STUB/asuna_rvc"
: > "$STUB/asuna_rvc/__init__.py"
cat > "$STUB/asuna_rvc/infer.py" <<'PY'
"""Test double for asuna_rvc.infer - records timing, never imports torch."""
import os
import time

MARKER = b"ASUNA-STUB-CONVERTED"
LOG = os.environ.get("ASUNA_STUB_LOG", "")


def _log(event):
    if LOG:
        with open(LOG, "a") as fh:
            fh.write("%s %.6f\n" % (event, time.time()))


class VoiceConverter:
    def __init__(self):
        pass

    def convert_wav(self, wav):
        _log("enter")
        try:
            time.sleep(0.6)
            if b"INVALID" in wav:
                raise ValueError("stub invalid audio")
            if b"FAIL" in wav:
                raise RuntimeError("stub conversion failure")
            return wav + MARKER
        finally:
            _log("exit")
PY

# A port nobody is using; the real unit owns 5067 and this test must not need
# it stopped.
PORT=$(python3 -c 'import socket
s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1]); s.close()')
BASE="http://127.0.0.1:$PORT"

ASUNA_STUB_LOG="$WORK/stub.log" PYTHONPATH="$STUB" \
  python3 -P "$SERVER" --host 127.0.0.1 --port "$PORT" \
  >"$WORK/server.log" 2>&1 &
SERVER_PID=$!

# --- wait for /health -------------------------------------------------------
ready=0
for _ in $(seq 1 100); do
  if curl -fsS "$BASE/health" >/dev/null 2>&1; then ready=1; break; fi
  if ! kill -0 "$SERVER_PID" 2>/dev/null; then break; fi
  sleep 0.1
done
if [ "$ready" -ne 1 ]; then
  bad "server starts and answers /health" "server log: $(cat "$WORK/server.log")"
  printf '\n  %d passed, %d failed\n' "$pass" "$fail"
  exit 1
fi

# 1. /health
code=$(curl -s -o "$WORK/health.json" -w '%{http_code}' "$BASE/health")
body=$(cat "$WORK/health.json")
if [ "$code" = "200" ] && [ "$body" = '{"status":"ok"}' ]; then
  ok "/health returns 200 {\"status\":\"ok\"}"
else
  bad "/health returns 200 {\"status\":\"ok\"}" "got $code: $body"
fi

# A WAV-shaped body: only the RIFF/WAVE header is structurally required; the
# stub never decodes audio.
printf 'RIFF\x2c\x00\x00\x00WAVEfmt stub-payload' > "$WORK/in.wav"

# 2. /convert round-trip
code=$(curl -s -D "$WORK/headers" -o "$WORK/out.bin" -w '%{http_code}' \
  -H 'Content-Type: audio/wav' --data-binary "@$WORK/in.wav" "$BASE/convert")
if [ "$code" = "200" ] \
   && cmp -s <(cat "$WORK/in.wav"; printf 'ASUNA-STUB-CONVERTED') "$WORK/out.bin"; then
  ok "/convert returns the converter's WAV bytes"
else
  bad "/convert returns the converter's WAV bytes" "status $code, body $(head -c 80 "$WORK/out.bin" | od -c | head -2)"
fi
if grep -qi '^content-type: audio/wav' "$WORK/headers"; then
  ok "/convert responds with Content-Type audio/wav"
else
  bad "/convert responds with Content-Type audio/wav" "$(grep -i '^content-type' "$WORK/headers" || echo 'no content-type header')"
fi

# 3. empty body -> 400
code=$(curl -s -o /dev/null -w '%{http_code}' -X POST -H 'Content-Type: audio/wav' \
  --data-binary '' "$BASE/convert")
[ "$code" = "400" ] && ok "empty body -> 400" || bad "empty body -> 400" "got $code"

# ... and a body that is not a WAV at all -> 400, not a converter crash
code=$(curl -s -o /dev/null -w '%{http_code}' -X POST -H 'Content-Type: audio/wav' \
  --data-binary 'this is not a wav' "$BASE/convert")
[ "$code" = "400" ] && ok "non-WAV body -> 400" || bad "non-WAV body -> 400" "got $code"

# 4. converter raises -> 500 with a short JSON error
printf 'RIFF\x2c\x00\x00\x00WAVEfmt FAIL' > "$WORK/fail.wav"
code=$(curl -s -o "$WORK/error.json" -w '%{http_code}' \
  -H 'Content-Type: audio/wav' --data-binary "@$WORK/fail.wav" "$BASE/convert")
if [ "$code" = "500" ] && python3 -c '
import json, sys
doc = json.load(open(sys.argv[1]))
assert isinstance(doc.get("error"), str) and doc["error"], doc
assert "stub conversion failure" in doc["error"], doc
' "$WORK/error.json"; then
  ok "conversion failure -> 500 JSON error"
else
  bad "conversion failure -> 500 JSON error" "status $code, body $(cat "$WORK/error.json" 2>/dev/null)"
fi

# ... but a converter ValueError is bad input, not a server fault -> 400
printf 'RIFF\x2c\x00\x00\x00WAVEfmt INVALID' > "$WORK/invalid.wav"
code=$(curl -s -o "$WORK/invalid.json" -w '%{http_code}' \
  -H 'Content-Type: audio/wav' --data-binary "@$WORK/invalid.wav" "$BASE/convert")
if [ "$code" = "400" ] && grep -q 'invalid audio' "$WORK/invalid.json"; then
  ok "converter ValueError -> 400"
else
  bad "converter ValueError -> 400" "status $code, body $(cat "$WORK/invalid.json" 2>/dev/null)"
fi

# 5. concurrent requests are serialised by the server's lock
: > "$WORK/stub.log"
curl -s -o "$WORK/c1.bin" -H 'Content-Type: audio/wav' \
  --data-binary "@$WORK/in.wav" "$BASE/convert" &
C1=$!
curl -s -o "$WORK/c2.bin" -H 'Content-Type: audio/wav' \
  --data-binary "@$WORK/in.wav" "$BASE/convert" &
C2=$!
wait "$C1" "$C2"
both_ok=1
cmp -s <(cat "$WORK/in.wav"; printf 'ASUNA-STUB-CONVERTED') "$WORK/c1.bin" || both_ok=0
cmp -s <(cat "$WORK/in.wav"; printf 'ASUNA-STUB-CONVERTED') "$WORK/c2.bin" || both_ok=0
if [ "$both_ok" -eq 1 ]; then
  ok "two concurrent requests both complete"
else
  bad "two concurrent requests both complete" "a response was missing or wrong"
fi
if python3 - "$WORK/stub.log" <<'PY'
import sys

events = []
for line in open(sys.argv[1]):
    event, stamp = line.split()
    events.append((float(stamp), event))
events.sort()
kinds = [event for _, event in events]
# The second request must not enter before the first has left: the server
# holds a lock across conversion. Without one both enters happen up front
# and this ordering is ["enter", "enter", "exit", "exit"].
assert kinds == ["enter", "exit", "enter", "exit"], kinds
PY
then
  ok "the second concurrent request waits for the first (lock)"
else
  bad "the second concurrent request waits for the first (lock)" "timestamps overlap: $(cat "$WORK/stub.log" | tr '\n' ' ')"
fi

# ... and the server is still alive after all of it
if kill -0 "$SERVER_PID" 2>/dev/null; then
  ok "server survives every request"
else
  bad "server survives every request" "$(cat "$WORK/server.log")"
fi

printf '\n  %d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ] || exit 1
