"""Speech-to-text: whisper transport and transcript cleaning.

The daemon has no text-to-speech any more - Asuna's spoken voice is the fixed
catalog of recorded clips in asuna_companion.clips. What remains here is the
one whisper-cli STT path shared by local and phone voice: transcribe_audio()
runs whisper and clean_transcript() reduces its output to what was actually
said.
"""
import os
import re
import subprocess
import tempfile

from .config import ASUNA_WHISPER_LANG
from .settings import runtime_settings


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


def _convert_to_wav(audio_path):
    """Transcode [audio_path] to 16 kHz mono PCM wav for whisper-cli.

    whisper.cpp only decodes flac/mp3/ogg/wav itself; anything else (the
    Flutter app records AAC-LC .m4a) depends on a build-time ffmpeg fallback
    that not every whisper-cli package has. ffmpeg is part of the daemon's
    environment (nix/asuna.nix), so normalise the input here instead of
    trusting whisper's optional decoder.

    Returns the wav path (the CALLER deletes it), or None when ffmpeg is
    missing or fails - transcribe_audio then hands whisper the original file
    unchanged, which still works on builds with the ffmpeg fallback.
    """
    fd, wav_path = tempfile.mkstemp(prefix="asuna-whisper-", suffix=".wav")
    os.close(fd)
    try:
        result = subprocess.run(
            ["ffmpeg", "-nostdin", "-y", "-loglevel", "error",
             "-i", audio_path, "-ar", "16000", "-ac", "1",
             "-c:a", "pcm_s16le", wav_path],
            capture_output=True, text=True, timeout=60,
        )
        if result.returncode == 0 and os.path.getsize(wav_path) > 0:
            return wav_path
        print(
            "WARNING: ffmpeg could not convert voice audio: "
            f"{(result.stderr or '').strip()[:200]}",
            flush=True,
        )
    except Exception as e:
        print(f"WARNING: ffmpeg conversion failed: {e}", flush=True)
    try:
        os.unlink(wav_path)
    except OSError:
        pass
    return None


def transcribe_audio(audio_path):
    """Transcribe audio file using whisper-cli. Used for BOTH local voice
    (asuna.sh posts captured audio here) and phone voice — STT now lives
    in exactly one place instead of being duplicated in asuna.sh.

    Returns the CLEANED text (see clean_transcript): callers never see
    whisper's timestamp or BLANK_AUDIO markers."""
    # Read per call, not at import: the app can change the model through
    # POST /api/settings and the very next transcription must use it.
    whisper_model = runtime_settings.get("whisper_model")
    model_dir = os.path.expanduser("~/.local/share/whisper-cpp/models")
    model_file = os.path.join(model_dir, f"ggml-{whisper_model}.bin")
    os.makedirs(model_dir, exist_ok=True)

    if not os.path.exists(model_file):
        print(f"Downloading whisper model {whisper_model}...", flush=True)
        subprocess.run(
            ["curl", "-L",
             f"https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-{whisper_model}.bin",
             "-o", model_file],
            timeout=120
        )

    wav_path = _convert_to_wav(audio_path)
    try:
        result = subprocess.run(
            ["whisper-cli", "--model", model_file, "--file", wav_path or audio_path,
             "--language", ASUNA_WHISPER_LANG],
            capture_output=True, text=True, timeout=60
        )
        return clean_transcript(result.stdout)
    except Exception as e:
        print(f"ERROR: transcription failed: {e}", flush=True)
        return ""
    finally:
        if wav_path:
            try:
                os.unlink(wav_path)
            except OSError:
                pass
