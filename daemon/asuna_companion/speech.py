"""Speech: markdown-to-prose flattening, TTS transport and STT.

speech_text() turns a markdown reply into prose fit for TTS (code is described,
not read). generate_tts() synthesises that prose through the warm asuna-tts
service, converts it to Asuna's voice through asuna-rvc (falling back to the
piper audio), muxes it to an mp3, and speak_locally() plays it on the local
speakers; transcribe_audio() is the one whisper-cli STT path shared by local
and phone voice.
"""
import json
import os
import re
import shlex
import subprocess
import time
import urllib.request
import uuid

from .config import (
    ASUNA_AUDIO_DIR,
    ASUNA_RVC_ENABLED,
    ASUNA_RVC_TIMEOUT,
    ASUNA_RVC_URL,
    ASUNA_TTS_LENGTH_SCALE,
    ASUNA_TTS_TIMEOUT,
    ASUNA_TTS_URL,
    ASUNA_VOICE,
    ASUNA_WHISPER_LANG,
    ASUNA_WHISPER_MODEL,
)


# Cold-start retry budget. asuna-tts is Type=simple, so systemd calls it active
# the instant the process execs — roughly 2.8 s before piper has finished
# loading the 78 MB model and bound its socket. Retrying only on a refused
# connect keeps the first turn after a login or a crash-restart from silently
# degrading to audio:null with nothing in the journal to explain it. A refused
# connect returns immediately, so these sleeps cost nothing once the unit is
# actually listening; they sum to 5 s, which covers the ~2.8 s load with margin.
_TTS_COLD_SLEEPS = (0.5, 1.0, 1.5, 2.0)
# Timestamp of the last "TTS service unreachable" warning, for rate limiting.
_TTS_WARN_LAST = 0.0
# Same, for the RVC conversion stage.
_RVC_WARN_LAST = 0.0


def _describe_code_block(body, lang):
    """One spoken description of a code block, in place of reading it."""
    lines = body.split("\n")
    count = len(lines)
    while lines and not lines[-1].strip():
        lines.pop()
        count -= 1
    if count <= 0:
        return ""
    noun = "line" if count == 1 else "lines"
    if lang:
        return f"code block, {count} {noun}, {lang}"
    return f"code block, {count} {noun}"


def _speak_code_span(text):
    """Say an inline code span as words.

    Piper mangles the raw form badly: ASUNA_TURN_TIMEOUT comes out as
    "A S U N A underscore T U R N...", and slash-heavy paths trip odd
    pronunciations. So separators become words — / is "slash", the extension
    dot is "dot", and _/- between word characters are plain spaces.
    """
    # Trailing extension: asuna-companion.html -> asuna-companion dot html
    s = text.strip()
    if not s:
        return ""
    # A dot between word characters becomes "dot", which covers both a file
    # extension (.html) and a dotted identifier (CONFIG.ENDPOINT). Requiring a
    # LETTER after the dot keeps decimals like 3.14 intact.
    s = re.sub(r"(?<=[A-Za-z0-9])\.(?=[A-Za-z])", " dot ", s)
    # snake_case and kebab-case: split between word characters only, so a
    # leading/trailing _ or a negative number like _1 keeps its shape.
    s = re.sub(r"(?<=[A-Za-z0-9])[_-](?=[A-Za-z0-9])", " ", s)
    s = s.replace("/", " slash ")
    s = re.sub(r"[_-]+", " ", s)
    return re.sub(r"\s+", " ", s).strip()


# How many data rows a table may have before TTS announces it instead of
# reading it. Past this, reading every cell aloud is tedious rather than
# useful, and the screen still has the real thing.
TABLE_SPEAK_MAX_ROWS = 6


def _table_cells(row):
    """Split a pipe-table row into trimmed cells.

    Leading and trailing pipes are optional in GFM, so an empty cell at either
    edge is dropped. "\\|" is a literal pipe, not a cell break.
    """
    cells, cur, i = [], "", 0
    while i < len(row):
        ch = row[i]
        if ch == "\\" and i + 1 < len(row) and row[i + 1] == "|":
            cur += "|"
            i += 2
            continue
        if ch == "|":
            cells.append(cur)
            cur = ""
            i += 1
            continue
        cur += ch
        i += 1
    cells.append(cur)
    if len(cells) > 1 and not cells[0].strip():
        cells.pop(0)
    if len(cells) > 1 and not cells[-1].strip():
        cells.pop()
    return [c.strip() for c in cells]


