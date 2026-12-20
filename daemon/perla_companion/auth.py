"""Authentication state: the secret tokens and the session-token store.

LOCAL_TOKEN and ELEVATE_TOKEN are REBINDABLE at runtime -- load_tokens()
reassigns them on SIGHUP -- so every other module must read them through
this module (`auth.LOCAL_TOKEN`, `auth.ELEVATE_TOKEN`) and never import them
by value: a by-value binding would keep the pre-reload string forever.
"""
import os
import signal
import threading
import time
import uuid

from .config import ELEVATION_DURATION, SECRETS_DIR

# Declared HERE, at module scope, rather than conjured by the `global`
# statement inside load_tokens(). That statement does not create a binding -
# it only redirects an assignment to one, so the names came into existence as a
# side effect of load_tokens() being CALLED. It works (it is called at import,
# below, before anything can reach them) but it is invisible to a static
# reader, human or tool: 7 use sites looked undefined to a stricter analyzer
# than pyright. Start as None; load_tokens() overwrites both immediately.
LOCAL_TOKEN = None
ELEVATE_TOKEN = None


def read_secret(name):
    """Read a sops-decrypted secret file."""
    path = os.path.join(SECRETS_DIR, name)
    try:
        with open(path, "r") as f:
            return f.read().strip()
    except FileNotFoundError:
        print(f"WARNING: secret not found at {path}", flush=True)
        return None


def load_tokens():
    """Read (or re-read) secret tokens from disk. Called at startup and on SIGHUP."""
    global LOCAL_TOKEN, ELEVATE_TOKEN
    ELEVATE_TOKEN = read_secret("elevate-token")
    # Fixed local token so perla.sh (running as the same user, on 127.0.0.1)
    # doesn't have to go through the gate-password flow meant for remote/phone
    # access. This never leaves the machine and is not the same secret as
    # ELEVATE_TOKEN or the phone gate password.
    LOCAL_TOKEN = read_secret("local-token") or "local-only-no-remote-exposure"
    print(f"Tokens loaded (LOCAL_TOKEN={'set' if LOCAL_TOKEN != 'local-only-no-remote-exposure' else 'fallback'})", flush=True)


# Import-time for now, on purpose: the daemon has always loaded its tokens and
# registered the SIGHUP reloader at startup, and this task is a pure move.
# Task 18 may relocate these into main().
load_tokens()
signal.signal(signal.SIGHUP, lambda *_: load_tokens())


# ---------------------------------------------------------------------------
# Session token store (server-issued short-lived tokens, for REMOTE callers)
# ---------------------------------------------------------------------------
SESSION_TTL = int(os.environ.get("PERLA_SESSION_TTL", "86400"))  # 24 hours


class SessionTokenStore:
    """Manages short-lived session tokens issued after gate authentication."""

    def __init__(self):
        self._tokens = {}
        self._elevated = set()
        self._elevation_expiry = {}
        self._lock = threading.Lock()

    def create(self):
        token = uuid.uuid4().hex
        with self._lock:
            self._tokens[token] = time.time() + SESSION_TTL
        return token

    def validate(self, token):
        if token == LOCAL_TOKEN:
            return True
        with self._lock:
            expiry = self._tokens.get(token)
            if expiry is None:
                return False
            if time.time() > expiry:
                del self._tokens[token]
                self._elevated.discard(token)
                self._elevation_expiry.pop(token, None)
                return False
            return True

    def elevate(self, token):
        with self._lock:
            if token not in self._tokens:
                return False
            self._elevated.add(token)
            self._elevation_expiry[token] = time.time() + ELEVATION_DURATION
            return True

    def is_elevated(self, token):
        with self._lock:
            if token not in self._elevated:
                return False
            expiry = self._elevation_expiry.get(token, 0)
            if time.time() > expiry:
                self._elevated.discard(token)
                self._elevation_expiry.pop(token, None)
                return False
            return True

    def elevation_remaining(self, token):
        with self._lock:
            expiry = self._elevation_expiry.get(token, 0)
            return max(0, int(expiry - time.time()))
