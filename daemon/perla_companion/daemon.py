#!/usr/bin/env python3
"""
Perla backend daemon — the single brain for ALL surfaces (local hotkey/voice
via perla.sh, and remote phone access via Tailscale).

This replaces the old split between perla.sh (which used to talk to OpenCode
directly and keep its own session file) and perla-companion.py (which only
served the phone). Now there is exactly ONE process holding session state,
so a Tier 1 conversation started from your phone is the same OpenCode
session you continue from the laptop hotkey — and vice versa. Only two
sessions exist, ever: Tier 1 and Tier 2. Not one per surface.

perla.sh is now a thin local client: it captures mic audio, handles hotkey/
dmenu integration, and speaks responses locally — but it calls THIS daemon's
HTTP API instead of talking to OpenCode or Obsidian directly.

Local calls (from perla.sh, on 127.0.0.1) are trusted by virtue of being on
the machine and use a fixed local token. Remote calls (from the phone, over
Tailscale) go through the gate-password -> session-token flow as before.
"""

# pyright: reportArgumentType=false, reportCallIssue=false
# pyright: reportOptionalMemberAccess=false, reportGeneralTypeIssues=false
#
# This file is UNANNOTATED by design — it has no parameter or return
# annotations anywhere, and the repo has no type checker configured and no CI.
# An inferring checker therefore cannot see this file's one pervasive
# invariant, the (value, error) convention:
#
#     result, error = drive_list(rel)
#     if error:
#         return None, error
#     os.path.isdir(result)        # <- result is None only if error was set
#
# That is correct at runtime, but it depends on a relationship BETWEEN two
# tuple slots. Measured here: pyright does not narrow a destructured
# `tuple[str, None] | tuple[None, str]` from its sibling — not on `if error:`,
# not on `if error is not None:`, and not on the `if error is None:` positive
# branch. Annotating the helper does not help; only an explicit `assert x is
# not None` narrows, and ~60 of those in daemon code would be noise that
# `python -O` strips out anyway.
#
# So the four rules that ONLY fire on an unannotated Optional are muted here,
# scoped to this file, rather than papering over 61 individual sites with
# type: ignore. The alternative — annotating the whole file and teaching the
# checker the convention — is a real option and a much larger change; say the
# word and it is worth doing properly.
import base64
import hashlib
import json
import mimetypes
import os
import re
import tempfile
import time
import urllib.parse
import urllib.request
import uuid
from datetime import datetime, timedelta
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urlparse, parse_qs
import threading

from .config import *  # transitional
from . import auth
# Explicit imports of the other names that now live in auth: SESSION_TTL and
# SessionTokenStore are plain values (safe to bind by value); read_secret is
# re-exported for the transitional daemon module. The TOKENS are deliberately
# NOT imported here -- they are rebindable, so every use site reads
# auth.LOCAL_TOKEN / auth.ELEVATE_TOKEN.
from .auth import SESSION_TTL, SessionTokenStore, read_secret

# The session manager and its singleton now live in sessions.py. The object is
# stable (its methods mutate it, nothing rebinds it), so the star import is
# safe.
from .sessions import *  # transitional

# Upload decoding, the upload limits/extension tables and the OpenCode body
# assembly live in uploads.py. Its underscore names are not needed here.
from .uploads import *  # transitional
# Speech (markdown-to-prose for TTS, the perla-tts transport and whisper STT)
# now lives in speech.py. Its public names come across with the star import;
# no underscore helper from it is used here any more.
from .speech import *  # transitional
# File transfer (send_file/list_files resolution, staging, listing) and the
# last-staged tracker now live in transfer.py. The tracker's record helper is
# still called from here (the send_file handler records); the pop side moved
# with the turn reply parser into turns.py, which owns its mutable state via
# transfer.py.
from .transfer import *  # transitional
from .transfer import _record_staged_file
# Drive (the $HOME-rooted filesystem browser) now lives in drive.py. Its
# public operations come across with the star import; the one underscore
# helper still called from here is the add-to-chat extension check.
from .drive import *  # transitional
from .drive import _drive_add_to_chat_extensions
# System actions (screen lock/screenshot, desktop-file resolution, the fixed
# action/scoped-command tables, service helpers) now live in system.py. All of
# it comes across with the star import; no underscore helper from it is used
# here any more.
from .system import *  # transitional
# History (request logging, log parsing, memory-mismatch logging) now lives
# in history.py. All of it comes across with the star import; no underscore
# helper from it is used here.
from .history import *  # transitional
# Reminders (Reminders.md parsing, the shared file lock, repeat parsing and the
# create/cancel mutations) now live in reminders.py. The mutation helpers are
# underscore names still called from the HTTP handlers here.
from .reminders import *  # transitional
from .reminders import _append_reminder, _cancel_reminder
# The turn engine (per-tier turn registry, worker, question/permission polling
# with their auto-dismiss timers, interrupt and the reply parser) now lives in
# turns.py. Public names come across with the star import; the underscore
# helpers below are still called from the HTTP handlers and process_message.
from .turns import *  # transitional
from .turns import (
    _begin_turn, _clear_turn, _delete_paths, _get_turn, _interrupt_turn,
    _permission_payload, _resolve_permission, _resolve_question,
    _wait_for_turn_outcome, _wait_session_idle,
)

# The rebindable tokens and the token store live in auth.py; use sites read
# them as auth.LOCAL_TOKEN / auth.ELEVATE_TOKEN. This is the one process-wide
# store instance shared by the HTTP handler.
session_tokens = SessionTokenStore()


def is_memory_worthy(text):
    lower = text.lower().replace("'", "")
    keywords = [
        "remember", "prefer", "preference", "task", "note this", "important",
        "store", "save", "record", "reminder", "dont forget", "dont ever forget",
    ]
    return any(k in lower for k in keywords)


def is_destructive(text):
    lower = text.lower()
    destructive_patterns = [
        r"\bdelete\b", r"\brm\b", r"\bremove\b",
        r"\boverwrite\b", r"\bwrite\b.*\bfile\b",
        r"\bsudo\b", r"\bsystemctl\b", r"\breboot\b", r"\bshutdown\b",
        r"\bformat\b", r"\bkill\b", r"\bpkill\b",
    ]
    return any(re.search(p, lower) for p in destructive_patterns)


def is_screen_vision_request(text):
    """Phrases that mean 'look at my screen and tell me about it' — these
    need the LLM (to actually describe/reason about the image), so they go
    to the model with a screenshot attached. Deliberately distinct from the
    screenshot-capture path (view_screen MCP tool), which just returns the
    raw image with no description."""
    lower = text.lower()
    vision_phrases = (
        "what's on my screen", "whats on my screen",
        "what am i looking at", "what is on my screen",
        "describe my screen", "describe what's on my screen",
        "can you see my screen", "look at my screen",
        "what do you see on my screen", "explain what's on my screen",
        "explain whats on my screen", "tell me what's on my screen",
        "tell me whats on my screen", "what's happening on my screen",
    )
    return any(p in lower for p in vision_phrases)