def _is_delimiter_row(row):
    """True for the |---|---| row that makes a piped line a table. Every cell
    must be dashes (optionally colon-wrapped); "a | b" is a header, not this."""
    if "-" not in row or "|" not in row:
        return False
    cells = _table_cells(row)
    return bool(cells) and all(re.fullmatch(r":?-+:?", c) for c in cells)


def _speak_table(head, rows):
    """Read a small table aloud; announce a large one rather than drone.

    Each cell is flattened on its own, not the joined sentence: a link or
    emphasis marker must resolve inside its own cell, and the parked result is
    never passed through _flatten_inline again.
    """
    cols = len(head)
    if rows and len(rows) > TABLE_SPEAK_MAX_ROWS:
        return "A table with %d rows and %d columns." % (len(rows), cols)
    parts = []
    if head:
        parts.append(", ".join(_flatten_inline(c) for c in head) + ".")
    for row in rows:
        parts.append(", ".join(_flatten_inline(c) for c in row) + ".")
    return " ".join(parts)


def _flatten_inline(s):
    """Strip inline markdown noise so the text reads as prose.

    Spans are matched per line — a span running across a newline would swallow
    a whole code fence when the source is malformed.
    """
    s = re.sub(r"(`+)([^\n]*?[^`\n])\1(?!`)", lambda m: _speak_code_span(m.group(2)), s)
    s = re.sub(r"!\[([^\]]*)\]\((?:[^()]|\([^()]*\))*\)",
               lambda m: (m.group(1).strip() or "image"), s)
    s = re.sub(r"\[([^\]]+)\]\((?:[^()]|\([^()]*\))*\)", r"\1", s)
    s = re.sub(r"<((?:https?|mailto):)[^>]*>", r"\1", s)
    s = re.sub(r"<[^>]{1,200}>", " ", s)  # leftover html tags
    # A bare URL in prose (not a markdown link) would otherwise be read out
    # character by character. Keep only the host, spoken as words: the path and
    # query are noise for someone listening.
    s = re.sub(r"\b(?:https?://|www\.)([^\s/?#]+)[^\s]*",
               lambda m: _speak_code_span(m.group(1)), s)
    s = re.sub(r"^[ \t]{0,3}#{1,6}[ \t]*", "", s, flags=re.M)      # headings
    s = re.sub(r"^[ \t]{0,3}>[ \t]?", "", s, flags=re.M)           # blockquotes
    s = re.sub(r"^[ \t]*(?:[-*+]|\d+[.)])[ \t]+", "", s, flags=re.M)  # list bullets
    s = re.sub(r"^[ \t]*(?:[-*_][ \t]*){3,}$", "", s, flags=re.M)  # rules
    s = s.replace("**", "").replace("__", "")
    s = re.sub(r"(?<![\w*])\*(?!\s)|(?<!\s)\*(?![\w*])", "", s)  # emphasis
    s = s.replace("~~", "")
    # Any backtick left is an unbalanced fence or a stray tick from malformed
    # source. It has no spoken value, so drop it rather than let piper say it.
    s = s.replace("`", "")
    return s


