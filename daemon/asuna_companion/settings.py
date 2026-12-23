"""Runtime settings: a small, validated overlay over the Nix-provided defaults.

The project invariant is that settings come from nix/asuna-config.nix as
ASUNA_* environment variables. The user asked for four of them to be
changeable from the app while the daemon runs (whisper model, clip
reactions, OpenCode model and OpenCode effort), which an environment
variable cannot do without a restart. This module is the explicit,
documented exception:

  - the environment stays authoritative for the DEFAULTS;
  - one JSON file (ASUNA_SETTINGS_FILE) holds only the values the user
    changed, and the daemon is its only writer (the app goes through the
    authenticated POST /api/settings route);
  - every key is validated on load and on write: an unknown key, a wrong
    type or an impossible whisper model is ignored on load and rejected on
    write, never trusted;
  - writes are atomic (temp file + os.replace) and 0600.

Deleting the file restores the Nix defaults.
"""
import json
import os
import tempfile
import threading

from .config import (
    ASUNA_CLIP_REACTIONS,
    ASUNA_MODEL,
    ASUNA_OPENCODE_EFFORT,
    ASUNA_SETTINGS_FILE,
    ASUNA_WHISPER_MODEL,
)

# whisper.cpp model names the daemon can download as ggml-<name>.bin.
WHISPER_MODELS = (
    "tiny", "tiny.en", "base", "base.en", "small", "small.en",
    "medium", "medium.en", "large-v1", "large-v2", "large-v3",
)

# The keys the overlay owns, in display order.
KEYS = ("whisper_model", "clip_reactions", "opencode_model", "opencode_effort")

# A "provider/model" reference or a variant id: visible ASCII, bounded.
_MODEL_REF_MAX = 160
_VARIANT_MAX = 32


def defaults():
    """The Nix-provided default for every runtime setting."""
    return {
        "whisper_model": ASUNA_WHISPER_MODEL,
        "clip_reactions": ASUNA_CLIP_REACTIONS,
        "opencode_model": ASUNA_MODEL,
        "opencode_effort": ASUNA_OPENCODE_EFFORT,
    }


def _valid_model_ref(value):
    if not isinstance(value, str):
        return False
    text = value.strip()
    if not text or len(text) > _MODEL_REF_MAX or text.count("/") != 1:
        return False
    provider, model = text.split("/", 1)
    return bool(provider and model) and all(
        c.isalnum() or c in "-._/:" for c in text
    )


def _valid_variant(value):
    # "" is the model's own default (no variant).
    if not isinstance(value, str) or len(value) > _VARIANT_MAX:
        return False
    return all(c.isalnum() or c in "-._" for c in value)


def validate(patch):
    """Check one patch: returns (clean values, error).

    Only known keys are accepted; an unknown key is an error rather than
    being silently dropped, so a typo in the app is visible.
    """
    if not isinstance(patch, dict):
        return None, "settings must be an object"
    if not patch:
        return None, "no settings given"
    clean = {}
    for key, value in patch.items():
        if key not in KEYS:
            return None, f"unknown setting: {key}"
        if key == "whisper_model":
            if value not in WHISPER_MODELS:
                return None, "unknown whisper model"
        elif key == "clip_reactions":
            if not isinstance(value, bool):
                return None, "clip_reactions must be true or false"
        elif key == "opencode_model":
            if not _valid_model_ref(value):
                return None, "opencode_model must be provider/model"
        elif key == "opencode_effort":
            if not _valid_variant(value):
                return None, "invalid opencode_effort"
        clean[key] = value
    return clean, None


class RuntimeSettings:
    """Thread-safe, file-backed settings overlay (see the module docstring)."""

    def __init__(self, path):
        self._path = path
        self._lock = threading.Lock()
        self._values = defaults()
        self._load()

    def _load(self):
        try:
            with open(self._path, "r", encoding="utf-8") as f:
                raw = json.load(f)
        except (OSError, ValueError):
            # No file (or an unreadable one): the Nix defaults stand.
            return
        if not isinstance(raw, dict):
            return
        # Validate key by key: one bad entry must not discard the rest.
        for key in KEYS:
            if key not in raw:
                continue
            clean, error = validate({key: raw[key]})
            if not error:
                self._values.update(clean)

    def get(self, key):
        with self._lock:
            return self._values.get(key, defaults().get(key))

    def snapshot(self):
        with self._lock:
            return dict(self._values)

    def update(self, patch):
        """Validate and persist [patch]; returns (snapshot, error)."""
        clean, error = validate(patch)
        if error:
            return None, error
        with self._lock:
            merged = dict(self._values)
            merged.update(clean)
            previous = self._values
            self._values = merged
            try:
                self._save_locked()
            except OSError as e:
                self._values = previous
                return None, f"could not save settings: {e}"
            return dict(self._values), None

    def _save_locked(self):
        # Only keys that differ from the Nix defaults are stored, so a later
        # default change still reaches anyone who never overrode it.
        base = defaults()
        changed = {k: v for k, v in self._values.items() if base.get(k) != v}
        directory = os.path.dirname(self._path) or "."
        os.makedirs(directory, exist_ok=True)
        fd, tmp = tempfile.mkstemp(prefix=".runtime-settings-", dir=directory)
        try:
            with os.fdopen(fd, "w", encoding="utf-8") as f:
                json.dump(changed, f, indent=2, sort_keys=True)
                f.write("\n")
                f.flush()
                os.fsync(f.fileno())
            os.chmod(tmp, 0o600)
            os.replace(tmp, self._path)
        except OSError:
            try:
                os.unlink(tmp)
            except OSError:
                pass
            raise


# The one process-wide instance, like session_mgr.
runtime_settings = RuntimeSettings(ASUNA_SETTINGS_FILE)
