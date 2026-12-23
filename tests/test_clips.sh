#!/usr/bin/env bash
# Tests for the authentic-clip voice: the catalog, the reaction tags and the
# /api/clip/<id> route (spec: docs/superpowers/specs/2026-12-23-asuna-rebrand-
# voice-avatar-call-design.md, H1 batch).
#
# The daemon's voice is a fixed catalog of 330 recorded WAVs now, selected by a
# model-chosen trailing [[reaction:tag]]. This suite pins every link:
#
#   1. the catalog loads all 330 entries from the real index and a crafted
#      index cannot smuggle a path out of the clips dir,
#   2. every allowlisted tag resolves to an existing file,
#   3. a trailing tag is stripped from the reply and mapped to a clip id;
#      an unknown tag is stripped too and yields no clip,
#   4. GET /api/clip/<id> is bearer-auth, audio/wav, and rejects bad ids,
#   5. no reply payload carries `audio` any more - it carries `clip`,
#   6. process_message logs and returns the STRIPPED text plus the clip id.
#
# Like the other daemon tests, the source is loaded as the real package (or as
# one concatenated stream for the ast slice) and the route test runs the REAL
# CompanionHandler on an ephemeral loopback port. Every assertion was observed
# failing against a mutation before this suite was trusted; the mutations are
# listed in the task report.
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$HERE/.." && pwd)"
CLIPS="$REPO/assets/voices/asuna"

WORK=$(mktemp -d); trap 'rm -rf "$WORK"' EXIT

SECRETS_DIR="$WORK/.config/asuna/secrets"
mkdir -p "$SECRETS_DIR"
printf 'local-test-token\n' > "$SECRETS_DIR/local-token"

