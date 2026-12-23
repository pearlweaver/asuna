#!/usr/bin/env bash
# Behavioural tests for blank voice turns, whisper transcript cleanup, and
# call-turn tagging in the vault log (spec: docs/superpowers/specs/
# 2026-12-23-asuna-rebrand-voice-avatar-call-design.md, task G1).
#
# The daemon source is loaded as ONE concatenated stream (tests/daemon_source.sh,
# like the other daemon tests) and the pieces under test are sliced out by NAME
# with ast, never by line number, so this suite cannot drift onto the wrong
# function as the package grows.
#
# The /api/voice handler is exercised with a fake `self` and the REAL
# _parse_multipart_field, and transcribe_audio runs for real against a fake
# whisper-cli, so a blank turn is tested through the same cleaning path the
# daemon uses - not a stub that would keep passing if the cleaning were removed.
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
WORK=$(mktemp -d); trap 'rm -rf "$WORK"' EXIT
PY="$WORK/daemon.py"
"$HERE/daemon_source.sh" > "$PY"

out=$(python3 - "$PY" "$WORK" <<'PY'
import ast, os, re, sys, tempfile, types, uuid
from datetime import datetime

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


def method(class_name, name):
    """Source of method `name` inside class `class_name`, or None."""
    for node in TREE.body:
        if isinstance(node, ast.ClassDef) and node.name == class_name:
            for item in node.body:
                if isinstance(item, ast.FunctionDef) and item.name == name:
                    return ast.get_source_segment(SRC, item)
    return None


# A throwaway HOME so transcribe_audio's whisper model lookup never touches the
# real one: the model file is pre-created, so no download is attempted.
HOME = os.path.join(WORK, "home")
MODELS = os.path.join(HOME, ".local", "share", "whisper-cpp", "models")
os.makedirs(MODELS, exist_ok=True)
open(os.path.join(MODELS, "ggml-test-model.bin"), "w").write("stub")
os.environ["HOME"] = HOME

# ------------------------------------------------- 1. transcript cleanup
print("=== whisper output is cleaned ===")
SPEECH = {"re": re}
for name in ("_SEGMENT_MARKER_RE", "_BLANK_AUDIO_RE"):
    seg = assign(name)
    check(f"speech.py defines {name}", seg is not None, "no top-level assignment")
    if seg:
        exec(seg, SPEECH)

clean_src = top(ast.FunctionDef, "clean_transcript")
have_clean = check("speech.py defines clean_transcript", clean_src is not None)
if clean_src:
    exec(clean_src, SPEECH)

SAMPLE = ("[00:00:00.000 --> 00:00:03.500]   Hello there.\n"
          "[00:00:03.500 --> 00:00:05.000]   [BLANK_AUDIO]")


def cleaned(raw):
    try:
        return SPEECH["clean_transcript"](raw)
    except Exception as e:  # a broken slice must read as FAIL, not crash the run
        return f"<error: {e}>"


if have_clean:
    cases = [
        ("the sample keeps only the speech", SAMPLE, "Hello there."),
        ("a lone blank marker is empty", "[BLANK_AUDIO]", ""),
        ("a blank marker with surrounding spaces is empty", "   [BLANK_AUDIO]  ", ""),
        ("empty output is empty", "", ""),
        ("whitespace-only output is empty", "  \n\t ", ""),
        ("(laughter) is real content and is kept",
         "[00:00:00.000 --> 00:00:01.000]   (laughter)", "(laughter)"),
        ("segments collapse into one line",
         "[00:00:00.000 --> 00:00:01.000]   Wait.\n"
         "[00:00:01.000 --> 00:00:02.000]   What?", "Wait. What?"),
        ("a bare time inside speech survives",
         "[00:00:00.000 --> 00:00:01.000]   we met at 12:30", "we met at 12:30"),
        ("a marker directly followed by text is stripped",
         "[00:00:00.000 --> 00:00:01.000]hi", "hi"),
        ("an indented marker is still leading",
         "  [00:00:00.000 --> 00:00:01.000]   hi", "hi"),
    ]
    for label, raw, want in cases:
        got = cleaned(raw)
        check(label, got == want, f"got {got!r}, want {want!r}")

print("=== transcribe_audio returns the cleaned text ===")
WHISPER = {"stdout": SAMPLE}
TRANS = {"os": os, "re": re,
         # The wav conversion is exercised for real by
         # tests/test_voice_transcription.sh; here it is stubbed out so this
         # suite keeps testing the cleaning path only.
         "_convert_to_wav": lambda path: None,
         "subprocess": types.SimpleNamespace(
             run=lambda *a, **k: types.SimpleNamespace(
                 stdout=WHISPER["stdout"], returncode=0)),
         # The model is a runtime setting now (asuna_companion.settings).
         "runtime_settings": types.SimpleNamespace(
             get=lambda key: {"whisper_model": "test-model"}.get(key)),
         "ASUNA_WHISPER_LANG": "en"}
if have_clean:
    TRANS["clean_transcript"] = SPEECH["clean_transcript"]
trans_src = top(ast.FunctionDef, "transcribe_audio")
have_trans = check("speech.py defines transcribe_audio", trans_src is not None)
if trans_src:
    exec(trans_src, TRANS)

if have_trans and have_clean:
    got = TRANS["transcribe_audio"]("clip.webm")
    check("transcribe_audio cleans whisper's segments", got == "Hello there.", repr(got))
    WHISPER["stdout"] = "  [BLANK_AUDIO]  "
    got = TRANS["transcribe_audio"]("clip.webm")
    check('transcribe_audio turns silence into ""', got == "", repr(got))
    WHISPER["stdout"] = SAMPLE

# ------------------------------------------------------ 2. blank /api/voice
print("=== /api/voice drops blank turns ===")
VOICE_DIR = os.path.join(WORK, "voice")
os.makedirs(VOICE_DIR, exist_ok=True)
BOUND = "TESTBOUND"


def multipart(fields, header="Content-Disposition"):
    body = b""
    for name, value in fields:
        body += (f"--{BOUND}\r\n{header}: form-data; "
                 f'name="{name}"\r\n\r\n').encode() + value + b"\r\n"
    return body + f"--{BOUND}--\r\n".encode()


def voice_body(call_id=None, tier=None):
    fields = [("audio", b"fake-webm-bytes")]
    if tier is not None:
        fields.append(("tier", str(tier).encode()))
    if call_id is not None:
        fields.append(("call_id", call_id))
    return multipart(fields)


MP = {}
have_mp = True
for name in ("_parse_multipart_field", "_parse_multipart_audio"):
    mp_src = method("CompanionHandler", name)
    have_mp &= check(f"web.py defines {name}", mp_src is not None)
    if mp_src:
        exec(mp_src, MP)

if have_mp:
    # HTTP header names are case-insensitive: browsers/curl capitalise
    # Content-Disposition, Dio (the Flutter app) sends it lowercase. Both
    # must parse or every app voice upload 400s with "no audio field".
    # The sliced source is the unbound method, so pass a dummy self.
    class _Self:
        pass

    parse = MP["_parse_multipart_field"]
    for header in ("Content-Disposition", "content-disposition",
                   "CONTENT-DISPOSITION"):
        parsed = parse(_Self(), multipart([("audio", b"abc")], header=header),
                       BOUND, "audio")
        check(f"{header} multipart part is parsed", parsed == b"abc", parsed)
    parsed = parse(_Self(), multipart([("Audio", b"abc")]), BOUND, "audio")
    check("the field name itself stays case-sensitive", parsed is None, parsed)

PROCESSED = []


def fake_process(message, tier, source, **kwargs):
    PROCESSED.append(dict(message=message, tier=tier, source=source, **kwargs))
    return ("reply", False, False, None, None, None, None, None)


class FakeHandler:
    if have_mp:
        _parse_multipart_field = MP["_parse_multipart_field"]
        _parse_multipart_audio = MP["_parse_multipart_audio"]

    def __init__(self, raw, tier=1, tier_error=None):
        self.headers = {"Content-Type": f"multipart/form-data; boundary={BOUND}"}
        self._raw = raw
        self._tier = tier
        self._tier_error = tier_error
        self.sent = []

    def read_body(self):
        return self._raw

    def send_json(self, code, data):
        self.sent.append((code, data))

    def get_source(self):
        return "remote"

    def get_effective_tier(self, requested=None):
        return (self._tier, self._tier_error)

    def _reply_media(self, *args):
        return (None, None)


HANDLER = {"os": os, "re": re, "tempfile": tempfile, "uuid": uuid,
           "ASUNA_VOICE_DIR": VOICE_DIR,
           "_clip_url": lambda clip_id: f"/api/clip/{clip_id}" if clip_id is not None else None,
           "transcribe_audio": TRANS.get("transcribe_audio"),
           "process_message": fake_process}
hv_src = method("CompanionHandler", "handle_voice")
have_hv = check("web.py defines handle_voice", hv_src is not None)
if hv_src:
    exec(hv_src, HANDLER)


def run_voice(raw):
    h = FakeHandler(raw)
    try:
        HANDLER["handle_voice"](h)
        return h, None
    except Exception as e:  # a broken slice must read as FAIL, not crash the run
        return h, e


if have_hv and have_trans and have_clean and have_mp:
    WHISPER["stdout"] = "[BLANK_AUDIO]"
    PROCESSED.clear()
    h, err = run_voice(voice_body())
    check("a blank clip runs without error", err is None, err)
    check("a blank clip returns the blank payload",
          h.sent == [(200, {"transcript": "", "text": None, "clip": None,
                            "voice": None, "tier": 1, "blank": True})], h.sent)
    check("a blank clip never reaches process_message", PROCESSED == [], PROCESSED)
    check("a blank clip deletes the stored voice copy",
          os.listdir(VOICE_DIR) == [], os.listdir(VOICE_DIR))

    WHISPER["stdout"] = "[00:00:00.000 --> 00:00:01.000]   hello"
    PROCESSED.clear()
    h, err = run_voice(voice_body())
    check("speech still runs exactly one turn",
          err is None and len(PROCESSED) == 1
          and PROCESSED[0]["message"] == "hello", (err, PROCESSED))
    check("the reply is returned to the client",
          bool(h.sent) and h.sent[-1][1].get("text") == "reply", h.sent)

    # The call id is written into the vault markdown: only the allowlisted
    # shape may get through, and invalid/absent means "no call id".
    call_ids = [
        (b"4f2c9a1e", "4f2c9a1e"),
        (b"abcd", "abcd"),
        (b"A1-b2-C3-d4", "A1-b2-C3-d4"),
        (None, None),
        (b"abc", None),
        (b"has space", None),
        (b"4f2c9a1e\n## INJECTED", None),
        (b"x" * 65, None),
    ]
    for supplied, want in call_ids:
        PROCESSED.clear()
        h, err = run_voice(voice_body(call_id=supplied))
        got = PROCESSED[0].get("call_id") if PROCESSED else "<no turn>"
        check("call_id %r -> %r" % (supplied, want),
              err is None and got == want, f"got {got!r} (error: {err})")

# --------------------------------------------- 3. call id in the vault header
print("=== the vault header carries the call id ===")
VAULT = os.path.join(WORK, "vault")
HIST = {"os": os, "re": re, "datetime": datetime,
        "ASUNA_VAULT": VAULT, "ASUNA_VOICE_DIR": VOICE_DIR}
log_src = top(ast.FunctionDef, "log_request")
have_log = check("history.py defines log_request", log_src is not None)
if log_src:
    exec(log_src, HIST)

day_path = None
logged = False
if have_log:
    try:
        HIST["log_request"]("first words", "first reply", 1, False,
                            source="remote", call_id="4f2c9a1e")
        HIST["log_request"]("stopped words", "Stopped.", 2, False,
                            source="local", call_id="A1-b2-C3-d4", interrupted=True)
        HIST["log_request"]("plain words", "plain reply", 1, False, source="remote")
        logged = True
    except Exception as e:  # a broken slice must read as FAIL, not crash the run
        check("log_request accepts call_id and interrupted", False, e)
if logged:
    conv_dir = os.path.join(VAULT, "Conversations")
    day_path = os.path.join(conv_dir, os.listdir(conv_dir)[0])
    content = open(day_path).read()
    headers = [l for l in content.splitlines() if l.startswith("## ")]
    check("a call turn's header carries the call id",
          len(headers) > 0 and re.fullmatch(
              r"## \d{2}:\d{2} — Tier 1 \(remote, call 4f2c9a1e\)", headers[0]) is not None,
          headers)
    check("an interrupted turn's header is marked",
          len(headers) > 1 and re.fullmatch(
              r"## \d{2}:\d{2} — Tier 2 \(local, call A1-b2-C3-d4\) \[interrupted\]",
              headers[1]) is not None, headers)
    check("a plain turn's header keeps its old shape",
          len(headers) > 2 and re.fullmatch(
              r"## \d{2}:\d{2} — Tier 1 \(remote\)", headers[2]) is not None, headers)
    check("the block body is unchanged",
          "- **Input:** first words" in content
          and "- **Response:** first reply" in content, content)

# --------------------------------------------------- 4. parsing the day log
print("=== the day log parses back ===")
PARSE = {"re": re}
# Every HISTORY_* pattern the parser consults, not just the header one.
for name in ("HISTORY_HEADER_RE", "HISTORY_INPUT_RE", "HISTORY_VOICE_RE",
             "HISTORY_RESPONSE_RE", "HISTORY_FILE_RE"):
    seg = assign(name)
    if name == "HISTORY_HEADER_RE":
        hdr = check(f"history.py defines {name}", seg is not None)
    else:
        check(f"history.py defines {name}", seg is not None)
    if seg:
        exec(seg, PARSE)
parse_src = top(ast.FunctionDef, "_parse_log_file")
have_parse = check("history.py defines _parse_log_file", parse_src is not None)
if parse_src:
    exec(parse_src, PARSE)

if have_parse and hdr and day_path:
    entries = PARSE["_parse_log_file"](day_path)
    check("all three logged turns parse", len(entries) == 3, entries)
    if len(entries) == 3:
        first, second, third = entries
        check("the call id round-trips",
              first.get("call_id") == "4f2c9a1e", first)
        check("a normal entry is not marked interrupted",
              first.get("interrupted") is False, first)
        check("the interrupted entry round-trips",
              second.get("interrupted") is True
              and second.get("call_id") == "A1-b2-C3-d4", second)
        check("the plain entry has no call id",
              third.get("call_id") is None and third.get("interrupted") is False,
              third)
        check("source and tier still parse",
              (first.get("source"), first.get("tier")) == ("remote", 1)
              and third.get("source") == "remote", entries)

    old_path = os.path.join(WORK, "old-day.md")
    with open(old_path, "w") as f:
        f.write("## 09:15 — Tier 2 (remote)\n\n"
                "- **Input:** old words\n- **Response:** old reply\n\n"
                "## 09:16 — Tier 0 (local)\n\n"
                "- **Input:** cmd\n- **Response:** ok\n")
    old = PARSE["_parse_log_file"](old_path)
    check("an old-style header still parses", len(old) == 2, old)
    if len(old) == 2:
        check("an old entry defaults call_id to None and interrupted to False",
              "call_id" in old[0] and old[0]["call_id"] is None
              and "interrupted" in old[0] and old[0]["interrupted"] is False
              and old[1].get("call_id") is None, old)
        check("old entries keep their fields",
              old[0]["tier"] == 2 and old[0]["source"] == "remote"
              and old[0]["input"] == "old words"
              and old[0]["response"] == "old reply", old[0])

# ------------------- 5. a normal call turn reaches the vault end-to-end
# The groups above test each link in isolation: /api/voice forwards call_id to
# process_message, and log_request renders a call id. This one joins them -
# handle_voice -> the REAL process_message -> the REAL log_request - so a link
# that silently drops call_id (the bug this section exists for) goes red.
print("=== a normal call turn reaches the vault with its call id ===")
E2E_VAULT = os.path.join(WORK, "vault-e2e")
HIST["ASUNA_VAULT"] = E2E_VAULT


class FakeTurn:
    pass


def fake_run_turn(sid, port, message, tier, image_path=None, cleanup_paths=None):
    return {"kind": "reply",
            "reply": ("e2e reply", False, False, False, None),
            "turn": FakeTurn()}


PROCESS = {
    "capture_screenshot": lambda: (None, None),
    "is_screen_vision_request": lambda text: False,
    "is_destructive": lambda text: False,
    "session_mgr": types.SimpleNamespace(get_session=lambda tier: "sid"),
    "SERVER_PORT_T1": 13101,
    "SERVER_PORT_T2": 13102,
    "run_opencode_turn": fake_run_turn,
    "log_request": HIST.get("log_request"),
    "log_memory_mismatch": lambda *a, **k: None,
    "is_memory_worthy": lambda text: False,
    "format_text_attachments": lambda atts: "",
    "attachment_manifest_line": lambda text, atts: text,
    "_delete_paths": lambda paths: None,
    "_permission_payload": lambda permission, tier: {},
    "extract_reaction": lambda text: (text, None),
}
process_src = top(ast.FunctionDef, "process_message")
have_pm = check("conversation.py defines process_message", process_src is not None)
if process_src:
    exec(process_src, PROCESS)

if have_pm and have_hv and have_trans and have_clean and have_mp and have_log:
    def joined_process(message, tier, source, **kwargs):
        PROCESSED.append(dict(message=message, tier=tier, source=source, **kwargs))
        return PROCESS["process_message"](message, tier, source, **kwargs)

    HANDLER["process_message"] = joined_process
    WHISPER["stdout"] = "[00:00:00.000 --> 00:00:01.000]   hello there"
    PROCESSED.clear()
    h, err = run_voice(voice_body(call_id=b"4f2c9a1e"))
    check("the voice turn runs", err is None and len(PROCESSED) == 1,
          (err, PROCESSED))
    conv = os.path.join(E2E_VAULT, "Conversations")
    day_files = os.listdir(conv) if os.path.isdir(conv) else []
    headers = []
    if day_files:
        headers = [l for l in open(os.path.join(conv, day_files[0])).read().splitlines()
                   if l.startswith("## ")]
    check("a completed call turn is written with its call id",
          len(headers) == 1 and "(remote, call 4f2c9a1e)" in headers[0], headers)
    check("a completed turn is not marked interrupted",
          len(headers) == 1 and "[interrupted]" not in headers[0], headers)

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
