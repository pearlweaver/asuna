"""HTTP surface: the request handler every surface talks to.

asuna.sh (local hotkey/voice) and the phone (remote, over Tailscale) both
speak to CompanionHandler over HTTP. The handler parses each request and
shapes the response; the behavior behind each route lives in the domain
module that owns it (conversation, turns, drive, system, ...).
`session_tokens` is the one process-wide SessionTokenStore instance shared
by every request thread (its methods are mutex-guarded).

Imports every domain module below it. Nothing imports web except main.
"""

# pyright: reportArgumentType=false, reportCallIssue=false
# pyright: reportOptionalMemberAccess=false, reportGeneralTypeIssues=false
#
# This module is UNANNOTATED by design — it has no parameter or return
# annotations anywhere, and the repo has no type checker configured and no CI.
# An inferring checker therefore cannot see this code's one pervasive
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
# not None` narrows, and ~60 of those would be noise that `python -O` strips
# out anyway.
#
# So the four rules that ONLY fire on an unannotated Optional are muted here,
# scoped to this module, rather than papering over 61 individual sites with
# type: ignore. The alternative — annotating the whole module and teaching the
# checker the convention — is a real option and a much larger change; say the
# word and it is worth doing properly.
import base64
import json
import mimetypes
import os
import re
import tempfile
import uuid
from http.server import BaseHTTPRequestHandler
from urllib.parse import parse_qs, urlparse

from . import auth
# SESSION_TTL is a plain value (safe to bind by value). The TOKENS are
# deliberately NOT imported here -- they are rebindable, so every use site
# reads auth.LOCAL_TOKEN / auth.ELEVATE_TOKEN.
from .auth import SESSION_TTL, SessionTokenStore
from .config import (
    ELEVATION_DURATION,
    GATE_PASSWORD,
    ASUNA_AVATAR,
    ASUNA_SCREENSHOT_DIR,
    ASUNA_SENT_FILES_DIR,
    ASUNA_VOICE_DIR,
    ASUNA_VRM,
    VOICE_FILE_RE,
)
from .clips import CLIP_ID_RE, TAG_RE, ALLOWED_TAGS, clip_path, extract_reaction, resolve
from .conversation import is_memory_worthy, process_message
from .drive import (
    _drive_add_to_chat_extensions,
    drive_copy,
    drive_delete,
    drive_list,
    drive_mkdir,
    drive_move,
    drive_read_for_download,
    drive_read_for_view,
    drive_restore,
    drive_save_upload,
)
from .history import (
    get_history_for_day,
    list_history_days,
    log_memory_mismatch,
    log_request,
)
from .reminders import (
    _append_reminder,
    _cancel_reminder,
    _edit_reminder,
    get_reminders,
)
from .speech import transcribe_audio
from .sessions import session_mgr
from .settings import (
    KEYS as SETTINGS_KEYS,
    WHISPER_MODELS,
    defaults as settings_defaults,
    runtime_settings,
)
from .system import (
    SCOPED_COMMANDS,
    SYSTEM_ACTIONS,
    capture_screenshot,
    execute_system_action,
    restart_named_service,
    restart_self_delayed,
    run_scoped_command,
    status_named_service,
)
from .transfer import (
    _record_staged_file,
    list_files_in,
    resolve_send_file,
    stage_file_for_sending,
)
from .turns import (
    _begin_turn,
    _clear_turn,
    _get_turn,
    _interrupt_turn,
    _permission_payload,
    _resolve_permission,
    _resolve_question,
    _wait_for_turn_outcome,
    _wait_session_idle,
)
from .uploads import (
    MAX_IMAGES_PER_MESSAGE,
    decode_upload_images,
    decode_upload_text_files,
)

# The one process-wide store instance shared by the HTTP handler.
session_tokens = SessionTokenStore()

