"""History: request logging and history parsing.

Writes each turn into the Obsidian vault (Conversations/ for chat, Command Log/
for tool turns) and reads it back for the History UI. Also records memory
mismatches for review. Imports config only.
"""
import os
import re
from datetime import datetime

from .config import ASUNA_VAULT, ASUNA_VOICE_DIR


def log_request(input_text, response, tier, tool_used, source="remote", sent_file=None,
                voice_filename=None, call_id=None, interrupted=False):
    """Log to Obsidian vault. `source` distinguishes local vs remote in the
    log so you can tell which surface a conversation came from.
    `sent_file` (optional {"id", "filename"}) records a file Asuna sent
    this turn, so History can surface a download entry alongside the
    text exchange. `voice_filename` (optional) records the stored user
    voice message so History can replay it for up to a day before the
    midnight sweep deletes the audio and the entry falls back to text.
    `call_id` (optional, already validated by the caller) tags every turn of
    one hands-free call so the clients can group them; `interrupted` marks a
    turn that was stopped mid-reply. The header stays one plain markdown line
    so the daily promotion job keeps reading it as text."""
    tier_label = f"Tier {tier} ({source}"
    if call_id:
        tier_label += f", call {call_id}"
    tier_label += ")"
    if interrupted:
        tier_label += " [interrupted]"
    if tool_used:
        log_dir = os.path.join(ASUNA_VAULT, "Command Log")
    else:
        log_dir = os.path.join(ASUNA_VAULT, "Conversations")

    os.makedirs(log_dir, exist_ok=True)
    log_file = os.path.join(log_dir, f"{datetime.now().strftime('%Y-%m-%d')}.md")

    try:
        with open(log_file, "a") as f:
            f.write(f"## {datetime.now().strftime('%H:%M')} — {tier_label}\n")
            f.write(f"- **Input:** {input_text}\n")
            if voice_filename:
                f.write(f"- **Voice:** {os.path.basename(voice_filename)}\n")
            f.write(f"- **Response:** {response}\n")
            if sent_file:
                f.write(f"- **File:** {sent_file['filename']} (id:{sent_file['id']})\n")
            f.write("\n")
    except Exception as e:
        print(f"ERROR: logging failed: {e}", flush=True)


# Old headers are `## 12:41 — Tier 1 (remote)`; call turns add `, call <id>`
# inside the parentheses and interrupted turns append ` [interrupted]`. The
# optional groups keep every old day file parseable.
HISTORY_HEADER_RE = re.compile(
    r"^##\s+(\d{2}:\d{2})\s+—\s+Tier\s+(\d+)\s*\(([^),]*)(?:,\s*call\s+([A-Za-z0-9-]+))?\)"
    r"(\s+\[interrupted\])?\s*$"
)
HISTORY_INPUT_RE = re.compile(r"^-\s+\*\*Input:\*\*\s?(.*)$")
HISTORY_VOICE_RE = re.compile(r"^-\s+\*\*Voice:\*\*\s?(.*)$")
HISTORY_RESPONSE_RE = re.compile(r"^-\s+\*\*Response:\*\*\s?(.*)$")
HISTORY_FILE_RE = re.compile(r"^-\s+\*\*File:\*\*\s?(.*)\s\(id:([0-9a-f]{32})\)\s*$")


def list_history_days():
    """Union of dates that have a log file in either Conversations/ or
    Command Log/, newest first. Filenames are expected as YYYY-MM-DD.md."""
    date_re = re.compile(r"^(\d{4}-\d{2}-\d{2})\.md$")
    days = set()
    for folder in ("Conversations", "Command Log"):
        dir_path = os.path.join(ASUNA_VAULT, folder)
        try:
            for fname in os.listdir(dir_path):
                m = date_re.match(fname)
                if m:
                    days.add(m.group(1))
        except FileNotFoundError:
            continue
    return sorted(days, reverse=True)