def speech_text(md):
    """Turn a markdown reply into prose fit for TTS.

    Code is described rather than read — piper saying code aloud character by
    character is unusable, and a reply that is mostly code would otherwise
    sound truncated. Inline code is kept but spoken as words. Everything else
    is flattened to what a person would say out loud: link URLs collapse to
    their label, images to their alt text, and emphasis/heading/quote markers
    are dropped rather than vocalised.
    """
    if not md:
        return ""
    text = str(md).replace("\r\n", "\n").replace("\r", "\n")
    lines = text.split("\n")
    out = []
    i = 0

    # Pass 1: pull out block-level code (fenced ``` / ~~~ and 4-space or tab
    # indented) before any inline rule can touch it. Mirrors the renderer's
    # own block handling so speech and screen agree on what code is.
    while i < len(lines):
        line = lines[i]
        fence = re.match(r"^[ \t]{0,3}(`{3,}|~{3,})[ \t]*([^\s`]*)[^\n]*$", line)
        if fence:
            marker, lang = fence.group(1), fence.group(2) or ""
            body = []
            i += 1
            closed = re.compile(
                r"^[ \t]{0,3}" + re.escape(marker[0]) + "{" + str(len(marker)) + r",}[ \t]*$"
            )
            while i < len(lines) and not closed.match(lines[i]):
                body.append(lines[i])
                i += 1
            i += 1
            described = _describe_code_block("\n".join(body), lang)
            if described:
                out.append(described)
            continue
        if re.match(r"^(?: {4}|\t)", line) and line.strip():
            body = []
            while i < len(lines) and (re.match(r"^(?: {4}|\t)", lines[i]) or not lines[i].strip()):
                if not lines[i].strip():
                    j = i
                    while j < len(lines) and not lines[j].strip():
                        j += 1
                    if j >= len(lines) or not re.match(r"^(?: {4}|\t)", lines[j]):
                        break
                    for _ in range(j - i):
                        body.append("")
                    i = j
                    continue
                body.append(re.sub(r"^(?: {4}|\t)", "", lines[i]))
                i += 1
            described = _describe_code_block("\n".join(body), "")
            if described:
                out.append(described)
            continue
        out.append(line)
        i += 1

    s = "\n".join(out)

    # Tables. This runs after the code pass above — so a table inside a fence is
    # already a code description by now — and before the inline rules below,
    # whose delimiter-row strip would otherwise destroy the very row this needs
    # to see. The spoken text is parked in a placeholder and restored at the
    # very end, so it is not flattened a second time.
    table_bits = []

    def park(spoken):
        table_bits.append(spoken)
        return "\x00T%d\x00" % (len(table_bits) - 1)

    tl = s.split("\n")
    rebuilt = []
    k = 0
    while k < len(tl):
        line = tl[k]
        if "|" in line and k + 1 < len(tl) and _is_delimiter_row(tl[k + 1]):
            head = _table_cells(line)
            k += 2
            rows = []
            while (k < len(tl) and tl[k].strip() and "|" in tl[k]
                   and not _is_delimiter_row(tl[k])):
                rows.append(_table_cells(tl[k]))
                k += 1
            rebuilt.append(park(_speak_table(head, rows)))
            continue
        rebuilt.append(line)
        k += 1
    s = "\n".join(rebuilt)

    s = _flatten_inline(s)
    s = re.sub(r"\x00T(\d+)\x00",
               lambda m: table_bits[int(m.group(1))] if int(m.group(1)) < len(table_bits) else "",
               s)
    s = re.sub(r"[ \t]{2,}", " ", s)
    s = re.sub(r"\n{2,}", "\n", s)
    s = re.sub(r"[ \t]+\n", "\n", s)
    return s.strip()


_VOICE_DIR = os.path.expanduser("~/.local/share/piper-tts/voices")


def _tts_connect_refused(exc):
    """True when the TTS socket is not accepting connections yet.

    urllib wraps the OSError: urlopen raises URLError whose .reason is the
    underlying ConnectionRefusedError. Both shapes are matched so this keeps
    working if a raw OSError is ever raised at this call site instead.
    """
    if isinstance(exc, ConnectionRefusedError):
        return True
    return isinstance(getattr(exc, "reason", None), ConnectionRefusedError)


def _tts_wav(text):
    """POST text to the asuna-tts service, return WAV bytes or None.

    urllib rather than the curl subprocess the rest of the daemon uses: this
    is the hot path being optimised, and a process spawn per turn is exactly
    the overhead being removed. urllib.request is stdlib.

    A refused connect is retried across the cold-start budget (see
    _TTS_COLD_SLEEPS) because asuna-tts is Type=simple and is therefore
    reported active before it can serve. Every other failure — a 500, a
    timeout, a malformed reply — is not retried: none of those fix
    themselves, and retrying them would hold the turn open for no reason.

    Returns None on ANY failure — an unreachable or dead unit degrades to the
    same audio-less reply Asuna already produces when speech_text() is empty,
    rather than raising into the request handler.
    """
    if not text.strip():
        return None
    payload = json.dumps(
        {"text": text, "length_scale": ASUNA_TTS_LENGTH_SCALE}
    ).encode("utf-8")
    req = urllib.request.Request(
        ASUNA_TTS_URL, data=payload,
        headers={"Content-Type": "application/json"},
        method="POST",
    )
    last_exc = None
    for i in range(len(_TTS_COLD_SLEEPS) + 1):
        if i:
            time.sleep(_TTS_COLD_SLEEPS[i - 1])
        try:
            with urllib.request.urlopen(req, timeout=ASUNA_TTS_TIMEOUT) as resp:
                return resp.read()
        except Exception as e:
            last_exc = e
            if not _tts_connect_refused(e):
                break
    # Rate-limited by the caller: a dead unit must not write a traceback
    # to the journal on every single turn. Reached only once the retries are
    # exhausted, so a unit that is merely still loading logs nothing at all.
    _warn_tts_unreachable(last_exc)
    return None


