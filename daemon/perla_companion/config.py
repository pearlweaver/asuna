"""Environment-derived configuration shared by the daemon's modules.

Every constant here is read once at import time from the environment (set by
the systemd unit / perla.env) with a default. Importing this module has no
side effects beyond that, and it imports no other package module.
"""
import os
import re

# ---------------------------------------------------------------------------
# Config from environment (set by systemd unit / perla.env)
# ---------------------------------------------------------------------------
PORT = int(os.environ.get("PERLA_COMPANION_PORT", "8443"))
HOST = os.environ.get("PERLA_COMPANION_HOST", "127.0.0.1")
PERLA_NAME = os.environ.get("PERLA_NAME", "Perla")
PERLA_MODEL = os.environ.get("PERLA_MODEL", "opencode/deepseek-v4.1-flash-free")
PERLA_VOICE = os.environ.get("PERLA_VOICE", "en_US-libritts_r-medium")
# Warm synthesis service (perla-tts unit). The voice model is loaded once and
# stays resident there, instead of being re-loaded by a fresh `piper` process
# on every turn — that reload was ~2.3 s of a ~2.7 s reply.
PERLA_TTS_URL = os.environ.get("PERLA_TTS_URL", "http://127.0.0.1:5066/synthesize")
# Above the ~2.4 s COLD model load with margin, not at warm latency (~0.5 s):
# the first request after the unit restarts legitimately pays the cold load.
PERLA_TTS_TIMEOUT = int(os.environ.get("PERLA_TTS_TIMEOUT", "30"))
# Speech rate. The old code passed `--length-scale 1.1` to the piper CLI, so
# this preserves the voice exactly. piper's HTTP server takes it per request in
# the JSON body and only falls back to its own `--length-scale` when the field
# is absent — sending it explicitly is what keeps the rate pinned.
PERLA_TTS_LENGTH_SCALE = float(os.environ.get("PERLA_TTS_LENGTH_SCALE", "1.1"))
PERLA_VAULT = os.environ.get("PERLA_VAULT", os.path.expanduser("~/Documents/Obsidian/PerlaNew"))
PERLA_PERSONA = os.environ.get("PERLA_PERSONA", os.path.expanduser("~/.config/perla/persona.md"))
# Persona delivery. The persona is a system prompt now (see each tier's
# opencode `instructions`), so this paste is OFF by default and only exists
# as a rollback lever — "1"/"true"/"yes" restores the old first-message paste.
PASTE_PERSONA = os.environ.get("PERLA_PASTE_PERSONA", "0").strip().lower() in (
    "1", "true", "yes", "on",
)
PERLA_AVATAR = os.environ.get("PERLA_AVATAR", os.path.expanduser("~/.config/perla/profile.jpg"))
PERLA_WHISPER_MODEL = os.environ.get("PERLA_WHISPER_MODEL", "tiny")
PERLA_WHISPER_LANG = os.environ.get("PERLA_WHISPER_LANG", "en")
PERLA_AUDIO_DIR = os.environ.get("PERLA_AUDIO_DIR", os.path.expanduser("~/.local/share/perla-audio"))
PERLA_SCREENSHOT_DIR = os.environ.get("PERLA_SCREENSHOT_DIR", os.path.expanduser("~/.local/share/perla-screenshots"))
# User voice messages, kept for a day and swept at midnight (daily_voice_purge)
# so the chat/history voice bubbles survive until then but never accumulate.
PERLA_VOICE_DIR = os.environ.get("PERLA_VOICE_DIR", os.path.expanduser("~/.local/share/perla-voice"))
VOICE_FILE_RE = re.compile(r"^[0-9a-f-]+\.(webm|m4a|mp3|wav|oga|ogg)$")
PERLA_AUDIO_INPUT = os.environ.get("PERLA_AUDIO_INPUT", "")

# --- File transfer (send_file / list_files MCP tools) ----------------------
# PERLA_FILES_DIR is BOTH the default landing spot for files Perla creates
# (Tier 2 instructions point here) AND always a search root for send_file,
# regardless of PERLA_EXTRA_SEARCH_DIRS below.
PERLA_FILES_DIR = os.environ.get("PERLA_FILES_DIR", os.path.expanduser("~/Perla"))
PERLA_EXTRA_SEARCH_DIRS = [
    os.path.expanduser(d) for d in os.environ.get(
        "PERLA_EXTRA_SEARCH_DIRS", "~/Downloads:~/Documents:~/Pictures"
    ).split(":") if d.strip()
]
PERLA_SENT_FILES_DIR = os.environ.get(
    "PERLA_SENT_FILES_DIR", os.path.expanduser("~/.local/share/perla-sent-files")
)
MAX_SEND_FILE_BYTES = 50 * 1024 * 1024
MAX_FUZZY_CANDIDATES = 8
SERVER_PORT_T1 = int(os.environ.get("PERLA_SERVER_PORT_T1", "13101"))
SERVER_PORT_T2 = int(os.environ.get("PERLA_SERVER_PORT_T2", "13102"))
# OpenCode v2 servers answer every route only with HTTP basic auth (fixed
# username, password shared in perla.nix by both server wrappers and this
# daemon). Without it every curl call gets a 401 and the JSON parses fail.
OPENCODE_USERNAME = os.environ.get("PERLA_OPENCODE_USERNAME", "opencode")
OPENCODE_PASSWORD = os.environ.get("PERLA_OPENCODE_PASSWORD", "")
OPENCODE_AUTH = ["-u", f"{OPENCODE_USERNAME}:{OPENCODE_PASSWORD}"] if OPENCODE_PASSWORD else []
ELEVATION_DURATION = int(os.environ.get("PERLA_ELEVATION_DURATION", "300"))  # 5 minutes
GATE_PASSWORD = os.environ.get("PERLA_GATE_PASSWORD", "")
SECRETS_DIR = os.path.expanduser("~/.config/perla/secrets")
