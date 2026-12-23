"""Environment-derived configuration shared by the daemon's modules.

Every constant here is read once at import time from the environment (set by
the systemd unit / asuna.env) with a default. Importing this module has no
side effects beyond that, and it imports no other package module.
"""
import os
import re

# ---------------------------------------------------------------------------
# Config from environment (set by systemd unit / asuna.env)
# ---------------------------------------------------------------------------
PORT = int(os.environ.get("ASUNA_COMPANION_PORT", "8443"))
HOST = os.environ.get("ASUNA_COMPANION_HOST", "127.0.0.1")
ASUNA_NAME = os.environ.get("ASUNA_NAME", "Asuna")
ASUNA_MODEL = os.environ.get("ASUNA_MODEL", "opencode/deepseek-v4.1-flash-free")
# The authentic voice lines (WAVs + translations_index.csv), deployed by
# nix/asuna.nix. asuna_companion.clips reads the index from here; a missing
# directory just means no clips, never a startup failure.
ASUNA_CLIPS_DIR = os.environ.get("ASUNA_CLIPS_DIR", os.path.expanduser("~/.config/asuna/voices"))
ASUNA_VAULT = os.environ.get("ASUNA_VAULT", os.path.expanduser("~/Documents/Obsidian/Asuna"))
ASUNA_PERSONA = os.environ.get("ASUNA_PERSONA", os.path.expanduser("~/.config/asuna/persona.md"))
# Persona delivery. The persona is a system prompt now (see each tier's
# opencode `instructions`), so this paste is OFF by default and only exists
# as a rollback lever — "1"/"true"/"yes" restores the old first-message paste.
PASTE_PERSONA = os.environ.get("ASUNA_PASTE_PERSONA", "0").strip().lower() in (
    "1", "true", "yes", "on",
)
ASUNA_AVATAR = os.environ.get("ASUNA_AVATAR", os.path.expanduser("~/.config/asuna/asuna.jpg"))
# The VRM model the avatar page renders. Deployed beside the page (see
# nix/asuna.nix) and served only to authenticated callers (/api/avatar/vrm):
# unlike the page shell, the model is the user's own file.
ASUNA_VRM = os.environ.get("ASUNA_VRM", os.path.expanduser("~/.config/asuna/avatar/asuna.vrm"))
ASUNA_WHISPER_MODEL = os.environ.get("ASUNA_WHISPER_MODEL", "small")
ASUNA_WHISPER_LANG = os.environ.get("ASUNA_WHISPER_LANG", "en")
# Runtime settings (asuna_companion.settings): the JSON overlay the app edits
# through POST /api/settings. The ASUNA_* values above and below are its
# DEFAULTS; the overlay only exists once a setting is changed.
ASUNA_SETTINGS_FILE = os.environ.get(
    "ASUNA_SETTINGS_FILE", os.path.expanduser("~/.config/asuna/runtime-settings.json")
)
# Whether a model-chosen [[reaction:tag]] clip is played. Explicitly requested
# clips (/api/clip/tag/<tag>) are the user's own action and are never gated.
ASUNA_CLIP_REACTIONS = os.environ.get("ASUNA_CLIP_REACTIONS", "1").strip().lower() in (
    "1", "true", "yes", "on",
)
# OpenCode reasoning variant ("effort") for the next turn; empty means the
# model's own default. Valid values are the selected model's variants.
ASUNA_OPENCODE_EFFORT = os.environ.get("ASUNA_OPENCODE_EFFORT", "").strip()
ASUNA_SCREENSHOT_DIR = os.environ.get("ASUNA_SCREENSHOT_DIR", os.path.expanduser("~/.local/share/asuna-screenshots"))
# User voice messages, kept for a day and swept at midnight (daily_voice_purge)
# so the chat/history voice bubbles survive until then but never accumulate.
ASUNA_VOICE_DIR = os.environ.get("ASUNA_VOICE_DIR", os.path.expanduser("~/.local/share/asuna-voice"))
VOICE_FILE_RE = re.compile(r"^[0-9a-f-]+\.(webm|m4a|mp3|wav|oga|ogg)$")
ASUNA_AUDIO_INPUT = os.environ.get("ASUNA_AUDIO_INPUT", "")

# --- File transfer (send_file / list_files MCP tools) ----------------------
# ASUNA_FILES_DIR is BOTH the default landing spot for files Asuna creates
# (Tier 2 instructions point here) AND always a search root for send_file,
# regardless of ASUNA_EXTRA_SEARCH_DIRS below.
ASUNA_FILES_DIR = os.environ.get("ASUNA_FILES_DIR", os.path.expanduser("~/Asuna"))
ASUNA_EXTRA_SEARCH_DIRS = [
    os.path.expanduser(d) for d in os.environ.get(
        "ASUNA_EXTRA_SEARCH_DIRS", "~/Downloads:~/Documents:~/Pictures"
    ).split(":") if d.strip()
]
ASUNA_SENT_FILES_DIR = os.environ.get(
    "ASUNA_SENT_FILES_DIR", os.path.expanduser("~/.local/share/asuna-sent-files")
)
MAX_SEND_FILE_BYTES = 50 * 1024 * 1024
MAX_FUZZY_CANDIDATES = 8
SERVER_PORT_T1 = int(os.environ.get("ASUNA_SERVER_PORT_T1", "13101"))
SERVER_PORT_T2 = int(os.environ.get("ASUNA_SERVER_PORT_T2", "13102"))
# OpenCode v2 servers answer every route only with HTTP basic auth (fixed
# username, password shared in asuna.nix by both server wrappers and this
# daemon). Without it every curl call gets a 401 and the JSON parses fail.
OPENCODE_USERNAME = os.environ.get("ASUNA_OPENCODE_USERNAME", "opencode")
OPENCODE_PASSWORD = os.environ.get("ASUNA_OPENCODE_PASSWORD", "")
OPENCODE_AUTH = ["-u", f"{OPENCODE_USERNAME}:{OPENCODE_PASSWORD}"] if OPENCODE_PASSWORD else []
ELEVATION_DURATION = int(os.environ.get("ASUNA_ELEVATION_DURATION", "300"))  # 5 minutes
GATE_PASSWORD = os.environ.get("ASUNA_GATE_PASSWORD", "")
SECRETS_DIR = os.path.expanduser("~/.config/asuna/secrets")