def _rvc_wav(wav):
    """Convert piper's WAV to Asuna's voice, or None to keep the piper audio.

    The asuna-rvc service holds the RVC model warm (the model load is seconds
    to tens of seconds, so it can never happen per turn) and speaks the same
    loopback-HTTP protocol as asuna-tts: raw WAV in, WAV out.

    None is the answer for EVERY failure - disabled, empty input, refused
    connect, timeout, non-200, empty or non-WAV body - because this stage is
    an enhancement, not the reply itself: the caller falls back to piper's
    WAV. A conversion problem must never silence the turn or raise into the
    request handler.
    """
    if not wav or not ASUNA_RVC_ENABLED:
        return None
    req = urllib.request.Request(
        ASUNA_RVC_URL, data=wav,
        headers={"Content-Type": "audio/wav"},
        method="POST",
    )
    try:
        with urllib.request.urlopen(req, timeout=ASUNA_RVC_TIMEOUT) as resp:
            converted = resp.read()
    except Exception as e:
        _warn_rvc_unreachable(e)
        return None
    if not converted:
        _warn_rvc_unreachable("empty response body")
        return None
    # A 200 whose body is not a WAV is as broken as a 500: the muxer would fail
    # on it later, or worse, publish garbage as the reply's audio. RIFF is the
    # WAV container's magic, so anything else falls back to piper here.
    if not converted.startswith(b"RIFF"):
        _warn_rvc_unreachable("response body is not a WAV")
        return None
    return converted


def _warn_rvc_unreachable(exc):
    """Log the first RVC failure, then stay quiet for a minute.

    Same reasoning as _warn_tts_unreachable: a stopped asuna-rvc unit would
    otherwise write one warning per turn, which trains the reader to ignore
    the journal.
    """
    global _RVC_WARN_LAST
    now = time.time()
    if now - _RVC_WARN_LAST < 60:
        return
    _RVC_WARN_LAST = now
    print(
        f"WARNING: RVC conversion failed at {ASUNA_RVC_URL}: {exc}; "
        "using piper audio",
        flush=True,
    )


def _warn_tts_unreachable(exc):
    """Log the first unreachable-service failure, then stay quiet for a minute.

    Without this, a stopped asuna-tts unit produces one warning per turn,
    which trains the reader to ignore the journal.
    """
    global _TTS_WARN_LAST
    now = time.time()
    if now - _TTS_WARN_LAST < 60:
        return
    _TTS_WARN_LAST = now
    print(f"WARNING: TTS service unreachable at {ASUNA_TTS_URL}: {exc}", flush=True)


def generate_tts(text):
    """Generate TTS audio file, return path or None.

    Synthesis runs in the asuna-tts service, which holds the voice model
    resident instead of re-loading it per turn. The mp3-on-disk contract is
    unchanged: callers still get a path to a finished file, or None.
    """
    spoken = speech_text(text)
    if not spoken:
        return None
    voice_file = os.path.join(_VOICE_DIR, f"{ASUNA_VOICE}.onnx")
    if not os.path.exists(voice_file):
        print(f"WARNING: voice file not found at {voice_file}", flush=True)
        return None

    wav = _tts_wav(spoken)
    if not wav:
        return None
    # RVC is an enhancement layered on piper, so a failed conversion keeps
    # piper's WAV: the reply is never silenced by the converter.
    wav = _rvc_wav(wav) or wav

    os.makedirs(ASUNA_AUDIO_DIR, exist_ok=True)
    audio_id = str(uuid.uuid4())
    audio_path = os.path.join(ASUNA_AUDIO_DIR, f"{audio_id}.mp3")

    try:
        # ffmpeg writes to .tmp and os.replace() publishes it atomically. The
        # old code wrote straight to the final path, so a crash mid-mux left a
        # truncated mp3 that send_file would serve as if it were complete.
        wav_path = audio_path + ".tmp.wav"
        mp3_tmp = audio_path + ".tmp"
        with open(wav_path, "wb") as f:
            f.write(wav)
        # -f mp3 is REQUIRED, not decoration: the temp path ends in ".tmp",
        # which ffmpeg cannot map to a muxer, so without it ffmpeg exits
        # non-zero with "Unable to find a suitable output format" — silently,
        # because stderr is discarded — and every reply just loses its audio.
        proc = subprocess.run(
            ["bash", "-c",
             f"ffmpeg -y -i {shlex.quote(wav_path)} "
             f"-b:a 96k -f mp3 {shlex.quote(mp3_tmp)} 2>/dev/null"],
            capture_output=True, timeout=30
        )
        if proc.returncode == 0 and os.path.exists(mp3_tmp):
            os.replace(mp3_tmp, audio_path)
            return audio_path
    except Exception as e:
        print(f"ERROR: TTS mux failed: {e}", flush=True)
    finally:
        # Every exit path, including an ffmpeg timeout — otherwise each failed
        # turn leaks a wav into ASUNA_AUDIO_DIR for the sweeper to find.
        for tmp in (audio_path + ".tmp.wav", audio_path + ".tmp"):
            try:
                os.unlink(tmp)
            except OSError:
                pass
    return None