out=$(HOME="$WORK" \
  ASUNA_CLIPS_DIR="$CLIPS" \
  PYTHONDONTWRITEBYTECODE=1 \
  PYTHONPATH="$REPO/daemon" \
  python3 - "$REPO" "$CLIPS" <<'PY' 2>&1
import ast
import json
import os
import re
import shutil
import sys
import tempfile
import threading
import types
import urllib.error
import urllib.request
from http.server import ThreadingHTTPServer

REPO, CLIPS = sys.argv[1], sys.argv[2]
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


from asuna_companion import auth, clips, web  # noqa: E402

# ---------------------------------------------------------------- the catalog
group("catalog")
check("the catalog loads all 330 clips", len(clips.CLIPS) == 330, len(clips.CLIPS))
check("every catalog entry is a plain .wav basename",
      all(os.path.basename(n) == n and n.endswith(".wav")
          and "\\" not in n for n in clips.CLIPS.values()),
      [n for n in clips.CLIPS.values() if os.path.basename(n) != n][:3])
check("the catalog keys are the CSV indexes 1..330",
      sorted(clips.CLIPS) == list(range(1, 331)), sorted(clips.CLIPS)[:5])

# A hostile index must not be able to point a clip outside the clips dir. The
# loader is name-based: anything that is not a bare .wav basename is skipped,
# and the first row for an index wins.
crafted = tempfile.mkdtemp(prefix="crafted-index-")
try:
    with open(os.path.join(crafted, "translations_index.csv"), "w") as f:
        f.write(
            "Index,Original Filename,Japanese,English Translation,New Filename\n"
            "1,x.wav,あ,Hello,ok.wav\n"
            "2,y.wav,い,Evil,../evil.wav\n"
            "3,z.wav,う,Evil,sub/evil.wav\n"
            "4,w.wav,え,Evil,/abs/evil.wav\n"
            "5,v.wav,お,Evil,noext\n"
            "1,dup.wav,あ,Hello,dup.wav\n"
            "6,u.wav,か,Hello,ok2.wav\n"
        )
    rows = clips.read_index(crafted)
    catalog = clips.build_catalog(rows)
    check("a traversal filename is never catalogued",
          catalog.get(2) is None and catalog.get(3) is None
          and catalog.get(4) is None, catalog)
    check("a non-wav filename is never catalogued", catalog.get(5) is None, catalog)
    check("a duplicate index keeps the first row", catalog.get(1) == "ok.wav", catalog)
    check("the valid rows survive", catalog.get(6) == "ok2.wav", catalog)
finally:
    shutil.rmtree(crafted, ignore_errors=True)
check("a missing clips dir yields an empty catalog",
      clips.read_index("/nonexistent-clips-dir") == [], "read_index did not return []")

# ------------------------------------------------------------ reaction tags
group("reaction tags")
check("twenty-five reaction tags are allowlisted", len(clips.ALLOWED_TAGS) == 25,
      clips.ALLOWED_TAGS)
check("the tag vocabulary has no duplicates",
      len(set(clips.ALLOWED_TAGS)) == len(clips.ALLOWED_TAGS), clips.ALLOWED_TAGS)
check("every tag is lowercase letters (the tag route's shape)",
      all(re.fullmatch(r"[a-z]{3,24}", tag) for tag in clips.ALLOWED_TAGS),
      [tag for tag in clips.ALLOWED_TAGS if not re.fullmatch(r"[a-z]{3,24}", tag)])
for tag in clips.ALLOWED_TAGS:
    path = clips.resolve(tag)
    check(f"tag '{tag}' resolves to an existing clip",
          bool(path) and os.path.isfile(path) and os.path.dirname(path) == CLIPS,
          path)
check("every allowlisted tag is mapped",
      set(clips.ALLOWED_TAGS) == set(clips.REACTION_TAGS),
      sorted(clips.REACTION_TAGS))
check("every tag maps to a non-empty list of ids",
      all(isinstance(clips.REACTION_TAGS.get(tag), (list, tuple))
          and clips.REACTION_TAGS[tag] for tag in clips.ALLOWED_TAGS),
      clips.REACTION_TAGS)
check("an unknown tag resolves to None", clips.resolve("nonsense") is None,
      clips.resolve("nonsense"))
check("the tag map is deterministic (rebuilt from the same rows)",
      clips.REACTION_TAGS == clips.build_reaction_map(clips.read_index(CLIPS)),
      clips.REACTION_TAGS)

# Rotation: a tag with several matching lines cycles through all of them and
# wraps; a tag with one match is stable. The sequence may start anywhere (other
# checks above already consumed rotations), so the test compares period, not
# offset.
variants = list(clips.REACTION_TAGS["yes"])
check("'yes' has several variants to rotate through", len(variants) > 1, variants)
n = len(variants)
seq = [clips.resolve("yes") for _ in range(2 * n)]
check("rotation visits every variant once per cycle",
      set(seq) == {clips.clip_path(v) for v in variants}, seq)
check("rotation wraps after the last variant", seq[:n] == seq[n:], seq)
check("a single-variant tag always returns the same clip",
      len({clips.resolve("greeting") for _ in range(3)}) == 1,
      clips.REACTION_TAGS["greeting"])

group("clip ids")
bad_ids = ["../1", "1/../2", "../../etc/passwd", "", "1000", "-1", "1 ",
           "1.wav", "abc", "1\n", None]
for bad in bad_ids:
    check(f"clip_path rejects {bad!r}", clips.clip_path(bad) is None,
          clips.clip_path(bad))
good = clips.clip_path("1")
check("clip_path accepts a real id as str",
      good is not None and os.path.dirname(good) == CLIPS
      and os.path.isfile(good), good)
check("clip_path accepts a real id as int",
      clips.clip_path(1) == good, clips.clip_path(1))
check("clip_path rejects an unknown but well-formed id",
      clips.clip_path("999") is None, clips.clip_path("999"))

# --------------------------------------------------------------- extraction
group("reaction extraction")
text, cid = clips.extract_reaction("Hello there [[reaction:greeting]]")
check("a known tag is stripped from the text", text == "Hello there", repr(text))
check("a known tag yields one of its clip ids",
      cid in clips.REACTION_TAGS["greeting"], cid)
text, cid = clips.extract_reaction("Hm [[reaction:nonsense]]")
check("an unknown tag is stripped too", text == "Hm", repr(text))
check("an unknown tag yields no clip", cid is None, cid)
text, cid = clips.extract_reaction("no tag here")
check("plain text is untouched", (text, cid) == ("no tag here", None), (text, cid))
text, cid = clips.extract_reaction("She laughed. [[reaction:laugh]] Then she left.")
check("a mid-message known tag is stripped",
      text == "She laughed. Then she left.", repr(text))
check("a mid-message known tag yields a clip",
      cid in clips.REACTION_TAGS["laugh"], cid)
text, cid = clips.extract_reaction("Hm [[reaction:nonsense]] more words")
check("an unknown marker mid-message is stripped", text == "Hm more words", repr(text))
check("an unknown marker mid-message yields no clip", cid is None, cid)
text, cid = clips.extract_reaction("Done.\n[[reaction:thanks]]\n")
check("a tag on its own final line is stripped",
      text == "Done." and cid in clips.REACTION_TAGS["thanks"], (text, cid))
text, cid = clips.extract_reaction("Two [[reaction:laugh]] [[reaction:bye]]")
check("two markers are both stripped", text == "Two", repr(text))
check("two markers yield one clip, the first resolvable one",
      cid in clips.REACTION_TAGS["laugh"], cid)
text, cid = clips.extract_reaction(
    "One [[reaction:nonsense]] two [[reaction:greeting]] three [[reaction:bye]]")
check("every marker is stripped, known or not", text == "One two three", repr(text))
check("the first RESOLVABLE marker wins over later ones",
      cid in clips.REACTION_TAGS["greeting"], cid)
text, cid = clips.extract_reaction("Hi [[reaction:greeting]] there")
check("the marker's gap collapses to a single space", text == "Hi there", repr(text))
check("no leftover double space", "  " not in text, repr(text))
text, cid = clips.extract_reaction("Wait [[reaction:hmm]], really?")
check("no space is left before punctuation", text == "Wait, really?", repr(text))
text, cid = clips.extract_reaction("[[reaction:greeting]] Leading marker")
check("a leading marker leaves no leading space", text == "Leading marker", repr(text))
check("None is tolerated", clips.extract_reaction(None) == (None, None),
      clips.extract_reaction(None))

# -------------------------------------------------------------- the /api/clip route
group("/api/clip/<id> route")
auth.load_tokens()
check("load_tokens reads local-token from the temp secrets dir",
      auth.LOCAL_TOKEN == "local-test-token", "the file was not read")

server = ThreadingHTTPServer(("127.0.0.1", 0), web.CompanionHandler)
threading.Thread(target=server.serve_forever, daemon=True).start()
base = f"http://127.0.0.1:{server.server_address[1]}"
opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))


