#!/usr/bin/env bash
# Behavioural tests for the daemon's RVC conversion stage and its piper
# fallback (spec: docs/superpowers/specs/2026-12-23-asuna-rebrand-voice-avatar-
# call-design.md, Part B).
#
# The daemon source is loaded as ONE concatenated stream (tests/daemon_source.sh,
# like the other daemon tests) and the pieces under test are sliced out by NAME
# with ast, never by line number, so this suite cannot drift onto the wrong
# function as the package grows. No torch: the fake converter below is a plain
# HTTP server, and the real inference module is never imported.
#
# A fake loopback HTTP server stands in for asuna-rvc so every failure mode the
# fallback exists for - a 500, a timeout, a refused connect - is exercised for
# real rather than mocked at the urllib layer.
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
WORK=$(mktemp -d); trap 'rm -rf "$WORK"' EXIT
PY="$WORK/daemon.py"
"$HERE/daemon_source.sh" > "$PY"

out=$(python3 - "$PY" "$WORK" <<'PY'
import ast, contextlib, io, os, shlex, socket, sys, threading, time, types
import urllib.request
import uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

SRC = open(sys.argv[1]).read()
WORK = sys.argv[2]
TREE = ast.parse(SRC)

results = []


def check(label, cond, detail=""):
    cond = bool(cond)
    results.append(cond)
    if cond:
        print("  PASS  " + label)
    else:
        print("  FAIL  " + label)
        if detail:
            print("        " + str(detail))
    return cond


def top(kind, name):
    """Source of the first top-level `kind` named `name`, or None."""
    for node in TREE.body:
        if isinstance(node, kind) and getattr(node, "name", None) == name:
            return ast.get_source_segment(SRC, node)
    return None


def assign(name):
    """Source of the top-level `name = ...` assignment, or None."""
    for node in TREE.body:
        if (isinstance(node, ast.Assign) and len(node.targets) == 1
                and isinstance(node.targets[0], ast.Name)
                and node.targets[0].id == name):
            return ast.get_source_segment(SRC, node)
    return None


# --------------------------------------------------------------- the config
# Executed from the real source under a chosen environment, so the defaults
# and the env parsing are the daemon's, not a copy repeated in this test.
CONFIG_NAMES = ("ASUNA_RVC_URL", "ASUNA_RVC_ENABLED", "ASUNA_RVC_TIMEOUT")


def load_consts(env):
    ns = {"os": os}
    complete = True
    saved = {}
    for key, value in env.items():
        saved[key] = os.environ.get(key)
        if value is None:
            os.environ.pop(key, None)
        else:
            os.environ[key] = value
    try:
        for name in CONFIG_NAMES:
            segment = assign(name)
            check(f"config defines {name}", segment is not None,
                  "no top-level assignment found")
            if segment is None:
                complete = False
            else:
                exec(segment, ns)
    finally:
        for key, value in saved.items():
            if value is None:
                os.environ.pop(key, None)
            else:
                os.environ[key] = value
    return ns, complete


defaults, complete = load_consts({n: None for n in CONFIG_NAMES})
if complete:
    check("the RVC URL defaults to the loopback converter",
          defaults["ASUNA_RVC_URL"] == "http://127.0.0.1:5067/convert",
          defaults["ASUNA_RVC_URL"])
    check("RVC is enabled by default", bool(defaults["ASUNA_RVC_ENABLED"]),
          defaults["ASUNA_RVC_ENABLED"])
    check("the RVC timeout defaults to 120 s",
          defaults["ASUNA_RVC_TIMEOUT"] == 120, defaults["ASUNA_RVC_TIMEOUT"])

override, complete = load_consts({
    "ASUNA_RVC_URL": "http://127.0.0.1:9/convert",
    "ASUNA_RVC_ENABLED": "0",
    "ASUNA_RVC_TIMEOUT": "7",
})
if complete:
    check("the environment overrides the RVC URL",
          override["ASUNA_RVC_URL"] == "http://127.0.0.1:9/convert",
          override["ASUNA_RVC_URL"])
    # "0" is a STRING until it is parsed; a truthy "0" would leave the stage
    # on when the unit says it is off.
    check("ASUNA_RVC_ENABLED=0 disables the stage",
          not override["ASUNA_RVC_ENABLED"], override["ASUNA_RVC_ENABLED"])
    check("the environment overrides the RVC timeout",
          override["ASUNA_RVC_TIMEOUT"] == 7, override["ASUNA_RVC_TIMEOUT"])

# The unit exports ASUNA_RVC_ENABLED as the STRING "1"/"0" (asuna.nix), and
# hand-written env files say "true"/"false". Both spellings must parse; a
# truthy "0" would leave conversion on when the unit says it is off.
for spelling, wanted in (("1", True), ("0", False),
                         ("true", True), ("false", False)):
    parsed, complete = load_consts({"ASUNA_RVC_ENABLED": spelling})
    if complete:
        check(f'ASUNA_RVC_ENABLED="{spelling}" -> {wanted}',
              bool(parsed["ASUNA_RVC_ENABLED"]) is wanted,
              parsed["ASUNA_RVC_ENABLED"])

# ------------------------------------------------------- the fake converter
PIPER_WAV = b"RIFF\x24\x00\x00\x00WAVEfmt piper-audio"


def converted(body):
    # RIFF-leading like a real WAV: _rvc_wav rejects a 200 body that is not.
    return b"RIFF" + b"RVC-CONVERTED:" + body


HITS = []


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_POST(self):
        length = int(self.headers.get("Content-Length") or 0)
        body = self.rfile.read(length)
        HITS.append({"path": self.path,
                     "ctype": self.headers.get("Content-Type"),
                     "body": body})
        if b"FORCE-500" in body:
            self.send_response(500)
            self.send_header("Content-Length", "0")
            self.end_headers()
            return
        if b"FORCE-SLOW" in body:
            time.sleep(2.0)
        if b"FORCE-GARBAGE" in body:
            payload = b"this is not a wav"
        elif b"FORCE-EMPTY" in body:
            payload = b""
        else:
            payload = converted(body)
        try:
            self.send_response(200)
            self.send_header("Content-Type", "audio/wav")
            self.send_header("Content-Length", str(len(payload)))
            self.end_headers()
            self.wfile.write(payload)
        except OSError:
            pass  # the client already timed out and hung up


server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
server.daemon_threads = True
threading.Thread(target=server.serve_forever, daemon=True).start()
PORT = server.server_address[1]
GOOD_URL = f"http://127.0.0.1:{PORT}/convert"

# A port that was just free: connect() to it is refused.
probe = socket.socket()
probe.bind(("127.0.0.1", 0))
DEAD_PORT = probe.getsockname()[1]
probe.close()
DEAD_URL = f"http://127.0.0.1:{DEAD_PORT}/convert"

# ------------------------------------------------------- the daemon runtime
voices = os.path.join(WORK, "voices")
os.makedirs(voices)
open(os.path.join(voices, "test-voice.onnx"), "w").write("stub")
audio_dir = os.path.join(WORK, "audio")

muxed = []      # WAV bytes handed to ffmpeg
played = []     # WAV bytes handed to pw-play


class FakeProc:
    returncode = 0


def fake_run(cmd, **kwargs):
    if cmd[0] == "pw-play":
        with open(cmd[1], "rb") as fh:
            played.append(fh.read())
        return FakeProc()
    # generate_tts muxes via `bash -c "ffmpeg ... -f mp3 <tmp>"`.
    parts = shlex.split(cmd[-1])
    with open(parts[parts.index("-i") + 1], "rb") as fh:
        muxed.append(fh.read())
    with open(parts[parts.index("mp3") + 1], "wb") as fh:
        fh.write(b"ID3 fake mp3")
    return FakeProc()


runtime_consts, _ = load_consts({
    "ASUNA_RVC_URL": GOOD_URL,
    "ASUNA_RVC_ENABLED": "1",
    "ASUNA_RVC_TIMEOUT": "1",
})
ns = {
    "os": os, "re": __import__("re"), "json": __import__("json"),
    "time": time, "shlex": shlex, "uuid": uuid,
    "subprocess": types.SimpleNamespace(run=fake_run),
    "urllib": __import__("urllib"), "urllib.request": urllib.request,
    "_RVC_WARN_LAST": 0.0,
    "_VOICE_DIR": voices,
    "ASUNA_VOICE": "test-voice",
    "ASUNA_AUDIO_DIR": audio_dir,
    "_tts_wav": lambda text: PIPER_WAV,
    "speech_text": lambda md: md,
}
ns.update({n: runtime_consts[n] for n in CONFIG_NAMES if n in runtime_consts})

NEEDED = ("_rvc_wav", "_warn_rvc_unreachable", "generate_tts", "speak_locally")
for name in NEEDED:
    segment = top(ast.FunctionDef, name)
    if segment is not None:
        exec(segment, ns)
missing = [n for n in NEEDED if n not in ns]
check("the daemon defines _rvc_wav, its warning, and both call sites",
      not missing, ", ".join(missing) + " missing")

if missing:
    print("RESULT %d %d" % (results.count(True), results.count(False)))
    server.shutdown()
    sys.exit(1)


def quiet(fn, *args):
    """Call fn, returning (result, captured stdout)."""
    buf = io.StringIO()
    with contextlib.redirect_stdout(buf):
        result = fn(*args)
    return result, buf.getvalue()


rvc = ns["_rvc_wav"]

# ------------------------------------------------------------- the happy path
HITS.clear()
got = rvc(PIPER_WAV)
check("_rvc_wav returns the service's converted WAV", got == converted(PIPER_WAV),
      got)
last = HITS[-1] if HITS else {}
check("_rvc_wav POSTs the WAV to /convert as audio/wav",
      last.get("path") == "/convert" and last.get("ctype") == "audio/wav"
      and last.get("body") == PIPER_WAV, last)

# ------------------------------------------------------------- failure modes
got, _ = quiet(rvc, PIPER_WAV + b"FORCE-500")
check("a 500 response yields None", got is None, got)

got = rvc(PIPER_WAV + b"FORCE-SLOW")
check("a timeout yields None", got is None, got)

# A 200 is not enough: the body has to be a WAV. Garbage would fail in the
# muxer later (or be published as the reply's audio), so it falls back here.
got, _ = quiet(rvc, PIPER_WAV + b"FORCE-GARBAGE")
check("a 200 with a non-RIFF body yields None", got is None, got)

got, _ = quiet(rvc, PIPER_WAV + b"FORCE-EMPTY")
check("a 200 with an empty body yields None", got is None, got)

ns["ASUNA_RVC_URL"] = DEAD_URL
got = rvc(PIPER_WAV)
check("a refused connection yields None", got is None, got)
ns["ASUNA_RVC_URL"] = GOOD_URL

# The warning is rate-limited, like the TTS one: one failure logs, the next
# minute of failures does not.
ns["_RVC_WARN_LAST"] = 0.0
ns["ASUNA_RVC_URL"] = DEAD_URL
_, first_warning = quiet(rvc, PIPER_WAV)
_, second_warning = quiet(rvc, PIPER_WAV)
ns["ASUNA_RVC_URL"] = GOOD_URL
check("a conversion failure warns once", "WARNING" in first_warning, first_warning)
check("the warning is rate limited", "WARNING" not in second_warning,
      second_warning)

# --------------------------------------------------------- disabled / empty
HITS.clear()
ns["ASUNA_RVC_ENABLED"] = False
got = rvc(PIPER_WAV)
check("the disabled flag returns None without a request",
      got is None and not HITS, f"got {got!r}, {len(HITS)} request(s)")
ns["ASUNA_RVC_ENABLED"] = True

HITS.clear()
got = rvc(b"")
check("empty input returns None without a request",
      got is None and not HITS, f"got {got!r}, {len(HITS)} request(s)")

# ------------------------------------------------- generate_tts: the fallback
muxed.clear()
path = ns["generate_tts"]("hello")
check("generate_tts writes an mp3 when conversion succeeds",
      bool(path) and path.endswith(".mp3") and os.path.exists(path), path)
check("generate_tts muxes the CONVERTED wav on success",
      muxed == [converted(PIPER_WAV)], muxed)

ns["ASUNA_RVC_URL"] = DEAD_URL
muxed.clear()
path = ns["generate_tts"]("hello")
check("generate_tts still writes an mp3 when RVC fails",
      bool(path) and path.endswith(".mp3") and os.path.exists(path), path)
check("... muxing piper's wav as the fallback", muxed == [PIPER_WAV], muxed)

# ---------------------------------------------- speak_locally: the fallback
ns["ASUNA_RVC_URL"] = GOOD_URL
played.clear()
spoken = ns["speak_locally"]("hi")
check("speak_locally speaks when conversion succeeds", spoken is True, spoken)
check("speak_locally plays the CONVERTED wav", played == [converted(PIPER_WAV)],
      played)

ns["ASUNA_RVC_URL"] = DEAD_URL
played.clear()
spoken = ns["speak_locally"]("hi")
check("speak_locally still speaks when RVC fails", spoken is True, spoken)
check("... playing piper's wav as the fallback", played == [PIPER_WAV], played)

# Neither path may leak its temp wav now that a second stage can fail between
# the write and the play.
leftovers = [f for f in os.listdir(audio_dir) if not f.endswith(".mp3")] \
    if os.path.isdir(audio_dir) else []
check("no temp wav leaks into the audio dir", not leftovers, leftovers)

server.shutdown()
failed = results.count(False)
print("RESULT %d %d" % (results.count(True), failed))
sys.exit(1 if failed else 0)
PY
)
status=$?

printf '%s\n' "$out" | grep -v '^RESULT '
pass=$(printf '%s\n' "$out" | sed -n 's/^RESULT \([0-9]*\) [0-9]*$/\1/p')
fail=$(printf '%s\n' "$out" | sed -n 's/^RESULT [0-9]* \([0-9]*\)$/\1/p')

printf '\n  %s passed, %s failed\n' "${pass:-0}" "${fail:-1}"
[ "$status" -eq 0 ] && [ "${fail:-1}" -eq 0 ]