def process_message(message, tier, source, confirm=False, user_image_paths=None,
                     text_attachments=None, voice_filename=None):
    """The single entrypoint every surface funnels through: OpenCode, then
    logging. Returns (response_text, tool_used, confirm_required,
    confirm_action, image_path, sent_file_ref) plus a 7th element: None for a
    normal reply, or a {"question_required": True, "request_id": ...,
    "questions": [...]} payload when the model paused for input. image_path is
    None except for two cases —
    a screen-vision request (captured screenshot sent alongside the model's
    description), or when the model used the view_screen MCP tool (whose
    screenshot only reaches the model, so a fresh one is captured to show
    the user). When the user attaches their own image(s)
    (user_image_paths), they win over screen capture, are sent to the model
    instead, and the temp files are removed afterwards. System actions are
    not matched by keywords in the text — the model triggers them
    explicitly via the system_action MCP tool, so there is no accidental
    keyword self-triggering.

    When a question outcome is returned, the reply (and this message's
    logging) resolve later via POST /api/question — the turn stays alive in
    the background holding the interaction open, and user-uploaded temp
    images are kept until the question is resolved rather than deleted.

    `text_attachments` is a list of (filename, content) tuples from
    decode_upload_text_files — unlike images, these were never sent as
    file parts to OpenCode; the model has no document-ingestion channel,
    only vision. Instead their content is rendered (format_text_attachments)
    and appended to the message TEXT itself before it's sent, so the model
    just reads them as part of the prompt. This happens here rather than
    in the caller so the prompt format lives in one place. The LOG does NOT get
    that text: it records the user's own words plus attachment_manifest_line's
    manifest, because pasting every uploaded file into Conversations/{date}.md
    and the History view drowns the conversation.
    """

    # Remember what the user actually typed before the file bodies are folded in.
    # `message` below becomes the full prompt the model reads, but the LOG gets
    # typed_message + a manifest instead — otherwise every uploaded file is
    # pasted in full into the day log and the History view.
    typed_message = message
    if text_attachments:
        rendered = format_text_attachments(text_attachments)
        if rendered:
            message = (message + "\n\n" + rendered) if message else rendered
    log_message = attachment_manifest_line(typed_message, text_attachments)

    vision_image_path = None
    if user_image_paths:
        # Explicit attachment(s) take precedence: the user wants those
        # images analyzed, not a fresh screen grab.
        pass
    else:
        # Screen vision — needs the model to actually look at and describe
        # the image, so it goes through the normal OpenCode call below with
        # an image part attached. Available at every tier, same as screenshot
        # capture, since it uses the same lock-safe capture_screenshot() and
        # carries no elevated privilege. (Direct system actions are NOT
        # matched by keywords here — the model triggers them deliberately
        # via the system_action MCP tool.)
        if is_screen_vision_request(message):
            vision_image_path, capture_error = capture_screenshot()
            if capture_error:
                log_request(message, capture_error, tier, False, source=source)
                _delete_paths(user_image_paths)
                return capture_error, False, False, None, None, None, None

    attach_paths = user_image_paths if user_image_paths else ([vision_image_path] if vision_image_path else None)

    if tier == 2 and is_destructive(message) and not confirm:
        _delete_paths(user_image_paths)
        return (
            "About to execute a potentially destructive action. Confirm?",
            False, True, message, None, None, None
        )

    sid = session_mgr.get_session(tier)
    if not sid:
        _delete_paths(user_image_paths)
        return "OpenCode server unavailable.", False, False, None, None, None, None

    port = SERVER_PORT_T1 if tier == 1 else SERVER_PORT_T2
    outcome = run_opencode_turn(
        sid, port, message, tier,
        image_path=attach_paths,
        cleanup_paths=user_image_paths,
    )

    turn = outcome.get("turn")
    if turn is not None:
        # Metadata the /api/question resolution path needs to log THIS message
        # once the model's final reply arrives on that later request.
        turn.message = message
        turn.source = source
        turn.voice_filename = voice_filename
        turn.has_user_images = bool(user_image_paths)

    if outcome["kind"] == "permission":
        # OpenCode is blocked on a permission prompt (e.g. a tool touching a
        # path outside the session's working directory). Headless `serve` has
        # no UI to answer it, so without this the tool stays parked until the
        # 900s timeout. Surface it as a card; /api/permission answers it and
        # the same turn then continues on to its final reply.
        return (
            None, False, False, None, None, None,
            _permission_payload(outcome["permission"], tier),
        )

    if outcome["kind"] == "question":
        # The model paused for input. Surface the question to the UI now; the
        # final reply and this turn's logging resolve on /api/question. Uploaded
        # temp images stay on the turn (deferred cleanup) until resolution, so
        # the image the model had in front of it when it paused is still present
        # once it answers — deleted in _finalize_turn when the turn completes.
        return (
            None, False, False, None, None, None,
            {"question_required": True,
             "request_id": outcome["request_id"],
             "questions": outcome["questions"]},
        )

    response_text, tool_used, obsidian_write, view_screen_used, sent_file_ref = outcome["reply"]

    if outcome.get("interrupted"):
        # The turn was stopped (by the Stop button, or superseded by a newer
        # message) before the model produced a reply. INTERRUPTED_REPLY is
        # synthetic, not the model speaking, so it is returned as-is and never
        # logged, written to memory, or treated as a real response.
        return response_text, False, False, None, None, None, None

    log_request(log_message, response_text, tier, tool_used, source=source,
                 sent_file=sent_file_ref, voice_filename=voice_filename)

    # Scanned against the user's own words, not the prompt: a source file that
    # happens to contain the word "remember" or "important" would otherwise
    # trigger a memory write off the back of an upload.
    if is_memory_worthy(typed_message) and not obsidian_write:
        log_memory_mismatch(message, response_text, tier, source=source)
        print("WARNING: memory-worthy input with no Obsidian write detected", flush=True)

    # When the model used the view_screen MCP tool, it saw the screenshot
    # but the user didn't — that tool returns the image to the model only,
    # consumed inside the OpenCode session. Capture a matching screenshot
    # so the UI can show the user the actual picture (same serving path as
    # the fixed-phrase vision path below). The model already got its own
    # copy from the MCP tool, so this one is only for display, not re-sent
    # to OpenCode.
    display_image_path = vision_image_path
    if display_image_path is None and view_screen_used and not user_image_paths:
        display_image_path, capture_error = capture_screenshot()
        if capture_error:
            print(f"WARNING: view_screen display capture failed: {capture_error}", flush=True)

    # image_path returned to the caller is the CAPTURED screenshot (which
    # the web UI re-serves via /api/screenshot); user uploads are instead
    # echoed client-side from their data URLs, so nothing to re-serve.
    return response_text, tool_used, False, None, display_image_path, sent_file_ref, None