def request(path, body=None, token=None):
    """(status, content-type, body-bytes) - or (None, '', error) if the
    handler died, which is what a pre-implementation unpack mismatch does."""
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(base + path, data=data)
    if body is not None:
        req.add_header("Content-Type", "application/json")
    if token is not None:
        req.add_header("Authorization", f"Bearer {token}")
    try:
        with opener.open(req, timeout=10) as resp:
            return resp.status, resp.headers.get("Content-Type", ""), resp.read()
    except urllib.error.HTTPError as err:
        return err.code, err.headers.get("Content-Type", ""), err.read()
    except Exception as err:  # the handler raised and closed the connection
        return None, "", str(err).encode()


status, _, _ = request("/api/clip/1")
check("/api/clip/1 is 401 without a token", status == 401, status)
status, _, _ = request("/api/clip/1", token="not-a-real-token")
check("/api/clip/1 is 401 with a wrong token", status == 401, status)
status, ctype, body = request("/api/clip/1", token=auth.LOCAL_TOKEN)
check("/api/clip/1 is 200 with the local token", status == 200, status)
check("/api/clip/1 is audio/wav", ctype == "audio/wav", ctype)
with open(os.path.join(CLIPS, clips.CLIPS[1]), "rb") as f:
    want = f.read()
check("/api/clip/1 serves the clip bytes", body == want, len(body))
for bad in ("abc", "1234", "1.wav"):
    status, _, _ = request(f"/api/clip/{bad}", token=auth.LOCAL_TOKEN)
    check(f"/api/clip/{bad} is 400/404", status in (400, 404), status)
status, _, _ = request("/api/clip/999", token=auth.LOCAL_TOKEN)
check("/api/clip/999 is 404", status in (400, 404), status)
status, _, _ = request("/api/clip/999")
check("a bad id is 401 anonymously (auth before existence)", status == 401, status)

# ------------------------------------------------------- /api/clip/tag/<tag>
group("/api/clip/tag/<tag> route")
status, _, _ = request("/api/clip/tag/greeting")
check("/api/clip/tag/greeting is 401 without a token", status == 401, status)
status, _, _ = request("/api/clip/tag/greeting", token="not-a-real-token")
check("/api/clip/tag/greeting is 401 with a wrong token", status == 401, status)
status, ctype, body = request("/api/clip/tag/greeting", token=auth.LOCAL_TOKEN)
check("/api/clip/tag/greeting is 200 with the local token", status == 200, status)
check("/api/clip/tag/greeting is audio/wav", ctype == "audio/wav", ctype)
greeting_files = {open(clips.clip_path(v), "rb").read()
                  for v in clips.REACTION_TAGS["greeting"]}