# Where nix/asuna.nix deploys the avatar page (index.html, avatar.js,
# avatar.css) and, by default, the VRM. Only the fixed basenames below are
# ever joined to it - nothing from the request path reaches the filesystem.
AVATAR_PAGE_DIR = os.path.expanduser("~/.config/asuna/avatar")


def _clip_url(clip_id):
    """The reply's voice clip URL, or None.

    A reaction is optional by design: an unknown tag, a missing clip file or a
    reply with no tag at all just means this reply is text only. Never raises.

    Clip reactions can also be switched off at runtime (the app's settings
    overlay): the marker was already stripped from the text, only the
    playback is dropped. An explicitly requested clip
    (GET /api/clip/tag/<tag>) does not go through here and is never gated -
    the user asked for that one.
    """
    if clip_id is None:
        return None
    if not runtime_settings.get("clip_reactions"):
        return None
    return f"/api/clip/{clip_id}"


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

    def send_file(self, path, content_type, cache_control=None):
        try:
            with open(path, "rb") as f:
                data = f.read()
        except PermissionError:
            self.send_error(403)
            return
        except OSError:
            # FileNotFoundError, IsADirectoryError, a path that is not
            # readable - none of them is a server fault, and none of them
            # should escape as an uncaught 500.
            self.send_error(404)
            return
        self.send_response(200)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(data)))
        if cache_control:
            self.send_header("Cache-Control", cache_control)
        self.end_headers()
        self.wfile.write(data)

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
        """Local (asuna.sh, using LOCAL_TOKEN) vs remote (phone, gated
        session token) — used only for logging/labelling, not permissions."""
        auth_header = self.headers.get("Authorization", "")
        if auth_header.startswith("Bearer ") and auth_header[7:] == auth.LOCAL_TOKEN:
            return "local"
        return "remote"

    def get_effective_tier(self, requested_tier=None):
        """Local callers (asuna.sh) may explicitly request a tier — trusted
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
            if os.path.exists(ASUNA_AVATAR):
                ext = os.path.splitext(ASUNA_AVATAR)[1].lower()
                content_type = {
                    ".jpg": "image/jpeg", ".jpeg": "image/jpeg",
                    ".png": "image/png", ".webp": "image/webp",
                    ".gif": "image/gif",
                }.get(ext, "application/octet-stream")
                self.send_file(ASUNA_AVATAR, content_type)
            else:
                self.send_error(404)
            return

        # --- the avatar page (public shell) and its VRM (private) ----------
        # The page, bundle and styles are public: they are code with no
        # private data, and the page fetches the model and clips with the
        # bearer token its host injects. The VRM itself is the user's model
        # and needs a token, like every other private route.
        if path == "/call":
            self.send_file(os.path.join(AVATAR_PAGE_DIR, "index.html"), "text/html")
            return

        if path == "/call/avatar.js":
            self.send_file(os.path.join(AVATAR_PAGE_DIR, "avatar.js"), "application/javascript")
            return

        if path == "/call/avatar.css":
            # text/css, not application/css: browsers refuse a stylesheet in
            # standards mode unless the MIME type is text/css.
            self.send_file(os.path.join(AVATAR_PAGE_DIR, "avatar.css"), "text/css")
            return

        if path == "/api/avatar/vrm":
            if not self.check_auth():
                return
            # no-cache, not no-store: the model is big and may be re-fetched
            # after a re-deploy, so let it be revalidated rather than cached
            # blind. Single user, so the simplest header is enough.
            self.send_file(ASUNA_VRM, "model/gltf-binary", "no-cache")
            return

        if path.startswith("/api/voice/"):
            if not self.check_auth():
                return
            filename = os.path.basename(path)
            if not VOICE_FILE_RE.match(filename):
                self.send_error(400)
                return
            self.send_file(os.path.join(ASUNA_VOICE_DIR, filename), "audio/webm")
            return

        if path == "/manifest.webmanifest":
            # PWA metadata for install-to-home-screen. Unauthenticated (same
            # trust tier as /api/avatar) — it just names the palette and the
            # avatar icon; no session data. Reuses asuna.jpg as the icon so
            # no extra assets need to ship.
            ext = ""
            if os.path.exists(ASUNA_AVATAR):
                ext = os.path.splitext(ASUNA_AVATAR)[1].lower()
            icon_type = {
                ".png": "image/png", ".jpg": "image/jpeg", ".jpeg": "image/jpeg",
                ".webp": "image/webp", ".gif": "image/gif",
            }.get(ext, "image/png")
            manifest = {
                "name": "Asuna",
                "short_name": "Asuna",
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

        if path.startswith("/api/clip/"):
            # Asuna's authentic voice line for one reply, or for one call
            # lifecycle event (/api/clip/tag/<tag>). Private: the clips are
            # part of her voice, and the id/tag is validated before anything
            # touches the filesystem (clip_path only ever joins a filename
            # from the committed index; resolve only looks up allowlisted
            # tags).
            if not self.check_auth():
                return
            rest = path[len("/api/clip/"):]
            if rest.startswith("tag/"):
                tag = rest[len("tag/"):]
                if not TAG_RE.fullmatch(tag):
                    self.send_error(404)
                    return
                clip = resolve(tag)
                if clip is None:
                    self.send_error(404)
                    return
                self.send_file(clip, "audio/wav")
                return
            if not CLIP_ID_RE.fullmatch(rest):
                self.send_error(400)
                return
            clip = clip_path(rest)
            if clip is None:
                self.send_error(404)
                return
            self.send_file(clip, "audio/wav")
            return

        if path.startswith("/api/screenshot/"):
            if not self.check_auth():
                return
            filename = os.path.basename(path)
            if not re.match(r'^[0-9a-f-]+\.png$', filename):
                self.send_error(400)
                return
            screenshot_path = os.path.join(ASUNA_SCREENSHOT_DIR, filename)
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
            file_path = os.path.join(ASUNA_SENT_FILES_DIR, file_id, os.path.basename(filename))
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

        if path == "/api/settings":
            # The runtime settings overlay (the app's settings screen). The
            # Nix env values are the defaults; POST below changes only what
            # the user picked. Reading also lists the OpenCode models and
            # their effort variants, so the pickers are always live data.
            if not self.check_auth():
                return
            self.send_json(200, self._settings_payload())
            return

        if path == "/api/reactions":
            # The reaction vocabulary the model may use and the call's
            # Reactions menu lists. Private like the clips themselves; the
            # tags are the daemon's own ALLOWED_TAGS, never a client copy.
            if not self.check_auth():
                return
            self.send_json(200, {"tags": list(ALLOWED_TAGS)})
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
                os.path.expanduser("~/.config/asuna"),
                "asuna-companion.html"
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

        if path == "/api/settings":
            self.handle_settings_update()
            return

        self.send_error(404)

    def _settings_payload(self):
        """The settings screen's whole answer: current values, the Nix
        defaults behind them, the whisper models and the OpenCode catalog."""
        return {
            "settings": runtime_settings.snapshot(),
            "defaults": settings_defaults(),
            "whisper_models": list(WHISPER_MODELS),
            "models": session_mgr.model_catalog(),
        }

    def handle_settings_update(self):
        """Changes one or more runtime settings (POST /api/settings).

        The Nix env values stay the defaults; only what the user changed is
        persisted in the overlay file. Unknown keys, bad values and an effort
        that is not a variant of the selected model are 400s.
        """
        try:
            body = json.loads(self.read_body())
        except (json.JSONDecodeError, ValueError):
            self.send_json(400, {"error": "invalid JSON"})
            return
        patch = body
        if isinstance(body, dict) and isinstance(body.get("settings"), dict):
            patch = body["settings"]
        if not isinstance(patch, dict):
            self.send_json(400, {"error": "settings must be an object"})
            return
        patch = {key: patch[key] for key in SETTINGS_KEYS if key in patch}
        if not patch:
            self.send_json(400, {"error": "no known settings given"})
            return
        # Cross-validate the effort against the model it will run on: the
        # model list is the server's own answer, so an unknown variant is
        # caught here instead of failing silently on the next turn. Skipped
        # when no server is up to ask (the catalog is empty) - the setting is
        # then stored and applied best-effort.
        model_ref = patch.get("opencode_model", runtime_settings.get("opencode_model"))
        effort = patch.get("opencode_effort", runtime_settings.get("opencode_effort"))
        if effort:
            catalog = session_mgr.model_catalog()
            entry = next(
                (m for m in catalog
                 if f"{m['providerID']}/{m['id']}" == model_ref),
                None,
            )
            if entry is not None and effort not in entry["variants"]:
                self.send_json(400, {
                    "error": f"{effort} is not an effort of {model_ref}",
                })
                return
        values, error = runtime_settings.update(patch)
        if error:
            self.send_json(400, {"error": error})
            return
        self.send_json(200, self._settings_payload())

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

    def _reply_media(self, image_path, sent_file):
        """Shared shaping of a final assistant reply into the media URLs the
        web UI expects: the (optional) screenshot to re-serve and the
        staged-file download payload. The voice is not media here - it is the
        clip URL the reply carries (see _clip_url).
        """
        image_url = f"/api/screenshot/{os.path.basename(image_path)}" if image_path else None
        file_payload = (
            {"url": f"/api/files/{sent_file['id']}/{sent_file['filename']}", "filename": sent_file["filename"]}
            if sent_file else None
        )
        return image_url, file_payload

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
            # Logged with the marker (see process_message) so a stopped turn
            # is still one entry in the vault, then returned as a plain reply.
            log_request(turn.message or "", response_text, tier, False,
                        source=source, voice_filename=turn.voice_filename,
                        call_id=turn.call_id, interrupted=True)
            _clear_turn(tier, turn)
            self.send_json(200, {"text": response_text, "tier": tier,
                                 "clip": None, "interrupted": True})
            return

        if not response_text.strip() and reply == "reject":
            # The turn is over and the model had nothing to say after the
            # refusal (the reject message usually gets it talking, but a
            # truncated/aborted turn can still land empty). "You rejected
            # that" beats a bare "(no response)" — the user gets told what
            # happened instead of staring at a placeholder.
            response_text = "You rejected that, so I didn't do it."

        # The trailing reaction marker is voice control, not reply text. This
        # reply resolved outside process_message, so strip it here too - the
        # vault log and the payload both get the clean line - and keep the
        # clip id for the payload.
        response_text, clip_id = extract_reaction(response_text)

        message = turn.message or ""
        log_request(message, response_text, tier, tool_used, source=source,
                     sent_file=sent_file_ref, voice_filename=turn.voice_filename,
                     call_id=turn.call_id)
        if is_memory_worthy(message) and not obsidian_write:
            log_memory_mismatch(message, response_text, tier, source=source)
            print("WARNING: memory-worthy input with no Obsidian write detected", flush=True)

        display_image_path = None
        if view_screen_used and not turn.has_user_images:
            display_image_path, capture_error = capture_screenshot()
            if capture_error:
                print(f"WARNING: view_screen display capture failed: {capture_error}", flush=True)

        image_url, file_payload = self._reply_media(display_image_path, sent_file_ref)
        self.send_json(200, {
            "text": response_text,
            "tier": tier,
            "image": image_url,
            "clip": _clip_url(clip_id),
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

        # Keep the form (the answer scheme) before the question is cleared
        # below: _resolve_question maps the app's answers through its fields.
        form = (turn.question or {}).get("form") or {}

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
        if not _resolve_question(turn, request_id, answers, dismiss=dismiss, form=form):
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
            # The turn was stopped while we waited on it. INTERRUPTED_REPLY is
            # synthetic, so it skips memory/display-capture - but the turn
            # still happened, so it is logged with the [interrupted] marker
            # (same as process_message does) and returned as a plain reply.
            log_request(turn.message or "", response_text, tier, False,
                        source=source, voice_filename=turn.voice_filename,
                        call_id=turn.call_id, interrupted=True)
            _clear_turn(tier, turn)
            self.send_json(200, {"text": response_text, "tier": tier,
                                 "clip": None, "interrupted": True})
            return

        # The reply to the original message finally landed — log it exactly as
        # process_message would have if there'd been no question in between.
        # Same reaction strip as the permission path: this reply resolved
        # outside process_message.
        response_text, clip_id = extract_reaction(response_text)
        message = turn.message or ""
        log_request(message, response_text, tier, tool_used, source=source,
                     sent_file=sent_file_ref, voice_filename=turn.voice_filename,
                     call_id=turn.call_id)
        if is_memory_worthy(message) and not obsidian_write:
            log_memory_mismatch(message, response_text, tier, source=source)
            print("WARNING: memory-worthy input with no Obsidian write detected", flush=True)

        display_image_path = None
        if view_screen_used and not turn.has_user_images:
            display_image_path, capture_error = capture_screenshot()
            if capture_error:
                print(f"WARNING: view_screen display capture failed: {capture_error}", flush=True)

        image_url, file_payload = self._reply_media(display_image_path, sent_file_ref)

        _clear_turn(tier, turn)

        self.send_json(200, {
            "text": response_text, "clip": _clip_url(clip_id), "tier": tier,
            "image": image_url, "file": file_payload, "question_required": False,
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
                    os.makedirs(ASUNA_SCREENSHOT_DIR, exist_ok=True)
                    page_path = os.path.join(
                        ASUNA_SCREENSHOT_DIR,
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
        requested_tier = body.get("tier")  # local callers (asuna.sh) may pass this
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

        response_text, tool_used, confirm_required, action, image_path, sent_file, question_payload, clip_id = process_message(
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

        image_url, file_payload = self._reply_media(image_path, sent_file)

        self.send_json(200, {
            "text": response_text, "clip": _clip_url(clip_id), "tier": tier,
            "image": image_url, "file": file_payload,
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

        # Optional call id shared by every turn of one hands-free call. It is
        # written verbatim into the vault markdown, so it is allowlisted, not
        # escaped: a newline or arbitrary text must never get through. Invalid
        # or absent is simply "no call id".
        call_id_field = self._parse_multipart_field(raw, boundary, "call_id")
        call_id = None
        if call_id_field:
            candidate = call_id_field.decode("utf-8", "replace")
            if re.fullmatch(r"[A-Za-z0-9-]{4,64}", candidate):
                call_id = candidate

        tmp = tempfile.NamedTemporaryFile(suffix=".webm", delete=False)
        tmp.write(audio_data)
        tmp.close()

        # Preserve the user's voice message so it can be replayed in chat for
        # up to a day. Lives in ASUNA_VOICE_DIR (swept at midnight) so the
        # bubble survives until then. If we can't
        # store it, the turn still proceeds — the UI just renders text.
        voice_filename = None
        try:
            os.makedirs(ASUNA_VOICE_DIR, exist_ok=True)
            ext = os.path.splitext(tmp.name)[1].lower() or ".webm"
            if ext not in (".webm", ".m4a", ".mp3", ".wav", ".oga", ".ogg"):
                ext = ".webm"
            voice_name = f"{uuid.uuid4()}{ext}"
            voice_path = os.path.join(ASUNA_VOICE_DIR, voice_name)
            with open(voice_path, "wb") as vf:
                vf.write(audio_data)
            voice_filename = voice_name
        except OSError:
            print("WARNING: could not store voice message", flush=True)

        try:
            transcript = transcribe_audio(tmp.name)
        finally:
            os.unlink(tmp.name)

        source = self.get_source()
        tier, tier_error = self.get_effective_tier(requested_tier)

        if not transcript:
            # A blank turn is not a turn: drop the stored clip and answer with
            # nothing to run, say or log. Silence is not a failed request, so
            # this is a 200 with `blank: true` rather than the old
            # "I couldn't understand the audio" reply, which spent a model
            # turn and put a fake exchange in the chat and the vault.
            if voice_filename:
                try:
                    os.unlink(os.path.join(ASUNA_VOICE_DIR, voice_filename))
                except OSError:
                    pass
            if tier_error:
                self.send_json(403, {"error": tier_error, "transcript": ""})
                return
            self.send_json(200, {
                "transcript": "",
                "text": None,
                "clip": None,
                "voice": None,
                "tier": tier,
                "blank": True,
            })
            return

        if tier_error:
            self.send_json(403, {"error": tier_error, "transcript": transcript})
            return

        response_text, tool_used, confirm_required, action, image_path, sent_file, question_payload, clip_id = process_message(
            transcript, tier, source, confirm=False, voice_filename=voice_filename,
            call_id=call_id,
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

        image_url, file_payload = self._reply_media(image_path, sent_file)

        self.send_json(200, {
            "transcript": transcript,
            "text": response_text,
            "clip": _clip_url(clip_id),
            "voice": f"/api/voice/{voice_filename}" if voice_filename else None,
            "confirm_required": confirm_required,
            "action": action,
            "tier": tier,
            "image": image_url,
            "file": file_payload,
        })

    def handle_transcribe(self):
        """Local-only: transcribe an audio file and return just the text.

        asuna.sh needs this to turn a spoken ANSWER to a question or
        permission prompt into text without spending a whole model turn on
        it — /api/voice would transcribe and then run the model, which is
        exactly what we're trying to avoid mid-prompt.

        Local-only like the internal endpoints: it ingests raw microphone
        audio, so it is not exposed to remote (phone) callers.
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
            # transcribe_audio() already strips whisper's segment timestamps
            # and BLANK_AUDIO markers and collapses whitespace (clean_transcript),
            # so this endpoint's answer is the same cleaned text /api/voice
            # gets - the markers live in exactly one place now.
            text = transcribe_audio(tmp.name) or ""
            self.send_json(200, {"text": text})
        except Exception as e:
            print(f"ERROR: transcription failed: {e}", flush=True)
            self.send_json(500, {"error": "transcription failed"})
        finally:
            try:
                os.unlink(tmp.name)
            except OSError:
                pass

    def handle_internal_restart(self):
        """Restart the asuna-companion daemon itself. Deliberately gated on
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
        the view_screen MCP tool (asuna-view-screen-mcp.py) to call. Reuses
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
        `tier` is supplied by the MCP server from its own ASUNA_TIER env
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

        response_text, tool_used, confirm_required, action, image_path, sent_file, question_payload, clip_id = process_message(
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

        image_url, file_payload = self._reply_media(image_path, sent_file)

        self.send_json(200, {
            "ok": True, "text": response_text, "clip": _clip_url(clip_id), "tier": tier,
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
        """Create/edit/cancel/list reminders for any authenticated caller
        (the local MCP tool and the phone's reminders screen alike). The
        daemon stays the only writer to Reminders.md: every row flows through
        _append_reminder/_edit_reminder/_cancel_reminder, so the schema
        contract stays in exactly one place."""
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
        if action == "edit":
            ok, detail = _edit_reminder(
                body.get("id", ""),
                text=body.get("text"),
                due=body.get("due"),
                repeat=body.get("repeat"),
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
            header_end = part.find(b"\r\n\r\n")
            if header_end == -1:
                continue
            header = part[:header_end].decode(errors="replace")
            # Header FIELD NAMES are case-insensitive (RFC 7230 for HTTP,
            # RFC 7578 for multipart): browsers and curl write
            # `Content-Disposition`, Dio (the Flutter app) writes
            # `content-disposition`. Compare the header name lowercased, but
            # keep the field name itself case-sensitive.
            if "content-disposition" not in header.lower():
                continue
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