# ---------------------------------------------------------------------------
# HTTP Handler
# ---------------------------------------------------------------------------
class CompanionHandler(BaseHTTPRequestHandler):

    def log_message(self, format, *args):
        pass

    def send_json(self, code, data):
        body = json.dumps(data).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Access-Control-Allow-Origin", "*")
        self.end_headers()
        self.wfile.write(body)

    def send_file(self, path, content_type):
        try:
            with open(path, "rb") as f:
                data = f.read()
            self.send_response(200)
            self.send_header("Content-Type", content_type)
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)
        except FileNotFoundError:
            self.send_error(404)

    def check_auth(self):
        auth_header = self.headers.get("Authorization", "")
        if auth_header.startswith("Bearer "):
            token = auth_header[7:]
            if session_tokens.validate(token):
                return True
            if auth.ELEVATE_TOKEN and token == auth.ELEVATE_TOKEN:
                return True
        self.send_json(401, {"error": "unauthorized"})
        return False

    def get_source(self):
        """Local (perla.sh, using LOCAL_TOKEN) vs remote (phone, gated
        session token) — used only for logging/labelling, not permissions."""
        auth_header = self.headers.get("Authorization", "")
        if auth_header.startswith("Bearer ") and auth_header[7:] == auth.LOCAL_TOKEN:
            return "local"
        return "remote"

    def get_effective_tier(self, requested_tier=None):
        """Local callers (perla.sh) may explicitly request a tier — trusted
        outright since they're on 127.0.0.1 with the local token.

        Remote callers (phone/browser) may also request a tier explicitly
        now that the UI has separate Tier 1 / Tier 2 chats:
          - tier 1 is always honored (dropping privilege is free)
          - tier 2 is honored only if the session is currently elevated
          - no explicit tier falls back to the old implicit behavior
            (elevated -> 2, otherwise -> 1) for backward compatibility
        Returns (tier, error) — error is None on success, or a short
        string the caller should surface instead of silently reassigning
        the tier.
        """
        auth_header = self.headers.get("Authorization", "")
        if auth_header.startswith("Bearer ") and auth_header[7:] == auth.LOCAL_TOKEN and requested_tier in (1, 2):
            return requested_tier, None

        if auth_header.startswith("Bearer "):
            token = auth_header[7:]
            elevated = session_tokens.validate(token) and session_tokens.is_elevated(token)
            if requested_tier == 1:
                return 1, None
            if requested_tier == 2:
                if elevated:
                    return 2, None
                return None, "Tier 2 requires Full Mode — elevate first."
            # No explicit tier requested: old implicit behavior.
            return (2 if elevated else 1), None

        return 1, None

    def read_body(self):
        length = int(self.headers.get("Content-Length", 0))
        return self.rfile.read(length) if length > 0 else b""

    def do_OPTIONS(self):
        self.send_response(204)
        self.send_header("Access-Control-Allow-Origin", "*")
        self.send_header("Access-Control-Allow-Methods", "GET, POST, OPTIONS")
        self.send_header("Access-Control-Allow-Headers", "Authorization, Content-Type")
        self.end_headers()

    def do_GET(self):
        parsed = urlparse(self.path)
        path = parsed.path

        if path == "/api/health":
            self.send_json(200, {"status": "ok"})
            return

        if path == "/api/avatar":
            # Unauthenticated by design: the browser's <link rel="icon">
            # and the pre-gate lock screen both need to load this before
            # any auth token exists, and a profile picture isn't sensitive
            # vault/conversation data — same trust tier as /api/health.
            if os.path.exists(PERLA_AVATAR):
                ext = os.path.splitext(PERLA_AVATAR)[1].lower()
                content_type = {
                    ".jpg": "image/jpeg", ".jpeg": "image/jpeg",
                    ".png": "image/png", ".webp": "image/webp",
                    ".gif": "image/gif",
                }.get(ext, "application/octet-stream")
                self.send_file(PERLA_AVATAR, content_type)
            else:
                self.send_error(404)
            return

        if path.startswith("/api/voice/"):
            if not self.check_auth():
                return
            filename = os.path.basename(path)
            if not VOICE_FILE_RE.match(filename):
                self.send_error(400)
                return
            self.send_file(os.path.join(PERLA_VOICE_DIR, filename), "audio/webm")
            return

        if path == "/manifest.webmanifest":
            # PWA metadata for install-to-home-screen. Unauthenticated (same
            # trust tier as /api/avatar) — it just names the palette and the
            # avatar icon; no session data. Reuses profile.jpg as the icon so
            # no extra assets need to ship.
            ext = ""
            if os.path.exists(PERLA_AVATAR):
                ext = os.path.splitext(PERLA_AVATAR)[1].lower()
            icon_type = {
                ".png": "image/png", ".jpg": "image/jpeg", ".jpeg": "image/jpeg",
                ".webp": "image/webp", ".gif": "image/gif",
            }.get(ext, "image/png")
            manifest = {
                "name": "Perla",
                "short_name": "Perla",
                "start_url": "/",
                "display": "standalone",
                "background_color": "#17131a",
                "theme_color": "#17131a",
                "icons": [{
                    "src": "/api/avatar",
                    "sizes": "any",
                    "type": icon_type,
                }],
            }
            payload = json.dumps(manifest).encode("utf-8")
            self.send_response(200)
            self.send_header("Content-Type", "application/manifest+json")
            self.send_header("Content-Length", str(len(payload)))
            self.send_header("Cache-Control", "no-store")
            self.end_headers()
            self.wfile.write(payload)
            return

        if path.startswith("/api/audio/"):
            if not self.check_auth():
                return
            filename = os.path.basename(path)
            if not re.match(r'^[0-9a-f-]+\.mp3$', filename):
                self.send_error(400)
                return
            audio_path = os.path.join(PERLA_AUDIO_DIR, filename)
            self.send_file(audio_path, "audio/mpeg")
            return

        if path.startswith("/api/screenshot/"):
            if not self.check_auth():
                return
            filename = os.path.basename(path)
            if not re.match(r'^[0-9a-f-]+\.png$', filename):
                self.send_error(400)
                return
            screenshot_path = os.path.join(PERLA_SCREENSHOT_DIR, filename)
            self.send_file(screenshot_path, "image/png")
            return

        if path.startswith("/api/files/"):
            if not self.check_auth():
                return
            parts = [p for p in path[len("/api/files/"):].split("/") if p]
            if len(parts) != 2 or not re.match(r'^[0-9a-f]{32}$', parts[0]):
                self.send_error(400)
                return
            file_id, filename = parts
            file_path = os.path.join(PERLA_SENT_FILES_DIR, file_id, os.path.basename(filename))
            if not os.path.isfile(file_path):
                self.send_error(404)
                return
            content_type = mimetypes.guess_type(filename)[0] or "application/octet-stream"
            self.send_file(file_path, content_type)
            return

        if path == "/api/history/days":
            if not self.check_auth():
                return
            try:
                days = list_history_days()
            except Exception as e:
                print(f"ERROR: listing history days failed: {e}", flush=True)
                self.send_json(500, {"error": "failed to list history"})
                return
            self.send_json(200, {"days": days})
            return

        if path == "/api/history/day":
            if not self.check_auth():
                return
            qs = parse_qs(parsed.query)
            date_str = (qs.get("date") or [""])[0]
            if not re.match(r'^\d{4}-\d{2}-\d{2}$', date_str):
                self.send_json(400, {"error": "invalid or missing date (expected YYYY-MM-DD)"})
                return
            try:
                entries = get_history_for_day(date_str)
            except Exception as e:
                print(f"ERROR: reading history for {date_str} failed: {e}", flush=True)
                self.send_json(500, {"error": "failed to read history"})
                return
            self.send_json(200, {"date": date_str, "entries": entries})
            return

        if path == "/api/session/check":
            # Cheap, side-effect-free: just confirms the caller's bearer
            # token is still valid. check_auth() already sends the 401
            # itself when the token's dead, so a 200 here IS the "session
            # is fine" signal — the hamburger menu's "Check Session" button
            # calls this and only needs to look at the status code.
            if not self.check_auth():
                return
            self.send_json(200, {"ok": True})
            return

        if path == "/api/scoped-commands":
            if not self.check_auth():
                return
            commands = [
                {"name": name, "label": entry["label"]}
                for name, entry in SCOPED_COMMANDS.items()
            ]
            self.send_json(200, {"ok": True, "commands": commands})
            return

        if path == "/api/reminders":
            if not self.check_auth():
                return
            try:
                reminders = get_reminders()
            except Exception as e:
                print(f"ERROR: reading reminders failed: {e}", flush=True)
                self.send_json(500, {"error": "failed to read reminders"})
                return
            self.send_json(200, reminders)
            return

        if path == "/api/drive/list":
            if not self.check_auth():
                return
            qs = parse_qs(parsed.query)
            rel_path = (qs.get("path") or [""])[0]
            show_hidden = (qs.get("hidden") or ["0"])[0] in ("1", "true", "yes")
            result, error = drive_list(rel_path, show_hidden=show_hidden)
            if error:
                self.send_json(404, {"ok": False, "error": error})
                return
            self.send_json(200, {"ok": True, **result})
            return

        if path == "/api/drive/download":
            if not self.check_auth():
                return
            qs = parse_qs(parsed.query)
            rel_path = (qs.get("path") or [""])[0]
            abs_path, filename, error = drive_read_for_download(rel_path)
            if error:
                self.send_json(404, {"error": error})
                return
            content_type = mimetypes.guess_type(filename)[0] or "application/octet-stream"
            try:
                with open(abs_path, "rb") as f:
                    data = f.read()
            except OSError:
                self.send_json(404, {"error": "couldn't read file"})
                return
            self.send_response(200)
            self.send_header("Content-Type", content_type)
            self.send_header("Content-Length", str(len(data)))
            self.send_header(
                "Content-Disposition",
                "attachment; filename=" + json.dumps(filename),
            )
            self.end_headers()
            self.wfile.write(data)
            return

        if path == "/api/drive/view":
            if not self.check_auth():
                return
            qs = parse_qs(parsed.query)
            rel_path = (qs.get("path") or [""])[0]
            text, filename, error = drive_read_for_view(rel_path)
            if error:
                self.send_json(404, {"ok": False, "error": error})
                return
            self.send_json(200, {"ok": True, "filename": filename, "content": text})
            return

        if path == "/":
            html_path = os.path.join(
                os.path.expanduser("~/.config/perla"),
                "perla-companion.html"
            )
            self.send_file(html_path, "text/html")
            return

        self.send_error(404)

    def do_POST(self):
        parsed = urlparse(self.path)
        path = parsed.path

        if path == "/api/gate":
            self.handle_gate()
            return

        if path != "/api/health" and not self.check_auth():
            return

        if path == "/api/text":
            self.handle_text()
            return

        if path == "/api/voice":
            self.handle_voice()
            return

        if path == "/api/elevate":
            self.handle_elevate()
            return

        if path == "/api/speak-local":
            self.handle_speak_local()
            return

        if path == "/api/internal/restart":
            self.handle_internal_restart()
            return

        if path == "/api/internal/screenshot":
            self.handle_internal_screenshot()
            return

        if path == "/api/internal/send-file":
            self.handle_internal_send_file()
            return

        if path == "/api/internal/list-files":
            self.handle_internal_list_files()
            return

        if path == "/api/drive/mkdir":
            self.handle_drive_mkdir()
            return

        if path == "/api/drive/delete":
            self.handle_drive_delete()
            return

        if path == "/api/drive/restore":
            self.handle_drive_restore()
            return

        if path == "/api/drive/copy":
            self.handle_drive_copy()
            return

        if path == "/api/drive/move":
            self.handle_drive_move()
            return

        if path == "/api/drive/upload":
            self.handle_drive_upload()
            return

        if path == "/api/drive/add-to-chat":
            self.handle_drive_add_to_chat()
            return

        if path == "/api/internal/system-action":
            self.handle_internal_system_action()
            return

        if path == "/api/reminders":
            self.handle_reminders_post()
            return

        if path == "/api/quick-action":
            self.handle_quick_action()
            return

        if path == "/api/question":
            self.handle_question()
            return

        if path == "/api/permission":
            self.handle_permission()
            return

        if path == "/api/transcribe":
            self.handle_transcribe()
            return

        if path == "/api/interrupt":
            self.handle_interrupt()
            return

        if path == "/api/scoped-command":
            self.handle_scoped_command()
            return

        self.send_error(404)

    def handle_gate(self):
        try:
            body = json.loads(self.read_body())
        except (json.JSONDecodeError, ValueError):
            self.send_json(400, {"error": "invalid JSON"})
            return

        password = body.get("password", "")
        if not GATE_PASSWORD or password != GATE_PASSWORD:
            self.send_json(401, {"error": "invalid password"})
            return

        token = session_tokens.create()
        self.send_json(200, {"token": token, "expires_in": SESSION_TTL})

    def _reply_media(self, response_text, image_path, sent_file, tier, source):
        """Shared shaping of a final assistant reply into the media URLs the
        web UI expects: TTS audio for remote callers, the (optional) screenshot
        to re-serve, and the staged-file download payload."""
        audio_url = None
        if source == "remote" and response_text:
            audio_path = generate_tts(response_text)
            audio_url = f"/api/audio/{os.path.basename(audio_path)}" if audio_path else None
        image_url = f"/api/screenshot/{os.path.basename(image_path)}" if image_path else None
        file_payload = (
            {"url": f"/api/files/{sent_file['id']}/{sent_file['filename']}", "filename": sent_file["filename"]}
            if sent_file else None
        )
        return audio_url, image_url, file_payload

    def handle_permission(self):
        """The user's answer to an OpenCode permission prompt.

        OpenCode raises these for actions that need explicit approval — most
        often a tool reaching outside the session's working directory. The
        interactive TUI renders Allow once / Always / Reject; driven headlessly
        there is nothing to answer it, so the tool parks forever and the turn
        hangs. This forwards the choice, then waits on the SAME turn for the
        final reply (or another prompt) and returns it in the same success
        shape as handle_text, so one user message can span several
        permission round-trips before its reply lands.
        """
        try:
            body = json.loads(self.read_body())
        except (json.JSONDecodeError, ValueError):
            self.send_json(400, {"error": "invalid JSON"})
            return

        tier = body.get("tier")
        request_id = body.get("request_id", "")
        reply = body.get("reply", "once")
        if reply not in ("once", "always", "reject"):
            self.send_json(400, {"error": "reply must be once, always or reject"})
            return

        turn = _get_turn(tier)
        if turn is None or turn.permission is None or turn.permission["id"] != request_id:
            self.send_json(404, {"error": "permission not found", "request_id": request_id})
            return

        # Mark it answered BEFORE forwarding, so nothing re-surfaces it while
        # the reply is in flight. The auto-reject timer is cancelled here for
        # the same reason: it would otherwise fire against a request that is
        # already being answered.
        with turn.cond:
            turn.answered_request_ids.add(request_id)
            turn.permission = None
            if turn.permission_timer is not None:
                turn.permission_timer.cancel()
                turn.permission_timer = None
            turn.cond.notify_all()

        if not _resolve_permission(turn, request_id, reply, body.get("message")):
            self.send_json(502, {"error": "failed to forward permission reply to OpenCode"})
            return

        source = turn.source or "remote"
        outcome = _wait_for_turn_outcome(turn)
        if outcome["kind"] == "permission":
            self.send_json(200, _permission_payload(outcome["permission"], tier))
            return

        if outcome["kind"] == "question":
            self.send_json(200, {
                "question_required": True,
                "request_id": outcome["request_id"],
                "questions": outcome["questions"],
                "tier": tier,
            })
            return

        response_text, tool_used, obsidian_write, view_screen_used, sent_file_ref = outcome["reply"]

        if outcome.get("interrupted"):
            _clear_turn(tier, turn)
            self.send_json(200, {"text": response_text, "tier": tier, "interrupted": True})
            return

        if not response_text.strip() and reply == "reject":
            # The turn is over and the model had nothing to say after the
            # refusal (the reject message usually gets it talking, but a
            # truncated/aborted turn can still land empty). "You rejected
            # that" beats a bare "(no response)" — the user gets told what
            # happened instead of staring at a placeholder.
            response_text = "You rejected that, so I didn't do it."

        message = turn.message or ""
        log_request(message, response_text, tier, tool_used, source=source,
                     sent_file=sent_file_ref, voice_filename=turn.voice_filename)
        if is_memory_worthy(message) and not obsidian_write:
            log_memory_mismatch(message, response_text, tier, source=source)
            print("WARNING: memory-worthy input with no Obsidian write detected", flush=True)

        display_image_path = None
        if view_screen_used and not turn.has_user_images:
            display_image_path, capture_error = capture_screenshot()
            if capture_error:
                print(f"WARNING: view_screen display capture failed: {capture_error}", flush=True)

        audio_url, image_url, file_payload = self._reply_media(
            response_text, display_image_path, sent_file_ref, tier, source)
        self.send_json(200, {
            "text": response_text,
            "tier": tier,
            "image": image_url,
            "audio": audio_url,
            "file": file_payload,
            "question_required": False,
        })

    def handle_interrupt(self):
        """Stops whatever this tier is doing right now — the in-flight
        generation (aborted server-side) and/or a question the model is blocked
        on (rejected). Whoever was waiting on that turn gets the
        INTERRUPTED_REPLY, and the session is left free for the next message.

        This is the explicit "stop" button; sending a new message interrupts
        too (see run_opencode_turn), so the button is only needed when you
        want to stop without sending anything."""
        try:
            body = json.loads(self.read_body() or "{}")
        except (json.JSONDecodeError, ValueError):
            self.send_json(400, {"error": "invalid JSON"})
            return
        tier = body.get("tier", 1)
        try:
            tier = int(tier)
        except (TypeError, ValueError):
            self.send_json(400, {"error": "invalid tier"})
            return
        interrupted = _interrupt_turn(tier)
        self.send_json(200, {"ok": True, "interrupted": interrupted, "tier": tier})

    def handle_question(self):
        """The phone's answer to a question the model asked. Forwards the
        reply/reject to the blocked OpenCode session, then waits on the SAME
        turn for the model's final reply (or another question) and returns it
        in the same success shape as handle_text — so one user message can
        span several question round-trips before its reply lands.

        Also resolves stale questions: when the question came from an earlier
        (abandoned) turn, the message turn never started; resolving the
        question un-sticks the busy session, then this message's turn begins
        once the session drains. All bookkeeping the originating message turn
        deferred — temp-image cleanup and request logging — is finalized here.
        """
        try:
            body = json.loads(self.read_body())
        except (json.JSONDecodeError, ValueError):
            self.send_json(400, {"error": "invalid JSON"})
            return

        tier = body.get("tier")
        request_id = body.get("request_id", "")
        answers = body.get("answers")
        dismiss = bool(body.get("dismiss", False))

        turn = _get_turn(tier)
        if turn is None or turn.question is None or turn.question["request_id"] != request_id:
            self.send_json(404, {"error": "question not found", "request_id": request_id})
            return

        # Mark the question answered BEFORE forwarding it, so the auto-dismiss
        # timer can't race us and reject it a moment after the user answered.
        with turn.cond:
            turn.answered_request_ids.add(request_id)
            if turn.dismiss_timer is not None:
                turn.dismiss_timer.cancel()
                turn.dismiss_timer = None
            turn.question = None
            turn.cond.notify_all()

        if not dismiss and not answers:
            answers = [[]]
        if not _resolve_question(turn, request_id, answers, dismiss=dismiss):
            self.send_json(502, {"error": "failed to forward answer to OpenCode"})
            return

        if not turn.began:
            # Stale-question case: the message turn never started. Resolving
            # the question un-stuck the session; wait for it to drain before
            # sending the actual message so it doesn't queue silently.
            if not _wait_session_idle(turn):
                _clear_turn(tier, turn)
                self.send_json(504, {"error": "session still busy after question was resolved"})
                return
            _begin_turn(turn)

        source = turn.source or "remote"
        outcome = _wait_for_turn_outcome(turn)
        if outcome["kind"] == "permission":
            self.send_json(200, _permission_payload(outcome["permission"], tier))
            return

        if outcome["kind"] == "question":
            self.send_json(200, {
                "question_required": True,
                "request_id": outcome["request_id"],
                "questions": outcome["questions"],
                "tier": tier,
            })
            return

        response_text, tool_used, obsidian_write, view_screen_used, sent_file_ref = outcome["reply"]

        if outcome.get("interrupted"):
            # The turn was stopped while we waited on it — INTERRUPTED_REPLY is
            # synthetic, so it skips logging/memory/display-capture entirely and
            # is returned as a plain reply. Deferred temp files still go.
            _clear_turn(tier, turn)
            self.send_json(200, {"text": response_text, "tier": tier, "interrupted": True})
            return

        # The reply to the original message finally landed — log it exactly as
        # process_message would have if there'd been no question in between.
        message = turn.message or ""
        log_request(message, response_text, tier, tool_used, source=source,
                     sent_file=sent_file_ref, voice_filename=turn.voice_filename)
        if is_memory_worthy(message) and not obsidian_write:
            log_memory_mismatch(message, response_text, tier, source=source)
            print("WARNING: memory-worthy input with no Obsidian write detected", flush=True)

        display_image_path = None
        if view_screen_used and not turn.has_user_images:
            display_image_path, capture_error = capture_screenshot()
            if capture_error:
                print(f"WARNING: view_screen display capture failed: {capture_error}", flush=True)

        audio_url, image_url, file_payload = self._reply_media(
            response_text, display_image_path, sent_file_ref, tier, source
        )

        _clear_turn(tier, turn)

        self.send_json(200, {
            "text": response_text, "audio": audio_url, "tier": tier, "image": image_url,
            "file": file_payload, "question_required": False,
        })

    def handle_text(self):
        try:
            body = json.loads(self.read_body())
        except (json.JSONDecodeError, ValueError):
            self.send_json(400, {"error": "invalid JSON"})
            return

        message = body.get("message", "").strip()
        # `images` (a list) is the current field; `image` (a single data
        # URL) is kept working for any older client that hasn't switched
        # to multi-image yet.
        images_field = body.get("images")
        if images_field is None and body.get("image"):
            images_field = [body.get("image")]

        # `text_files`: list of {"data": <data URL>, "filename": <name>}
        # for text/code AND document-format attachments (markdown, .py,
        # .nix, but also .pdf, .docx, .pptx, .xlsx, etc). This is a
        # SEPARATE field from `images` since the two start out handled
        # completely differently — plain text/code and converted document
        # TEXT (docx/xlsx/etc) get inlined into the message text; PDF/PPTX
        # get converted into page-image PNGs by decode_upload_text_files
        # and from that point on are merged into the exact same
        # user_image_paths list as a normal image upload (see below), so
        # the model sees them exactly like a photo the user attached.
        text_files_field = body.get("text_files")

        text_attachments = []
        document_image_pages = []  # list of (filename, [png_bytes, ...])
        text_file_warnings = []
        if text_files_field:
            text_attachments, document_image_pages, text_file_warnings = decode_upload_text_files(text_files_field)

        if not message and not images_field and not text_attachments and not document_image_pages:
            # Nothing usable at all — either truly empty, or every
            # attached file was rejected and there was no image/typed
            # text to fall back on. Surface the per-file reasons if there
            # were any, so the user knows WHY nothing was sent.
            if text_file_warnings:
                self.send_json(400, {
                    "error": "; ".join(text_file_warnings),
                })
            else:
                self.send_json(400, {"error": "empty message"})
            return

        user_image_paths = None
        if images_field:
            user_image_paths, upload_error = decode_upload_images(images_field)
            if upload_error:
                self.send_json(400, {"error": upload_error, "message": message})
                return

        # Write converted PDF/PPTX page images to disk (same directory
        # user-uploaded images already use) and fold them into
        # user_image_paths, so process_message/call_opencode don't need
        # to know these came from a document conversion rather than a
        # direct image upload — from here on they're indistinguishable.
        if document_image_pages:
            if user_image_paths is None:
                user_image_paths = []
            # decode_upload_text_files already capped each individual
            # document's page count against MAX_IMAGES_PER_MESSAGE, but
            # that check couldn't see a SEPARATE `images` upload in the
            # same request — re-check the combined total here and trim
            # from the end (later documents lose pages first) rather
            # than silently exceeding the per-message image budget.
            budget = MAX_IMAGES_PER_MESSAGE - len(user_image_paths)
            for doc_filename, pages in document_image_pages:
                if budget <= 0:
                    text_file_warnings.append(
                        f"'{doc_filename}' skipped — the {MAX_IMAGES_PER_MESSAGE}-image "
                        "limit for this message was already reached"
                    )
                    continue
                if len(pages) > budget:
                    text_file_warnings.append(
                        f"'{doc_filename}' only its first {budget} page(s) were attached "
                        f"(the {MAX_IMAGES_PER_MESSAGE}-image limit for this message)"
                    )
                    pages = pages[:budget]
                budget -= len(pages)

                base_name = os.path.splitext(doc_filename)[0]
                base_name = re.sub(r"[^A-Za-z0-9_-]+", "-", base_name)[:60] or "document"
                for page_num, png_bytes in enumerate(pages, start=1):
                    os.makedirs(PERLA_SCREENSHOT_DIR, exist_ok=True)
                    page_path = os.path.join(
                        PERLA_SCREENSHOT_DIR,
                        f"upload-{base_name}-p{page_num}-{uuid.uuid4().hex[:8]}.png",
                    )
                    try:
                        with open(page_path, "wb") as f:
                            f.write(png_bytes)
                        user_image_paths.append(page_path)
                    except OSError as e:
                        text_file_warnings.append(
                            f"'{doc_filename}' page {page_num} couldn't be saved ({e})"
                        )

        if not message and not text_attachments and user_image_paths:
            # Image-only send (whether from a direct upload, a converted
            # PDF/PPTX, or a mix) — give the model something to do.
            n = len(user_image_paths)
            message = "Analyze this image." if n == 1 else f"Analyze these {n} images."

        confirm = body.get("confirm", False)
        requested_tier = body.get("tier")  # local callers (perla.sh) may pass this
        source = self.get_source()
        tier, tier_error = self.get_effective_tier(requested_tier)
        if tier_error:
            if user_image_paths:
                for p in user_image_paths:
                    try:
                        os.unlink(p)
                    except OSError:
                        pass
            self.send_json(403, {"error": tier_error})
            return

        response_text, tool_used, confirm_required, action, image_path, sent_file, question_payload = process_message(
            message, tier, source, confirm=confirm, user_image_paths=user_image_paths,
            text_attachments=text_attachments,
        )

        if confirm_required:
            self.send_json(200, {
                "text": response_text,
                "confirm_required": True,
                "action": action,
                "file_warnings": text_file_warnings or None,
            })
            return

        if question_payload:
            self.send_json(200, {
                **question_payload,
                "tier": tier,
                "file_warnings": text_file_warnings or None,
            })
            return

        audio_url, image_url, file_payload = self._reply_media(
            response_text, image_path, sent_file, tier, source
        )

        self.send_json(200, {
            "text": response_text, "audio": audio_url, "tier": tier, "image": image_url,
            "file": file_payload,
            # Non-fatal per-file rejections (unsupported type, too large,
            # not UTF-8, conversion failure, etc.) — surfaced alongside a
            # normal 200 response so the UI can show a small warning
            # without treating the whole request as failed, since the
            # rest of the message (if any) still went through.
            "file_warnings": text_file_warnings or None,
        })

    def handle_voice(self):
        content_type = self.headers.get("Content-Type", "")
        if "multipart/form-data" not in content_type:
            self.send_json(400, {"error": "expected multipart/form-data"})
            return

        boundary = None
        for part in content_type.split(";"):
            part = part.strip()
            if part.startswith("boundary="):
                boundary = part[9:].strip('"')
                break

        if not boundary:
            self.send_json(400, {"error": "no boundary in Content-Type"})
            return

        raw = self.read_body()
        audio_data = self._parse_multipart_audio(raw, boundary)

        if not audio_data:
            self.send_json(400, {"error": "no audio field in form data"})
            return

        tier_field = self._parse_multipart_field(raw, boundary, "tier")
        requested_tier = None
        if tier_field:
            try:
                requested_tier = int(tier_field.decode().strip())
            except ValueError:
                requested_tier = None

        tmp = tempfile.NamedTemporaryFile(suffix=".webm", delete=False)
        tmp.write(audio_data)
        tmp.close()

        # Preserve the user's voice message so it can be replayed in chat for
        # up to a day. Lives in PERLA_VOICE_DIR (swept at midnight, not the
        # 1-hour TTS dir) so the bubble survives until then. If we can't
        # store it, the turn still proceeds — the UI just renders text.
        voice_filename = None
        try:
            os.makedirs(PERLA_VOICE_DIR, exist_ok=True)
            ext = os.path.splitext(tmp.name)[1].lower() or ".webm"
            if ext not in (".webm", ".m4a", ".mp3", ".wav", ".oga", ".ogg"):
                ext = ".webm"
            voice_name = f"{uuid.uuid4()}{ext}"
            voice_path = os.path.join(PERLA_VOICE_DIR, voice_name)
            with open(voice_path, "wb") as vf:
                vf.write(audio_data)
            voice_filename = voice_name
        except OSError:
            print("WARNING: could not store voice message", flush=True)

        try:
            transcript = transcribe_audio(tmp.name)
        finally:
            os.unlink(tmp.name)

        if not transcript:
            if voice_filename:
                try:
                    os.unlink(os.path.join(PERLA_VOICE_DIR, voice_filename))
                except OSError:
                    pass
            self.send_json(200, {
                "transcript": "",
                "text": "I couldn't understand the audio. Could you try again?",
                "audio": None,
                "voice": None
            })
            return

        source = self.get_source()
        tier, tier_error = self.get_effective_tier(requested_tier)
        if tier_error:
            self.send_json(403, {"error": tier_error, "transcript": transcript})
            return

        response_text, tool_used, confirm_required, action, image_path, sent_file, question_payload = process_message(
            transcript, tier, source, confirm=False, voice_filename=voice_filename
        )

        if question_payload:
            self.send_json(200, {
                **question_payload,
                "transcript": transcript,
                "voice": f"/api/voice/{voice_filename}" if voice_filename else None,
                "tier": tier,
                "confirm_required": False,
                "action": None,
            })
            return

        audio_url, image_url, file_payload = self._reply_media(
            response_text, image_path, sent_file, tier, source
        )

        self.send_json(200, {
            "transcript": transcript,
            "text": response_text,
            "audio": audio_url,
            "voice": f"/api/voice/{voice_filename}" if voice_filename else None,
            "confirm_required": confirm_required,
            "action": action,
            "tier": tier,
            "image": image_url,
            "file": file_payload,
        })

    def handle_transcribe(self):
        """Local-only: transcribe an audio file and return just the text.

        perla.sh needs this to turn a spoken ANSWER to a question or
        permission prompt into text without spending a whole model turn on
        it — /api/voice would transcribe and then run the model, which is
        exactly what we're trying to avoid mid-prompt.

        Local-only like speak-local: it ingests raw microphone audio, so it
        is not exposed to remote (phone) callers.
        """
        if self.get_source() != "local":
            self.send_json(403, {"error": "local only"})
            return
        content_type = self.headers.get("Content-Type", "")
        if "multipart/form-data" not in content_type:
            self.send_json(400, {"error": "expected multipart/form-data"})
            return
        boundary = None
        for part in content_type.split(";"):
            part = part.strip()
            if part.startswith("boundary="):
                boundary = part[9:].strip('"')
        if not boundary:
            self.send_json(400, {"error": "no boundary in Content-Type"})
            return
        raw = self.read_body()
        audio_data = self._parse_multipart_audio(raw, boundary)
        if not audio_data:
            self.send_json(400, {"error": "no audio field in form data"})
            return
        tmp = tempfile.NamedTemporaryFile(suffix=".webm", delete=False)
        try:
            tmp.write(audio_data)
            tmp.close()
            text = (transcribe_audio(tmp.name) or "").strip()
            # whisper prefixes every segment with a timestamp ("option two"
            # arrives as "[00:00:00.000 --> 00:00:03.000]   option two") and
            # reports silence as a BLANK_AUDIO marker rather than returning
            # nothing. /api/voice has always passed that through and the model
            # copes with it fine, so it is left alone. This endpoint is
            # different: its output is POSTed back as the user's spoken
            # ANSWER, so the markers have to come off or an option reply would
            # match nothing and silence would be answered verbatim. Stripping
            # them also reduces silence to "", which the caller reads as
            # "I didn't catch that".
            #
            # Only segment markers go: a bare "14:30" in a spoken answer is
            # real content, so the pattern requires the "-->" arrow instead of
            # removing every timestamp-looking token. whisper is inconsistent
            # about brackets and time format (HH:MM:SS.mmm in some segments,
            # MM:SS.mmm in others), so the "[" / "]" and seconds field are
            # both optional.
            text = re.sub(
                r"\[?\d{1,2}:\d{2}(?::\d{2})?(?:\.\d+)?\s*-->\s*"
                r"\d{1,2}:\d{2}(?::\d{2})?(?:\.\d+)?\]?",
                " ", text,
            )
            text = text.replace("BLANK_AUDIO", " ")
            text = re.sub(r"[\[\]]", " ", text)
            text = re.sub(r"\s+", " ", text).strip()
            self.send_json(200, {"text": text})
        except Exception as e:
            print(f"ERROR: transcription failed: {e}", flush=True)
            self.send_json(500, {"error": "transcription failed"})
        finally:
            try:
                os.unlink(tmp.name)
            except OSError:
                pass

    def handle_speak_local(self):
        """Local-only: speak text directly through this machine's speakers.
        Used by perla.sh instead of round-tripping an audio file."""
        if self.get_source() != "local":
            self.send_json(403, {"error": "local only"})
            return
        try:
            body = json.loads(self.read_body())
        except (json.JSONDecodeError, ValueError):
            self.send_json(400, {"error": "invalid JSON"})
            return
        text = body.get("text", "").strip()
        if not text:
            self.send_json(400, {"error": "empty text"})
            return
        ok = speak_locally(text)
        self.send_json(200, {"spoken": ok})

    def handle_internal_restart(self):
        """Restart the perla-companion daemon itself. Deliberately gated on
        normal check_auth() (any valid session, local or remote) rather than
        the stricter local-only check used by system_action/screenshot —
        this is a service-level admin action reachable from the hamburger
        menu on any surface (including phone), not a machine-level action
        like locking the screen or opening an app. It is, however, always
        unconditional: the button has no "is a restart actually needed?"
        logic — clicking it restarts the service, full stop. That check
        belongs to /api/session/check instead, as a separate deliberate step.

        The actual restart is deferred a moment (see restart_self_delayed)
        so this response reaches the client before the process is killed.
        """
        restart_self_delayed()
        self.send_json(200, {"ok": True, "message": "Restarting companion service..."})

    def handle_internal_screenshot(self):
        """Local-only: capture a screenshot and return it as base64, for
        the view_screen MCP tool (perla-view-screen-mcp.py) to call. Reuses
        the exact same lock-safe capture_screenshot() used by the
        vision-phrase path, so the lock/standby check is defined in exactly
        one place regardless of which surface (the vision phrase, or the
        model calling view_screen on its own) triggers a capture."""
        if self.get_source() != "local":
            self.send_json(403, {"error": "local only"})
            return
        path, error = capture_screenshot()
        if error:
            self.send_json(200, {"error": error})
            return
        try:
            with open(path, "rb") as f:
                encoded = base64.b64encode(f.read()).decode("ascii")
        except Exception as e:
            print(f"ERROR: reading captured screenshot failed: {e}", flush=True)
            self.send_json(500, {"error": "Captured the screen but couldn't read it back."})
            return
        self.send_json(200, {"image_base64": encoded, "mime": "image/png"})

    def handle_internal_send_file(self):
        """Local-only: resolve a filename/path query to a file and stage
        it for download, backing the send_file MCP tool. All resolution
        and validation logic lives in resolve_send_file/
        stage_file_for_sending — this just proxies the HTTP shape, same
        thin pattern as handle_internal_screenshot.

        Also records the staged file against the calling tier (see
        _record_staged_file) as a schema-independent fallback: if
        call_opencode can't find a parseable result on OpenCode's own
        tool-call JSON, it can still pick up the file that was
        DEMONSTRABLY staged during this same turn via this side channel.
        `tier` is supplied by the MCP server from its own PERLA_TIER env
        var (set per-tier in the Nix config), not inferred here.
        """
        if self.get_source() != "local":
            self.send_json(403, {"error": "local only"})
            return
        try:
            body = json.loads(self.read_body())
        except (json.JSONDecodeError, ValueError):
            self.send_json(400, {"error": "invalid JSON"})
            return
        resolved = resolve_send_file(body.get("query", ""))
        if "error" in resolved:
            self.send_json(200, {"ok": False, "error": resolved["error"]})
            return
        if "candidates" in resolved:
            self.send_json(200, {
                "ok": False,
                "candidates": resolved["candidates"],
                "note": resolved["note"],
            })
            return
        file_id, filename, error = stage_file_for_sending(resolved["match"])
        if error:
            self.send_json(200, {"ok": False, "error": error})
            return
        try:
            tier = int(body.get("tier", 0))
        except (TypeError, ValueError):
            tier = 0
        if tier in (1, 2):
            _record_staged_file(tier, file_id, filename)
        self.send_json(200, {"ok": True, "id": file_id, "filename": filename})

    def handle_internal_list_files(self):
        """Local-only: list files under the default files directory (or an
        allowlisted subfolder), backing the list_files MCP tool."""
        if self.get_source() != "local":
            self.send_json(403, {"error": "local only"})
            return
        try:
            body = json.loads(self.read_body())
        except (json.JSONDecodeError, ValueError):
            self.send_json(400, {"error": "invalid JSON"})
            return
        entries, error = list_files_in(body.get("dir"))
        if error:
            self.send_json(200, {"ok": False, "error": error})
            return
        self.send_json(200, {"ok": True, "entries": entries})

    # ---- Drive (full filesystem browser rooted at $HOME: list/mkdir/
    # delete/upload/download/view/add-to-chat, with sensitive subpaths
    # hidden per _drive_exclude_roots). Gated by normal check_auth() (any
    # valid session, local or remote/phone) — same trust tier as
    # /api/quick-action and /api/internal/restart, since this is meant to
    # be usable from the phone, not local-only. ----

    def handle_drive_mkdir(self):
        try:
            body = json.loads(self.read_body())
        except (json.JSONDecodeError, ValueError):
            self.send_json(400, {"error": "invalid JSON"})
            return
        ok, detail = drive_mkdir(body.get("path", ""), body.get("name", ""))
        if not ok:
            self.send_json(200, {"ok": False, "error": detail})
            return
        self.send_json(200, {"ok": True, "path": detail})

    def handle_drive_delete(self):
        try:
            body = json.loads(self.read_body())
        except (json.JSONDecodeError, ValueError):
            self.send_json(400, {"error": "invalid JSON"})
            return
        ok, detail = drive_delete(body.get("path", ""))
        if not ok:
            self.send_json(200, {"ok": False, "error": detail})
            return
        # `detail` carries {trash_name, name, path} so the caller can offer
        # an Undo that restores the exact trash entry.
        self.send_json(200, {"ok": True, "trash": detail})

    def handle_drive_restore(self):
        try:
            body = json.loads(self.read_body())
        except (json.JSONDecodeError, ValueError):
            self.send_json(400, {"error": "invalid JSON"})
            return
        new_rel, error = drive_restore(body.get("trash_name", ""))
        if error:
            self.send_json(200, {"ok": False, "error": error})
            return
        self.send_json(200, {"ok": True, "path": new_rel})

    def handle_drive_copy(self):
        try:
            body = json.loads(self.read_body())
        except (json.JSONDecodeError, ValueError):
            self.send_json(400, {"error": "invalid JSON"})
            return
        new_rel, error = drive_copy(body.get("path", ""), body.get("dest", ""))
        if error:
            self.send_json(200, {"ok": False, "error": error})
            return
        self.send_json(200, {"ok": True, "path": new_rel})

    def handle_drive_move(self):
        try:
            body = json.loads(self.read_body())
        except (json.JSONDecodeError, ValueError):
            self.send_json(400, {"error": "invalid JSON"})
            return
        new_rel, error = drive_move(body.get("path", ""), body.get("dest", ""))
        if error:
            self.send_json(200, {"ok": False, "error": error})
            return
        self.send_json(200, {"ok": True, "path": new_rel})

    def handle_drive_upload(self):
        """Accepts one or more files as base64 data URLs in JSON (same
        transport shape the chat composer already uses for images/text
        files), rather than multipart — keeps this endpoint consistent
        with /api/text's upload shape instead of introducing a second
        encoding convention. `files`: [{"data": <data URL>, "filename"}]."""
        try:
            body = json.loads(self.read_body())
        except (json.JSONDecodeError, ValueError):
            self.send_json(400, {"error": "invalid JSON"})
            return
        parent_rel = body.get("path", "")
        files = body.get("files")
        if not isinstance(files, list) or not files:
            self.send_json(400, {"error": "no files given"})
            return

        saved, errors = [], []
        for item in files:
            if not isinstance(item, dict):
                errors.append("skipped a malformed file entry")
                continue
            filename = item.get("filename") or "upload"
            data_url = item.get("data") or ""
            m = re.match(r"^data:([^;,]*);base64,(.*)$", data_url, re.S)
            if not m:
                errors.append(f"'{filename}': must be a base64 data: URL")
                continue
            try:
                raw = base64.b64decode(m.group(2).strip(), validate=True)
            except (ValueError, TypeError):
                errors.append(f"'{filename}': not valid base64")
                continue
            saved_rel, error = drive_save_upload(parent_rel, filename, raw)
            if error:
                errors.append(f"'{filename}': {error}")
                continue
            saved.append(saved_rel)

        self.send_json(200, {"ok": len(saved) > 0, "saved": saved, "errors": errors or None})

    def handle_drive_add_to_chat(self):
        """Bridge a Drive file into the chat's existing upload pipelines
        (image attach or text/document inlining) without the person
        re-uploading it from their device. Reads the file straight off
        disk, base64-encodes it into the exact same data-URL shape the
        composer already produces, and hands it to
        decode_upload_images/decode_upload_text_files so this reuses all
        existing size limits, extension checks, and conversion logic
        rather than duplicating them."""
        try:
            body = json.loads(self.read_body())
        except (json.JSONDecodeError, ValueError):
            self.send_json(400, {"error": "invalid JSON"})
            return
        rel_path = body.get("path", "")
        message = (body.get("message") or "").strip()
        requested_tier = body.get("tier")

        abs_path, filename, error = drive_read_for_download(rel_path)
        if error:
            self.send_json(404, {"ok": False, "error": error})
            return

        ext = os.path.splitext(filename)[1].lower()
        if ext not in _drive_add_to_chat_extensions():
            self.send_json(400, {"ok": False, "error": f"'{filename}' isn't a supported type for chat"})
            return

        try:
            with open(abs_path, "rb") as f:
                raw = f.read()
        except OSError as e:
            self.send_json(500, {"ok": False, "error": f"couldn't read file: {e}"})
            return

        mime = mimetypes.guess_type(filename)[0] or "application/octet-stream"
        data_url = f"data:{mime};base64,{base64.b64encode(raw).decode('ascii')}"

        user_image_paths = None
        text_attachments = []
        if ext in (".png", ".jpg", ".jpeg"):
            user_image_paths, upload_error = decode_upload_images([data_url])
            if upload_error:
                self.send_json(400, {"ok": False, "error": upload_error})
                return
        else:
            text_attachments, _images, errors = decode_upload_text_files(
                [{"data": data_url, "filename": filename}]
            )
            if errors and not text_attachments:
                self.send_json(400, {"ok": False, "error": "; ".join(errors)})
                return

        if not message and user_image_paths:
            message = "Analyze this image."

        source = self.get_source()
        tier, tier_error = self.get_effective_tier(requested_tier)
        if tier_error:
            if user_image_paths:
                for p in user_image_paths:
                    try:
                        os.unlink(p)
                    except OSError:
                        pass
            self.send_json(403, {"ok": False, "error": tier_error})
            return

        response_text, tool_used, confirm_required, action, image_path, sent_file, question_payload = process_message(
            message, tier, source, confirm=False, user_image_paths=user_image_paths,
            text_attachments=text_attachments,
        )

        if confirm_required:
            self.send_json(200, {"ok": True, "confirm_required": True, "action": action, "text": response_text, "tier": tier})
            return

        if question_payload:
            self.send_json(200, {
                **question_payload,
                "ok": True, "tier": tier, "filename": filename,
            })
            return

        audio_url, image_url, file_payload = self._reply_media(
            response_text, image_path, sent_file, tier, source
        )

        self.send_json(200, {
            "ok": True, "text": response_text, "audio": audio_url, "tier": tier,
            "image": image_url, "file": file_payload, "filename": filename,
        })

    def handle_internal_system_action(self):
        """Local-only: run one allowlisted system action, backing the
        system_action MCP tool. Execution lives here (in the daemon's
        user-session environment) rather than in the MCP server, so the
        invocation semantics are exactly the daemon's. There is no
        keyword/phrase matching anywhere — a command runs only because the
        model called the tool with an explicit action name."""
        if self.get_source() != "local":
            self.send_json(403, {"error": "local only"})
            return
        try:
            body = json.loads(self.read_body())
        except (json.JSONDecodeError, ValueError):
            self.send_json(400, {"error": "invalid JSON"})
            return
        ok, detail = execute_system_action(body.get("action"), body.get("target"))
        self.send_json(200, {
            "ok": ok,
            "error": None if ok else detail,
            "message": detail if ok else None,
        })

    def handle_reminders_post(self):
        """Local-only: create/cancel/list reminders, backing the reminders
        MCP tool. Same local-token surface as /api/internal/screenshot. All
        reminder rows flow through _append_reminder/_cancel_reminder so the
        schema contract stays in exactly one place."""
        if self.get_source() != "local":
            self.send_json(403, {"error": "local only"})
            return
        try:
            body = json.loads(self.read_body())
        except (json.JSONDecodeError, ValueError):
            self.send_json(400, {"error": "invalid JSON"})
            return

        action = body.get("action")
        if action == "create":
            ok, detail = _append_reminder(
                body.get("text", ""), body.get("due", ""), body.get("repeat")
            )
            self.send_json(200, {
                "ok": ok,
                "id": detail if ok else None,
                "error": None if ok else detail,
            })
            return
        if action == "cancel":
            ok, detail = _cancel_reminder(body.get("id", ""))
            self.send_json(200, {
                "ok": ok,
                "id": detail if ok else None,
                "error": None if ok else detail,
            })
            return
        if action == "list":
            reminders = get_reminders()
            self.send_json(200, {"ok": True, "pending": reminders.get("pending", [])})
            return
        self.send_json(400, {"error": f"unknown action '{action}'"})

    def handle_quick_action(self):
        """Deterministic, no-LLM action dispatch backing the web UI's Quick
        Actions panel. This exists because the model was unreliable about
        actually calling its own MCP tools (view_screen especially) on
        casual phrasing — sometimes confabulating a plausible-sounding
        answer instead of looking. Rather than continuing to fight
        prompt-following for actions that don't need any judgment ("show me
        my screen" has exactly one correct behavior), this endpoint removes
        the model from the loop entirely: tap a button, run the fixed
        action, done — no chance of a hallucinated non-answer.

        Gated by the normal check_auth() this request already passed in
        do_POST (any valid session, local or remote/phone), NOT the
        stricter local-only check used by /api/internal/* — this is meant
        to be reachable from the phone's hamburger menu too, same trust
        tier as /api/internal/restart.

        `screenshot` and `list_reminders` are handled directly here since
        they aren't part of the system_action allowlist. Every other action
        name is passed straight through to execute_system_action(), so the
        allowlist, validation, and error messages stay defined in exactly
        one place (shared with the system_action MCP tool) rather than
        being duplicated here.
        """
        try:
            body = json.loads(self.read_body())
        except (json.JSONDecodeError, ValueError):
            self.send_json(400, {"error": "invalid JSON"})
            return

        action = (body.get("action") or "").strip().lower()
        target = body.get("target")
        source = self.get_source()

        if action == "screenshot":
            path, error = capture_screenshot()
            if error:
                self.send_json(200, {"ok": False, "error": error, "image": None})
                return
            image_url = f"/api/screenshot/{os.path.basename(path)}"
            log_request("[Quick Action: screenshot]", "(screenshot)", tier=0, tool_used=False, source=source)
            self.send_json(200, {"ok": True, "error": None, "image": image_url})
            return

        if action == "list_reminders":
            reminders = get_reminders()
            self.send_json(200, {"ok": True, "error": None, "reminders": reminders})
            return

        if action not in SYSTEM_ACTIONS:
            self.send_json(400, {
                "ok": False,
                "error": f"'{action}' isn't a recognized quick action.",
            })
            return

        ok, detail = execute_system_action(action, target)
        log_request(f"[Quick Action: {action}" + (f" {target}" if target else "") + "]",
                    detail, tier=0, tool_used=False, source=source)
        self.send_json(200, {
            "ok": ok,
            "error": None if ok else detail,
            "message": detail if ok else None,
        })

    def handle_scoped_command(self):
        """Runs one entry from SCOPED_COMMANDS by name, or the single
        parameterized restart_service command. Same trust tier as
        /api/quick-action (any valid session, local or remote/phone) —
        not local-only — since this is meant to be reachable from the
        phone the same way Restart PC / Shut Down already are. The
        safety property here isn't "local only", it's "no caller-supplied
        text ever reaches subprocess as anything but a validated unit
        name" — see SCOPED_COMMANDS / restart_named_service."""
        try:
            body = json.loads(self.read_body())
        except (json.JSONDecodeError, ValueError):
            self.send_json(400, {"error": "invalid JSON"})
            return

        name = (body.get("name") or "").strip()
        source = self.get_source()

        if name == "restart_service":
            target = body.get("target", "")
            ok, message = restart_named_service(target)
            log_request(f"[Scoped Command: restart_service {target}]", message,
                        tier=0, tool_used=False, source=source)
            self.send_json(200, {
                "ok": ok,
                "output": message if ok else None,
                "error": None if ok else message,
            })
            return

        if name == "status_service":
            target = body.get("target", "")
            ok, output = status_named_service(target)
            log_request(f"[Scoped Command: status_service {target}]",
                        output if ok else f"status check failed: {output}",
                        tier=0, tool_used=False, source=source)
            self.send_json(200, {
                "ok": ok,
                "output": output if ok else None,
                "error": None if ok else output,
            })
            return

        if name not in SCOPED_COMMANDS:
            self.send_json(400, {"ok": False, "error": f"'{name}' isn't a recognized scoped command."})
            return

        ok, output = run_scoped_command(name)
        log_request(f"[Scoped Command: {name}]",
                    output if ok else f"FAILED: {output}",
                    tier=0, tool_used=False, source=source)
        self.send_json(200, {
            "ok": ok,
            "output": output if ok else None,
            "error": None if ok else output,
        })

    def _parse_multipart_field(self, raw, boundary, field_name):
        """Extract a single named field's raw bytes from multipart form
        data. Returns None if the field isn't present."""
        boundary_bytes = boundary.encode()
        parts = raw.split(b"--" + boundary_bytes)
        for part in parts:
            if b"Content-Disposition" not in part:
                continue
            header_end = part.find(b"\r\n\r\n")
            if header_end == -1:
                continue
            header = part[:header_end].decode(errors="replace")
            if f'name="{field_name}"' not in header:
                continue
            body = part[header_end + 4:]
            if body.endswith(b"\r\n"):
                body = body[:-2]
            return body
        return None

    def _parse_multipart_audio(self, raw, boundary):
        return self._parse_multipart_field(raw, boundary, "audio")

    def handle_elevate(self):
        if not auth.ELEVATE_TOKEN:
            self.send_json(403, {"error": "elevation not configured"})
            return

        try:
            body = json.loads(self.read_body())
        except (json.JSONDecodeError, ValueError):
            self.send_json(400, {"error": "invalid JSON"})
            return

        token = body.get("token", "")
        if token != auth.ELEVATE_TOKEN:
            self.send_json(403, {"error": "invalid elevation token"})
            return

        auth_header = self.headers.get("Authorization", "")
        if not auth_header.startswith("Bearer "):
            self.send_json(401, {"error": "no session token"})
            return

        session_token = auth_header[7:]
        if not session_tokens.validate(session_token):
            self.send_json(401, {"error": "invalid session token"})
            return

        if session_tokens.elevate(session_token):
            self.send_json(200, {
                "tier": 2,
                "expires_in": ELEVATION_DURATION
            })
        else:
            self.send_json(500, {"error": "failed to elevate"})


