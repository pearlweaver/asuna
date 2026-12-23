"""Reminders: the Reminders.md parser, the shared file lock and mutations.

Reads Reminders.md for the companion UI, and creates/cancels reminder rows for
the reminders MCP tool. The row format is shared with asuna-reminder-check.py
(which validates the same lines with its own regex and holds the same flock),
so the web view and the delivery job keep working with MCP-created reminders.
Imports config only.
"""
import fcntl
import os
import random
import re
from contextlib import contextmanager
from datetime import datetime

from .config import ASUNA_VAULT


# ---------------------------------------------------------------------------
# Reminders — view-only read of Reminders.md for the companion UI.
# Same file/schema asuna-reminder-check.py already owns; this is read-only.
# ---------------------------------------------------------------------------
REMINDER_PENDING_RE = re.compile(
    r"^-\s\[\s\]\s([0-9T:-]+)\s\|\sid:([a-f0-9]+)"
    r"(?:\s\|\srepeat:([a-zA-Z0-9:]+))?"
    r"\s\|\s(.*)$"
)
REMINDER_DUE_RE = re.compile(r"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}$")
REMINDER_DONE_RE = re.compile(
    r"^-\s\[x\]\s([0-9T:-]+)\s\|\sid:([a-f0-9]+)\s\|\s(.*?)\s\(delivered\s([0-9T:-]+)(,\smissed)?\)\s*$"
)


def get_reminders():
    """Parse Reminders.md into three buckets: pending (not yet due, or due
    but not yet processed by the checker), missed (delivered late), and
    delivered (delivered on time). Sorted by due time within each bucket."""
    reminders_file = os.path.join(ASUNA_VAULT, "Reminders.md")
    pending, missed, delivered = [], [], []

    try:
        with open(reminders_file, "r") as f:
            lines = f.read().splitlines()
    except FileNotFoundError:
        return {"pending": [], "missed": [], "delivered": []}

    now_iso = datetime.now().isoformat(timespec="minutes")

    for line in lines:
        m = REMINDER_PENDING_RE.match(line)
        if m:
            due, rid, repeat_token, text = m.groups()
            pending.append({
                "id": rid,
                "due": due,
                "repeat": repeat_token,
                "text": text.strip(),
                "overdue": due <= now_iso,
            })
            continue

        m = REMINDER_DONE_RE.match(line)
        if m:
            due, rid, text, delivered_ts, missed_suffix = m.groups()
            entry = {
                "id": rid,
                "due": due,
                "text": text,
                "delivered": delivered_ts,
            }
            if missed_suffix:
                missed.append(entry)
            else:
                delivered.append(entry)
            continue
        # Lines that don't match either pattern (headers, blank lines,
        # malformed entries) are silently skipped — read-only, tolerant.

    pending.sort(key=lambda e: e["due"])
    missed.sort(key=lambda e: e["due"], reverse=True)
    delivered.sort(key=lambda e: e["due"], reverse=True)

    return {"pending": pending, "missed": missed, "delivered": delivered}


# ---------------------------------------------------------------------------
# Reminders — mutations (create/cancel) backing the reminders MCP tool.
# The row format is identical to what the checker writes/reads
# (asuna-reminder-check.py validates the same lines with its own regex), and
# get_reminders() above parses exactly the rows these functions produce, so
# the web view and the delivery job keep working with MCP-created reminders.
# A shared flock serializes these mutations against the checker's periodic
# rewrite of the same file.
# ---------------------------------------------------------------------------

# Advisory lock shared with asuna-reminder-check.py. Anchored under
# ~/.local/share/asuna (matching asuna-audio / asuna-screenshots) rather than
# XDG_RUNTIME_DIR because the checker runs from a systemd timer whose
# environment may not carry XDG_RUNTIME_DIR — both processes resolve the
# same canonical path for the same user.
REMINDER_FILE_LOCK = os.path.join(
    os.path.expanduser("~/.local/share/asuna"), "reminders-file.lock"
)
REPEAT_TOKEN_RE = re.compile(r"^every:(\d+)([hdw])$")
_REPEAT_TOKENS = {"hourly", "daily", "weekly", "monthly", "yearly"}


@contextmanager
def reminder_lock():
    """Hold an exclusive flock across a read-modify-write of Reminders.md so
    daemon mutations and the checker's rewrite never interleave."""
    lock_dir = os.path.dirname(REMINDER_FILE_LOCK)
    os.makedirs(lock_dir, exist_ok=True)
    f = open(REMINDER_FILE_LOCK, "a+")
    try:
        fcntl.flock(f, fcntl.LOCK_EX)
        yield
    finally:
        fcntl.flock(f, fcntl.LOCK_UN)
        f.close()


def _valid_repeat(token):
    """Normalize a repeat token to exactly what the checker understands, or
    return None. Callers ask whether the trimmed/lowercased token is valid;
    an empty value means 'no repeat' (None is also None, meaning one-shot)."""
    if not token:
        return None
    t = token.strip().lower()
    if t in _REPEAT_TOKENS:
        return t
    m = REPEAT_TOKEN_RE.match(t)
    if m and int(m.group(1)) >= 1:
        return t
    return None