def speak_locally(text):
    """Play TTS directly through local speakers — used for local hotkey/
    voice callers so audio doesn't need to round-trip as a file URL.

    Synthesis goes through the asuna-tts service (see _tts_wav), so the hotkey
    no longer pays the ~2.3 s model reload that generate_tts used to. This is
    the most latency-sensitive path in the app: you just spoke, and you are
    waiting for the answer.
    """
    spoken = speech_text(text)
    if not spoken:
        return False
    voice_file = os.path.join(_VOICE_DIR, f"{ASUNA_VOICE}.onnx")
    if not os.path.exists(voice_file):
        print(f"WARNING: voice file not found at {voice_file}", flush=True)
        return False
    wav = _tts_wav(spoken)
    if not wav:
        return False
    # Same fallback as generate_tts: convert in Asuna's voice when the RVC
    # service answers, and speak piper's audio when it does not.
    wav = _rvc_wav(wav) or wav
    # The service returns a WAV container, so pw-play needs a path rather than
    # the raw s16le it used to read off a pipe. Removed on every exit path, or
    # each hotkey turn leaks a file into ASUNA_AUDIO_DIR.
    os.makedirs(ASUNA_AUDIO_DIR, exist_ok=True)
    wav_path = os.path.join(ASUNA_AUDIO_DIR, f"speak-{uuid.uuid4()}.wav")
    try:
        with open(wav_path, "wb") as f:
            f.write(wav)
        subprocess.run(
            ["pw-play", wav_path],
            timeout=60
        )
        return True
    except Exception as e:
        print(f"ERROR: local speak failed: {e}", flush=True)
        return False
    finally:
        try:
            os.unlink(wav_path)
        except OSError:
            pass


# whisper-cli decorates every segment with a "[00:00:00.000 --> 00:00:03.500]"
# marker and reports silence as "[BLANK_AUDIO]". Both are recogniser
# artifacts, not speech, and must never reach the model, the chat or the
# vault. Parenthesised annotations like "(laughter)" are real content and
# are kept.
_SEGMENT_MARKER_RE = re.compile(
    r"^[ \t]*\[?\d{1,2}:\d{2}(?::\d{2})?(?:\.\d+)?\s*-->\s*"
    r"\d{1,2}:\d{2}(?::\d{2})?(?:\.\d+)?\]?[ \t]*"
)
_BLANK_AUDIO_RE = re.compile(r"\[BLANK_AUDIO\]")


def clean_transcript(raw):
    """Reduce whisper-cli output to what was actually said.

    Each line's leading segment marker is stripped and the BLANK_AUDIO marker
    is dropped, so a silent clip becomes "" instead of a marker the model
    would try to answer. Everything else is joined and whitespace-collapsed.
    """
    if not raw:
        return ""
    text = " ".join(
        _BLANK_AUDIO_RE.sub(" ", _SEGMENT_MARKER_RE.sub("", line))
        for line in str(raw).splitlines()
    )
    return re.sub(r"\s+", " ", text).strip()


def transcribe_audio(audio_path):
    """Transcribe audio file using whisper-cli. Used for BOTH local voice
    (asuna.sh posts captured audio here) and phone voice — STT now lives
    in exactly one place instead of being duplicated in asuna.sh.

    Returns the CLEANED text (see clean_transcript): callers never see
    whisper's timestamp or BLANK_AUDIO markers."""
    model_dir = os.path.expanduser("~/.local/share/whisper-cpp/models")
    model_file = os.path.join(model_dir, f"ggml-{ASUNA_WHISPER_MODEL}.bin")
    os.makedirs(model_dir, exist_ok=True)

    if not os.path.exists(model_file):
        print(f"Downloading whisper model {ASUNA_WHISPER_MODEL}...", flush=True)
        subprocess.run(
            ["curl", "-L",
             f"https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-{ASUNA_WHISPER_MODEL}.bin",
             "-o", model_file],
            timeout=120
        )

    try:
        result = subprocess.run(
            ["whisper-cli", "--model", model_file, "--file", audio_path,
             "--language", ASUNA_WHISPER_LANG],
            capture_output=True, text=True, timeout=60
        )
        return clean_transcript(result.stdout)
    except Exception as e:
        print(f"ERROR: transcription failed: {e}", flush=True)
        return ""