# ---------------------------------------------------------------------------
# Audio / screenshot cleanup threads
# ---------------------------------------------------------------------------
def cleanup_old_files(directory, max_age_seconds, check_interval=300):
    while True:
        time.sleep(check_interval)
        now = time.time()
        try:
            for f in os.listdir(directory):
                path = os.path.join(directory, f)
                if os.path.isfile(path) and now - os.path.getmtime(path) > max_age_seconds:
                    os.unlink(path)
        except FileNotFoundError:
            pass  # directory not created yet — nothing to clean
        except Exception as e:
            print(f"ERROR: cleanup failed for {directory}: {e}", flush=True)


def daily_voice_purge():
    """Sweep user voice messages once per day, at local midnight — the same
    beat as the perla-promote memory timer, so chat/history voice bubbles live
    for a day and are never referenced after the audio is gone (history then
    falls back to the stored transcript text). Runs once on startup too, so a
    daemon that was off over midnight still converges on the next boot."""
    while True:
        today_midnight = datetime.now().replace(hour=0, minute=0, second=0, microsecond=0)
        try:
            for f in os.listdir(PERLA_VOICE_DIR):
                if not VOICE_FILE_RE.match(f):
                    continue
                path = os.path.join(PERLA_VOICE_DIR, f)
                try:
                    if datetime.fromtimestamp(os.path.getmtime(path)) < today_midnight:
                        os.unlink(path)
                except OSError:
                    pass
        except FileNotFoundError:
            pass
        except Exception as e:
            print(f"ERROR: voice purge failed: {e}", flush=True)
        # Sleep until just after the next midnight.
        now = datetime.now()
        next_midnight = (now + timedelta(days=1)).replace(hour=0, minute=0, second=30, microsecond=0)
        time.sleep(max(60, (next_midnight - now).total_seconds()))


# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------
def main():
    os.makedirs(PERLA_AUDIO_DIR, exist_ok=True)
    os.makedirs(PERLA_SCREENSHOT_DIR, exist_ok=True)
    os.makedirs(PERLA_FILES_DIR, exist_ok=True)
    # PERLA_SENT_FILES_DIR is deliberately NOT swept by cleanup_old_files
    # the way screenshots/audio are — a file Perla sent should stay
    # downloadable for as long as it appears in History (days/weeks), not
    # vanish after 15 minutes like a screenshot.
    os.makedirs(PERLA_SENT_FILES_DIR, exist_ok=True)

    if not GATE_PASSWORD:
        print("FATAL: PERLA_GATE_PASSWORD not set. Exiting.", flush=True)
        return

    threading.Thread(
        target=cleanup_old_files, args=(PERLA_AUDIO_DIR, 3600), daemon=True
    ).start()
    # Screenshots are more sensitive than TTS audio (a live picture of the
    # desktop) — kept for a shorter window, just long enough to view/replay
    # in the chat before being wiped.
    threading.Thread(
        target=cleanup_old_files, args=(PERLA_SCREENSHOT_DIR, 900), daemon=True
    ).start()
    # User voice messages: kept for the day, swept at local midnight (same
    # beat as perla-promote). Runs on boot too so late restarts converge.
    os.makedirs(PERLA_VOICE_DIR, exist_ok=True)
    threading.Thread(target=daily_voice_purge, daemon=True).start()

    # ThreadingHTTPServer, NOT HTTPServer: /api/text blocks its thread in the
    # whole OpenCode round-trip (call_opencode, up to 300s). If the model then
    # calls the view_screen MCP tool mid-message, that tool's POST to
    # /api/internal/screenshot must be served concurrently — a single-threaded
    # server would starve it behind the very message it's helping to answer,
    # and the MCP client would time out. SessionTokenStore/SessionManager are
    # already mutex-guarded, and captures write unique files, so threading is
    # safe here.
    server = ThreadingHTTPServer((HOST, PORT), CompanionHandler)
    print(f"Perla companion listening on {HOST}:{PORT}", flush=True)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        print("Shutting down.", flush=True)
        server.server_close()


if __name__ == "__main__":
    main()