check("/api/clip/tag/greeting serves one of the tag's clips",
      body in greeting_files, len(body))
status, _, _ = request("/api/clip/tag/nonsense", token=auth.LOCAL_TOKEN)
check("an unknown tag is 404", status == 404, status)
for bad in ("AB", "a", "abc1", "abc_def", "abc/def", "a" * 25):
    status, _, _ = request(f"/api/clip/tag/{bad}", token=auth.LOCAL_TOKEN)
    check(f"/api/clip/tag/{bad} is 404 (bad tag shape)", status == 404, status)
status, _, _ = request("/api/clip/tag/AB")
check("a bad tag is 401 anonymously (auth before shape)", status == 401, status)

# ------------------------------------------------------------------ payloads
group("reply payloads")
CLIP_ID = clips.REACTION_TAGS["greeting"][0]


def fake_process(message, tier, source, **kwargs):
    # Mirrors process_message's contract: the text is already stripped and the
    # clip id is the 8th element. A web layer that ignores it loses the voice.
    text, clip_id = clips.extract_reaction(message)
    return (text, False, False, None, None, None, None, clip_id)


web.process_message = fake_process
status, _, body = request("/api/text", {"message": "Hi [[reaction:greeting]]"},
                          token=auth.LOCAL_TOKEN)
payload = json.loads(body) if status == 200 else {}
check("/api/text still answers", status == 200, (status, body[:200]))
check("the reply payload has no 'audio' field", "audio" not in payload, payload)
check("the reply text has no tag left", payload.get("text") == "Hi", payload)
check("the reply payload carries the clip path",
      payload.get("clip") == f"/api/clip/{CLIP_ID}", payload)

status, _, body = request("/api/text", {"message": "No reaction here"},
                          token=auth.LOCAL_TOKEN)
payload = json.loads(body) if status == 200 else {}
check("a reply with no tag still has no 'audio' field", "audio" not in payload, payload)
check("a reply with no tag carries clip: null", payload.get("clip", "missing") is None,
      payload)

# -------------------------------------- process_message strips before logging
group("process_message logs and returns the stripped text")
conv_src = open(os.path.join(REPO, "daemon/asuna_companion/conversation.py")).read()
conv_tree = ast.parse(conv_src)
pm_node = next((n for n in conv_tree.body
                if isinstance(n, ast.FunctionDef) and n.name == "process_message"), None)
check("conversation.py defines process_message", pm_node is not None, "not found")
if pm_node is not None:
    LOGGED = []

    def fake_run_turn(sid, port, message, tier, image_path=None, cleanup_paths=None):
        return {"kind": "reply",
                "reply": ("Done. [[reaction:laugh]]", False, False, False, None),
                "turn": None}

    PM = {
        "re": re,
        "SERVER_PORT_T1": 13101,
        "SERVER_PORT_T2": 13102,
        "capture_screenshot": lambda: (None, None),
        "is_screen_vision_request": lambda t: False,
        "is_destructive": lambda t: False,
        "session_mgr": types.SimpleNamespace(get_session=lambda tier: "sid"),
        "run_opencode_turn": fake_run_turn,
        "log_request": lambda message, response, *a, **k: LOGGED.append((message, response)),
        "log_memory_mismatch": lambda *a, **k: None,
        "is_memory_worthy": lambda t: False,
        "format_text_attachments": lambda a: "",
        "attachment_manifest_line": lambda t, a: t,
        "_delete_paths": lambda p: None,
        "_permission_payload": lambda p, t: {},
        "extract_reaction": clips.extract_reaction,
    }
    exec(ast.get_source_segment(conv_src, pm_node), PM)
    try:
        result = PM["process_message"]("hi", 1, "remote")
        err = None
    except Exception as e:
        result, err = None, e
    check("process_message runs", err is None, err)
    if result is not None:
        check("process_message returns the stripped text", result[0] == "Done.", result)
        check("process_message returns the clip id as its 8th element",
              len(result) == 8 and result[7] in clips.REACTION_TAGS["laugh"], result)
    check("the vault log receives the stripped text",
          LOGGED == [("hi", "Done.")], LOGGED)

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
