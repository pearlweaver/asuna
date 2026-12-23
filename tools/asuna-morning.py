#!/usr/bin/env python3
"""
asuna-morning - delivers Asuna's morning greeting at ~07:30.

Runs on a systemd timer (daily 07:30, Persistent=true) so a machine that was
off at 07:30 gets the greeting on its next boot, framed as a catch-up. The
greeting itself is a normal Asuna turn: this job sends the prompt from
asuna_companion.morning to the daemon (Tier 2 when elevated, else Tier 1 -
the tier decides whether the model can search the web for the news) and
notifies the reply with notify-send. A stamp file records the delivery.

The stamp is only written after a delivery: if the daemon is unreachable the
service fails, and its Restart retries until the greeting actually happened.
"""

import json
import os
import subprocess
import sys
import urllib.error
import urllib.request
from datetime import date, datetime

CONFIG_FILE = os.path.expanduser("~/.config/asuna/asuna.env")
STAMP_FILE = os.path.expanduser("~/.local/state/asuna/morning.last")
LIB_DIR = os.path.expanduser("~/.local/lib/asuna")

# The daemon package (deployed beside this tool) owns the prompt and the
# catch-up policy; the job only delivers.
sys.path.insert(0, LIB_DIR)
from asuna_companion.morning import (  # noqa: E402
    build_greeting_prompt,
    delivery_decision,
    fallback_greeting,
)


def load_env():
    """Minimal .env-style loader, same as the reminder checker."""
    env = dict(os.environ)
    if os.path.exists(CONFIG_FILE):
        with open(CONFIG_FILE) as f:
            for line in f:
                line = line.strip()
                if not line or line.startswith("#") or "=" not in line:
                    continue
                k, v = line.split("=", 1)
                env.setdefault(k, v.strip().strip('"').strip("'"))
    return env


def read_stamp():
    try:
        with open(STAMP_FILE) as f:
            return date.fromisoformat(f.read().strip())
    except (OSError, ValueError):
        return None


def write_stamp(day):
    os.makedirs(os.path.dirname(STAMP_FILE), exist_ok=True)
    with open(STAMP_FILE, "w") as f:
        f.write(day.isoformat() + "\n")


def read_token(env):
    token = env.get("ASUNA_LOCAL_TOKEN")
    if token:
        return token
    path = os.path.expanduser("~/.config/asuna/secrets/local-token")
    try:
        with open(path) as f:
            return f.read().strip()
    except OSError:
        return None


def ask_daemon(env, token, prompt, tier):
    """One turn on [tier]; returns the reply text or None.

    A 403 means Tier 2 has no elevation right now - the caller retries on
    Tier 1, where the greeting still works (without web search).
    """
    url = env.get("ASUNA_COMPANION_URL", "http://127.0.0.1:8443") + "/api/text"
    body = json.dumps({"message": prompt, "tier": tier}).encode()
    request = urllib.request.Request(url, data=body, method="POST")
    request.add_header("Authorization", f"Bearer {token}")
    request.add_header("Content-Type", "application/json")
    try:
        with urllib.request.urlopen(request, timeout=960) as response:
            payload = json.loads(response.read() or b"{}")
        text = payload.get("text")
        return text.strip() if isinstance(text, str) and text.strip() else None
    except urllib.error.HTTPError as e:
        print(f"asuna-morning: tier {tier} answered HTTP {e.code}", file=sys.stderr)
        return None
    except (urllib.error.URLError, OSError, ValueError) as e:
        print(f"asuna-morning: tier {tier} unreachable: {e}", file=sys.stderr)
        return None


def notify(text):
    """Delivers the greeting as one desktop notification."""
    subprocess.run(["notify-send", "-a", "Asuna", "Asuna", text], timeout=20)


def main():
    env = load_env()
    now = datetime.now()
    decision = delivery_decision(now, read_stamp())
    if decision in ("before", "done"):
        print(f"asuna-morning: nothing to do ({decision})")
        return 0

    late = decision == "late"
    prompt = build_greeting_prompt(now, late=late)
    token = read_token(env)
    if not token:
        print("asuna-morning: no local token", file=sys.stderr)
        return 1

    # Full Mode first: its tier allows web search, so the news can be real.
    # Without elevation the daemon answers 403 and Tier 1 still greets.
    reply = ask_daemon(env, token, prompt, tier=2)
    if reply is None:
        reply = ask_daemon(env, token, prompt, tier=1)
    if reply is None:
        notify(fallback_greeting(now, late=late))
        # Not stamped: the service's Restart retries until the daemon answers.
        return 1

    notify(reply)
    write_stamp(now.date())
    print("asuna-morning: delivered")
    return 0


if __name__ == "__main__":
    sys.exit(main())