def _parse_log_file(path):
    """Parse a single day's log file (Conversations or Command Log schema)
    into a list of {time, tier, source, input, response, file, voice,
    call_id, interrupted} dicts. `call_id` is None and `interrupted` False
    for old headers that predate those suffixes. Tolerant of
    malformed/legacy lines — skips anything that doesn't match."""
    entries = []
    try:
        with open(path, "r") as f:
            lines = f.read().splitlines()
    except FileNotFoundError:
        return entries

    current = None
    pending_field = None  # "input" or "response", for multi-line continuation
    pending_blanks = 0    # blank lines inside the block (paragraph breaks)

    def flush():
        if current is not None and (current["input"] or current["response"] or current.get("file") or current.get("voice")):
            entries.append(current)

    for line in lines:
        header_m = HISTORY_HEADER_RE.match(line)
        if header_m:
            flush()
            time_str, tier_str, source, call_id, interrupted = header_m.groups()
            current = {
                "time": time_str,
                "tier": int(tier_str),
                "source": source.strip(),
                "input": "",
                "response": "",
                "file": None,
                "voice": None,
                "call_id": call_id,
                "interrupted": bool(interrupted),
            }
            pending_field = None
            pending_blanks = 0
            continue

        if current is None:
            continue

        input_m = HISTORY_INPUT_RE.match(line)
        if input_m:
            current["input"] = input_m.group(1)
            pending_field = "input"
            pending_blanks = 0
            continue

        voice_m = HISTORY_VOICE_RE.match(line)
        if voice_m:
            current["voice"] = voice_m.group(1)
            pending_field = None
            pending_blanks = 0
            continue

        response_m = HISTORY_RESPONSE_RE.match(line)
        if response_m:
            current["response"] = response_m.group(1)
            pending_field = "response"
            pending_blanks = 0
            continue

        file_m = HISTORY_FILE_RE.match(line)
        if file_m:
            current["file"] = {"filename": file_m.group(1), "id": file_m.group(2)}
            pending_field = None
            pending_blanks = 0
            continue

        if line.strip() == "":
            # Blank lines inside a multi-line block are paragraph breaks,
            # NOT the end of the block. Buffer them and only commit if the
            # block keeps going; a structural line (header/Input/Response)
            # or EOF drops the buffer.
            if pending_field in ("input", "response"):
                pending_blanks += 1
            continue

        # Continuation line of a multi-line input/response block.
        if pending_field in ("input", "response"):
            if pending_blanks:
                current[pending_field] += "\n" * pending_blanks
                pending_blanks = 0
            current[pending_field] = (current[pending_field] + "\n" + line).rstrip()

    flush()
    return entries


def get_history_for_day(date_str):
    """Merge Conversations/{date}.md and Command Log/{date}.md, sorted by
    time. `date_str` must already be validated as YYYY-MM-DD by the caller.

    Voice references are the day-kept audio files written by log_request.
    If the file is gone (midnight purge), the entry drops its `voice` field
    here so the UI falls back to the transcript text instead of a dead
    player — history must never break just because the audio was cleaned."""
    entries = []
    for folder in ("Conversations", "Command Log"):
        path = os.path.join(ASUNA_VAULT, folder, f"{date_str}.md")
        entries.extend(_parse_log_file(path))

    for e in entries:
        if e.get("voice"):
            name = os.path.basename(e["voice"])
            if not os.path.exists(os.path.join(ASUNA_VOICE_DIR, name)):
                e["voice"] = None

    entries.sort(key=lambda e: e["time"])
    return entries


def log_memory_mismatch(input_text, response, tier, source="remote"):
    log_dir = os.path.join(ASUNA_VAULT, "Review")
    os.makedirs(log_dir, exist_ok=True)
    log_file = os.path.join(log_dir, "memory-mismatches.md")
    try:
        with open(log_file, "a") as f:
            f.write(f"## {datetime.now().strftime('%Y-%m-%d %H:%M')} — Tier {tier} ({source})\n")
            f.write(f"- **Input:** {input_text}\n")
            f.write(f"- **Response:** {response}\n\n")
    except Exception as e:
        print(f"ERROR: memory mismatch logging failed: {e}", flush=True)