def _read_reminders_raw():
    path = os.path.join(ASUNA_VAULT, "Reminders.md")
    try:
        with open(path, "r") as f:
            return f.read()
    except FileNotFoundError:
        return ""


def _unique_reminder_id(existing_lines):
    used = {
        m.group(2) for line in existing_lines
        for m in [REMINDER_PENDING_RE.match(line)] if m
    }
    while True:
        rid = "".join(random.choice("0123456789abcdef") for _ in range(4))
        if rid not in used:
            return rid


def _append_reminder(text, due, repeat=None):
    """Create a reminder row. Returns (True, id) on success, or (False,
    human-readable error). Caller (the MCP tool) surfaces the error to the
    model, which passes it back to the user as-is."""
    text = (text or "").strip()
    if not text:
        return False, "Reminder text is empty."
    try:
        datetime.fromisoformat(due)
    except (TypeError, ValueError):
        return False, (
            f"Couldn't parse due '{due}' — expected YYYY-MM-DDTHH:MM "
            "(local time), e.g. 2026-08-30T18:00."
        )
    if not REMINDER_DUE_RE.match((due or "").strip()):
        return False, (
            "Due must be a full timestamp in YYYY-MM-DDTHH:MM form "
            f"(local time), e.g. 2026-08-30T18:00 — got '{due}'."
        )
    repeat_token = _valid_repeat(repeat)
    if repeat and repeat_token is None:
        return False, (
            f"Unknown repeat '{repeat}' — use hourly, daily, weekly, "
            "monthly, yearly, or every:Nh / every:Nd / every:Nw."
        )

    with reminder_lock():
        raw = _read_reminders_raw()
        lines = raw.splitlines()
        rid = _unique_reminder_id(lines)
        segment = f" | repeat:{repeat_token}" if repeat_token else ""
        row = f"- [ ] {due} | id:{rid}{segment} | {text}"
        if not raw:
            raw = "# Reminders\n"
        elif not raw.endswith("\n"):
            raw += "\n"
        path = os.path.join(ASUNA_VAULT, "Reminders.md")
        with open(path, "w") as f:
            f.write(raw + row + "\n")
    return True, rid


def _edit_reminder(rid, text=None, due=None, repeat=None):
    """Update an existing pending reminder by id.

    Only the fields that are not None are changed: text, due and repeat are
    validated exactly like _append_reminder's. An empty repeat string clears
    the recurrence; omitting repeat keeps it. Returns (True, id) on success,
    or (False, human-readable error).
    """
    rid = (rid or "").strip()
    if text is not None:
        text = (text or "").strip()
        if not text:
            return False, "Reminder text is empty."
    if due is not None:
        try:
            datetime.fromisoformat(due)
        except (TypeError, ValueError):
            return False, (
                f"Couldn't parse due '{due}' — expected YYYY-MM-DDTHH:MM "
                "(local time), e.g. 2026-08-30T18:00."
            )
        if not REMINDER_DUE_RE.match((due or "").strip()):
            return False, (
                "Due must be a full timestamp in YYYY-MM-DDTHH:MM form "
                f"(local time), e.g. 2026-08-30T18:00 — got '{due}'."
            )
        due = due.strip()
    repeat_token = None
    if repeat is not None:
        repeat_token = _valid_repeat(repeat)
        if repeat.strip() and repeat_token is None:
            return False, (
                f"Unknown repeat '{repeat}' — use hourly, daily, weekly, "
                "monthly, yearly, or every:Nh / every:Nd / every:Nw."
            )
    if text is None and due is None and repeat is None:
        return False, "Nothing to change."

    with reminder_lock():
        lines = _read_reminders_raw().splitlines()
        updated = False
        for i, line in enumerate(lines):
            m = REMINDER_PENDING_RE.match(line)
            if not m or m.group(2) != rid:
                continue
            old_due, _, old_repeat, old_text = m.groups()
            new_due = due if due is not None else old_due
            new_text = text if text is not None else old_text.strip()
            new_repeat = repeat_token if repeat is not None else old_repeat
            segment = f" | repeat:{new_repeat}" if new_repeat else ""
            lines[i] = f"- [ ] {new_due} | id:{rid}{segment} | {new_text}"
            updated = True
            break
        if not updated:
            return False, f"No pending reminder with id '{rid}'."

        content = "\n".join(lines)
        if content:
            content += "\n"
        path = os.path.join(ASUNA_VAULT, "Reminders.md")
        with open(path, "w") as f:
            f.write(content)
    return True, rid


def _cancel_reminder(rid):
    """Remove a single pending reminder by id. Returns (True, message) on
    success, or (False, human-readable error). Other rows are untouched."""
    rid = (rid or "").strip()
    with reminder_lock():
        lines = _read_reminders_raw().splitlines()
        kept, found = [], False
        for line in lines:
            m = REMINDER_PENDING_RE.match(line)
            if m and m.group(2) == rid:
                found = True
                continue
            kept.append(line)
        if not found:
            return False, f"No pending reminder with id '{rid}'."
        while kept and kept[-1] == "":
            kept.pop()
        content = "\n".join(kept)
        if content:
            content += "\n"
        if not content:
            content = "# Reminders\n"
        path = os.path.join(ASUNA_VAULT, "Reminders.md")
        with open(path, "w") as f:
            f.write(content)
    return True, f"Cancelled reminder {rid}."
