#!/usr/bin/env bash
# Behavioural tests for the whisper input conversion in speech.py.
#
# whisper-cli only decodes flac/mp3/ogg/wav itself; the Flutter app records
# AAC-LC .m4a, which only works on whisper.cpp builds that happened to be
# compiled with the ffmpeg fallback. transcribe_audio therefore converts the
# upload to 16 kHz mono PCM wav with ffmpeg first, and falls back to the
# original file if ffmpeg is missing or fails.
#
# The daemon source is loaded as ONE concatenated stream (tests/daemon_source.sh)
# and the functions under test are sliced out by NAME with ast, so this suite
# cannot drift onto the wrong function. ffmpeg and whisper-cli are fake
# executables on PATH that record their argv: the assertions are about what
# whisper is actually asked to read, not about an internal variable.
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
WORK=$(mktemp -d); trap 'rm -rf "$WORK"' EXIT
PY="$WORK/daemon.py"
"$HERE/daemon_source.sh" > "$PY"

out=$(python3 - "$PY" "$WORK" <<'PY'
import ast, os, re, stat, sys, tempfile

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


# A throwaway HOME so the whisper model lookup never touches the real one: the
# model file is pre-created, so no download is attempted.
HOME = os.path.join(WORK, "home")
MODELS = os.path.join(HOME, ".local", "share", "whisper-cpp", "models")
os.makedirs(MODELS, exist_ok=True)
open(os.path.join(MODELS, "ggml-test-model.bin"), "w").write("stub")
os.environ["HOME"] = HOME

# ------------------------------------------------------- fake executables
BIN = os.path.join(WORK, "bin")
os.makedirs(BIN, exist_ok=True)
FFMPEG_LOG = os.path.join(WORK, "ffmpeg-argv.log")
WHISPER_LOG = os.path.join(WORK, "whisper-argv.log")


def script(name, body):
    path = os.path.join(BIN, name)
    with open(path, "w") as f:
        f.write("#!/usr/bin/env bash\n" + body)
    os.chmod(path, os.stat(path).st_mode | stat.S_IEXEC)


script("ffmpeg", (
    f'printf "%s\\n" "$*" >> "{FFMPEG_LOG}"\n'
    'if [ "${FAKE_FFMPEG_FAIL:-0}" = "1" ]; then exit 1; fi\n'
    'for out in "$@"; do :; done\n'
    'printf "RIFFfake-wav-data" > "$out"\n'
))
script("whisper-cli", (
    f'printf "%s\\n" "$*" >> "{WHISPER_LOG}"\n'
    'printf "%s\\n" "${FAKE_WHISPER_OUT:-[00:00:00.000 --> 00:00:01.000]   hello from the app}"\n'
))
os.environ["PATH"] = BIN + os.pathsep + os.environ.get("PATH", "")

# ------------------------------------------------ slice the functions
# The model is a runtime setting now (asuna_companion.settings): the slice
# gets a stub with the same get() surface, backed by this test's model name.
class _RuntimeSettings:
    values = {"whisper_model": "test-model"}

    def get(self, key):
        return self.values.get(key)


SLICE = {"os": os, "re": re, "subprocess": __import__("subprocess"),
         "tempfile": tempfile,
         "runtime_settings": _RuntimeSettings(),
         "ASUNA_WHISPER_LANG": "en"}

clean_src = top(ast.FunctionDef, "clean_transcript")
have_clean = check("speech.py defines clean_transcript", clean_src is not None)
for name in ("_SEGMENT_MARKER_RE", "_BLANK_AUDIO_RE"):
    seg = assign(name)
    check(f"speech.py defines {name}", seg is not None, "no top-level assignment")
    if seg:
        exec(seg, SLICE)
if clean_src:
    exec(clean_src, SLICE)

conv_src = top(ast.FunctionDef, "_convert_to_wav")
have_conv = check("speech.py defines _convert_to_wav", conv_src is not None)
if conv_src:
    exec(conv_src, SLICE)

trans_src = top(ast.FunctionDef, "transcribe_audio")
have_trans = check("speech.py defines transcribe_audio", trans_src is not None)
if trans_src:
    exec(trans_src, SLICE)

ready = have_clean and have_conv and have_trans


def read_log(path):
    if not os.path.exists(path):
        return []
    return [line.split() for line in open(path).read().splitlines()]


def reset():
    for path in (FFMPEG_LOG, WHISPER_LOG):
        if os.path.exists(path):
            os.unlink(path)


def whisper_input():
    argv = read_log(WHISPER_LOG)[-1]
    return argv[argv.index("--file") + 1]


if ready:
    clip = os.path.join(WORK, "upload.webm")  # the daemon's temp name is
    open(clip, "wb").write(b"fake-aac-in-mp4")  # always .webm, content sniffs

    # ------------------------------------------------ 1. m4a goes in as wav
    print("=== a non-wav upload is converted for whisper ===")
    reset()
    got = SLICE["transcribe_audio"](clip)
    check("the cleaned transcript is returned", got == "hello from the app", repr(got))
    ff = read_log(FFMPEG_LOG)
    check("ffmpeg ran exactly once", len(ff) == 1, ff)
    if ff:
        check("ffmpeg reads the uploaded file", clip in ff[0], ff[0])
        check("ffmpeg targets 16 kHz mono",
              ff[0][ff[0].index("-ar") + 1] == "16000"
              and ff[0][ff[0].index("-ac") + 1] == "1", ff[0])
        check("ffmpeg writes PCM wav",
              ff[0][ff[0].index("-c:a") + 1] == "pcm_s16le", ff[0])
    fed = whisper_input()
    check("whisper is fed the wav, not the upload",
          fed != clip and fed.endswith(".wav"), fed)
    check("the converted wav is cleaned up", not os.path.exists(fed), fed)
    check("the uploaded file is untouched",
          open(clip, "rb").read() == b"fake-aac-in-mp4", open(clip, "rb").read())
    wh = read_log(WHISPER_LOG)[-1]
    check("whisper gets the model and language",
          "--model" in wh and wh[wh.index("--model") + 1].endswith("ggml-test-model.bin")
          and wh[wh.index("--language") + 1] == "en", wh)

    # ------------------------------------------- 2. ffmpeg failure falls back
    print("=== a failed conversion falls back to the original file ===")
    reset()
    os.environ["FAKE_FFMPEG_FAIL"] = "1"
    got = SLICE["transcribe_audio"](clip)
    os.environ.pop("FAKE_FFMPEG_FAIL")
    check("the turn still gets its transcript", got == "hello from the app", repr(got))
    check("whisper reads the original upload", whisper_input() == clip, whisper_input())

    # ------------------------------------------------- 3. silence is blank
    print("=== silence cleans to an empty transcript ===")
    reset()
    os.environ["FAKE_WHISPER_OUT"] = "[BLANK_AUDIO]"
    got = SLICE["transcribe_audio"](clip)
    os.environ.pop("FAKE_WHISPER_OUT")
    check("a blank clip returns ''", got == "", repr(got))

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
