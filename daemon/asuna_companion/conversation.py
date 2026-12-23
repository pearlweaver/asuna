"""Conversation orchestration: the single message entrypoint and the small
intent predicates it consults.

`process_message` is where every surface (local hotkey/voice, phone) funnels
in: it folds text-attachment bodies into the prompt, routes screen-vision
requests, gates destructive Tier 2 actions behind confirmation, runs the
OpenCode turn and logs the reply.

Imports config and the modules process_message calls into. sessions is an R4
downward edge -- the per-tier session comes from the shared `session_mgr`
singleton that sessions.py owns. speech and reminders are in the plan's
import list but nothing here uses them, so they are not imported.
"""
import re

from .clips import extract_reaction
from .config import SERVER_PORT_T1, SERVER_PORT_T2
from .history import log_memory_mismatch, log_request
from .sessions import session_mgr
from .system import capture_screenshot
from .turns import _delete_paths, _permission_payload, run_opencode_turn
from .uploads import attachment_manifest_line, format_text_attachments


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
                     text_attachments=None, voice_filename=None, call_id=None):
    """The single entrypoint every surface funnels through: OpenCode, then
    logging. Returns (response_text, tool_used, confirm_required,
    confirm_action, image_path, sent_file_ref) plus a 7th element: None for a
    normal reply, or a {"question_required": True, "request_id": ...,
    "questions": [...]} payload when the model paused for input, plus an 8th:
    the clip id of the trailing [[reaction:tag]] the model chose (already
    stripped from response_text), or None. image_path is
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

    `call_id` (optional, already validated by the caller) tags this turn as
    part of one hands-free call in the vault log; it is carried on the turn
    too, so a reply that resolves later via /api/question logs it as well.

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
                log_request(message, capture_error, tier, False, source=source,
                            call_id=call_id)
                _delete_paths(user_image_paths)
                return capture_error, False, False, None, None, None, None, None

    attach_paths = user_image_paths if user_image_paths else ([vision_image_path] if vision_image_path else None)

    if tier == 2 and is_destructive(message) and not confirm:
        _delete_paths(user_image_paths)
        return (
            "About to execute a potentially destructive action. Confirm?",
            False, True, message, None, None, None, None
        )

    sid = session_mgr.get_session(tier)
    if not sid:
        _delete_paths(user_image_paths)
        return "OpenCode server unavailable.", False, False, None, None, None, None, None

    if attach_paths and session_mgr.session_accepts_images(tier, sid) is False:
        # The session's model has no image input. Handing the file part over
        # anyway only comes back as an opaque provider error, so say what is
        # actually wrong. Only a definite False blocks: an unknown answer
        # (lookup failed) must not reject an image the model could have seen.
        _delete_paths(
            list(user_image_paths or [])
            + ([vision_image_path] if vision_image_path else [])
        )
        reply = (
            "This model can't see images. Switch to a vision-capable model, "
            "or send the content as text."
        )
        log_request(log_message, reply, tier, False, source=source, call_id=call_id)
        return reply, False, False, None, None, None, None, None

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
        turn.call_id = call_id
        turn.has_user_images = bool(user_image_paths)

    if outcome["kind"] == "permission":
        # OpenCode is blocked on a permission prompt (e.g. a tool touching a
        # path outside the session's working directory). Headless `serve` has
        # no UI to answer it, so without this the tool stays parked until the
        # 900s timeout. Surface it as a card; /api/permission answers it and
        # the same turn then continues on to its final reply.
        return (
            None, False, False, None, None, None,
            _permission_payload(outcome["permission"], tier), None,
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
             "questions": outcome["questions"]}, None,
        )

    response_text, tool_used, obsidian_write, view_screen_used, sent_file_ref = outcome["reply"]

    if outcome.get("interrupted"):
        # The turn was stopped (by the Stop button, by hanging up, or
        # superseded by a newer message) before the model produced a reply.
        # INTERRUPTED_REPLY is synthetic, not the model speaking, so it is
        # never written to memory or treated as a real response - but the
        # turn DID happen, so it stays in the vault with the [interrupted]
        # marker rather than vanishing from the log.
        log_request(log_message, response_text, tier, False, source=source,
                    voice_filename=voice_filename, call_id=call_id,
                    interrupted=True)
        return response_text, False, False, None, None, None, None, None

    # The trailing [[reaction:tag]] is a voice control marker, not part of the
    # reply: strip it BEFORE it is logged or returned, and hand the clip id to
    # the caller so its payload can point at /api/clip/<id>. An unknown tag is
    # stripped too, with no clip - a tag never fails the turn.
    response_text, clip_id = extract_reaction(response_text)

    log_request(log_message, response_text, tier, tool_used, source=source,
                 sent_file=sent_file_ref, voice_filename=voice_filename,
                 call_id=call_id)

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
    return response_text, tool_used, False, None, display_image_path, sent_file_ref, None, clip_id
