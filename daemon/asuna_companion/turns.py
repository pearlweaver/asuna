"""Turn engine: the per-tier turn registry and everything that drives one
prompt turn to completion.

A turn runs as a background worker; while it runs, the waiting handler polls
OpenCode for a question or a permission request and surfaces it to the client,
with an auto-dismiss timer on each so a headless session can never stay stuck
on an unanswered prompt. Also here: interrupt handling and the parser that
turns a completed assistant message into the daemon's 5-tuple reply.

Imports config and uploads (per the plan); transfer is an R4 downward edge --
the reply parser's send_file fallback reads the last-staged record that
transfer.py owns.
"""
import json
import os
import subprocess
import threading
import time

from .config import OPENCODE_AUTH
from .transfer import _pop_recently_staged_file
from .uploads import build_opencode_body


# ---------------------------------------------------------------------------
# Interactive questions.
#
# OpenCode's models occasionally decide to ask the user a multiple-choice /
# confirmation question via their built-in `question` tool. That tool BLOCKS
# the session's message loop until someone answers, and a session answered
# against an unanswered question stays "busy" forever — every later message
# queued behind it, so asuna turned those into a 5-minute hang then
# "OpenCode server error". This machinery makes the question flow over HTTP
# so the phone can answer it:
#
#   1. A message turn runs as a background thread; while it runs, the daemon
#      polls GET /question to detect any question the model asks.
#   2. When a question appears it's returned to the phone as
#      {"question_required": true, "request_id": "que_...", "questions": [...]}
#      and the turn keeps running (the model is blocked waiting on it).
#   3. The phone answers via POST /api/question; the daemon forwards the
#      reply (or reject) to the OpenCode question endpoint, then keeps
#      waiting on the same turn for the model's final reply (or another
#      question), so one user turn can span several question round-trips.
#   4. If nobody answers within AUTO_DISMISS_SECONDS the question is
#      auto-rejected so the session un-sticks instead of staying busy.
#
# One turn is active per tier at a time. A message that arrives while the
# previous turn is still running simply waits its turn (it never posts into
# a busy session, which would just block silently).
# ---------------------------------------------------------------------------
QUESTION_POLL_SECONDS = 1.0
IDLE_WAIT_SECONDS = 2.0
IDLE_WAIT_TIMEOUT = 120
# How long a single message turn may run before the daemon gives up on it
# (guarding against a genuinely stuck turn tying up the whole tier — a busy
# session silently queues everything on that tier). Asuna tasks legitimately
# run longer than the old flat 5 minutes, so this is configurable via
# ASUNA_TURN_TIMEOUT (seconds) — default 15 minutes.
TURN_TIMEOUT_SECONDS = int(os.environ.get("ASUNA_TURN_TIMEOUT", "900"))
# Unanswered questions are auto-rejected after this long so the session
# un-sticks. Kept strictly BELOW TURN_TIMEOUT_SECONDS with a safety margin:
# an unanswered question should end its turn via the graceful auto-dismiss,
# not by tripping the turn timeout into a "request timed out" error.
AUTO_DISMISS_SECONDS = min(600, max(60, TURN_TIMEOUT_SECONDS - 120))
# An unanswered PERMISSION is auto-rejected on a much shorter clock than an
# unanswered question, and deliberately so.
#
# Questions are meant to be answered, so AUTO_DISMISS_SECONDS can be generous.
# A permission is a tool call that is blocked mid-turn: until it is resolved
# the model is parked, and in headless serve mode there may be no UI to prompt
# in at all. Left alone, the turn then sits until TURN_TIMEOUT_SECONDS and the
# user gets a timeout instead of an answer. That is exactly the failure the
# old top-level `bash = "deny"` was introduced to avoid (see asuna.nix).
#
# `ask` cannot simply replace `deny`, because the Zen free tier rejects any
# request whose tool list omits `bash` or `read` -- denying a tool removes it
# from the list, so a denied `bash` makes every Tier 1 turn a candidate for a
# 403 FreeTierError ("OpenCode's free tier can only be used from within
# OpenCode", a message that says nothing about permissions). Keeping the tool
# present with `ask` satisfies the gate while still requiring approval, and
# this timer is what keeps `ask` from becoming a hang.
#
# Short enough that a refused tool call surfaces to the model in seconds,
# the same "report the boundary fast" property `deny` gave us; long enough
# that someone watching the web companion can still click Approve.
PERMISSION_TIMEOUT_SECONDS = int(os.environ.get("ASUNA_PERMISSION_TIMEOUT", "90"))

_turns = {}
_turns_lock = threading.Lock()


class _Turn:
    def __init__(self, tier, sid, port, body):
        self.tier = tier
        self.sid = sid
        self.port = port
        self.body = body
        self.began = False
        self.finished = False
        self.result = None          # the parsed (response_text, tool_used,
                                    # obsidian_write, view_screen_used,
                                    # sent_file_ref) tuple
        self.question = None  # type: dict | None
        self.permission = None  # type: dict | None
        self.answered_request_ids = set()
        self.dismiss_timer = None
        # Separate slot from dismiss_timer on purpose: a turn can be parked on
        # a question and later on a permission, and reusing one slot would let
        # the question's still-pending timer suppress the permission's.
        self.permission_timer = None
        self.cleanup_paths = None   # deferred temp uploads (stale-question case)
        # Message-turn metadata needed to finalize logging on the /api/question
        # path, where the final reply arrives on a later HTTP request than the
        # message that triggered it.
        self.message = None     # type: str | None
        self.tier = tier
        self.source = None      # type: str | None
        self.voice_filename = None  # type: str | None
        self.call_id = None     # type: str | None
        self.has_user_images = False
        self.interrupted = False
        self.cond = threading.Condition()


def _worker_run_turn(turn):
    """Posts ONE prompt turn and drives it to completion in the background,
    recording the parsed outcome on the turn. Question events are not consumed
    here — the waiting handler discovers them by polling GET /api/form.

    OpenCode v2 turned the message POST async: POST /api/session/{sid}/prompt
    returns immediately with the user's own inbox entry, and the turn is done
    when a `type:"idle"` message entry (with a succeeded/failed outcome)
    appears at the head of GET /api/session/{sid}/message. That entry, and the
    newest assistant message in the same listing, are the reply."""
    try:
        with turn.cond:
            if turn.interrupted:
                turn.result = (INTERRUPTED_REPLY, False, False, False, None)
        if not turn.interrupted:
            # Note the short -m: the prompt endpoint answers instantly with the
            # inbox entry; the (long) waiting happens in the polling loop below.
            result = subprocess.run(
                ["curl", "-sf", "--connect-timeout", "5", "-m", "30", *OPENCODE_AUTH,
                 "-X", "POST", f"http://127.0.0.1:{turn.port}/api/session/{turn.sid}/prompt",
                 "-H", "Content-Type: application/json",
                 "-d", "@-"],
                input=turn.body, capture_output=True, text=True, timeout=45
            )
            if result.returncode != 0:
                turn.result = ("OpenCode server error — try again.", False, False, False, None)
            else:
                with turn.cond:
                    interrupted = turn.interrupted
                if interrupted:
                    turn.result = (INTERRUPTED_REPLY, False, False, False, None)
                else:
                    user_msg = json.loads(result.stdout).get("data", {})
                    turn.result = _await_turn_reply(turn, user_msg)
    except subprocess.TimeoutExpired:
        turn.result = ("Request timed out — the AI took too long to respond.", False, False, False, None)
    except Exception as e:
        print(f"ERROR: message turn failed: {e}", flush=True)
        if turn.result is None:
            turn.result = ("Failed to reach Asuna's brain.", False, False, False, None)
    _finalize_turn(turn)
    with turn.cond:
        turn.finished = True
        turn.cond.notify_all()


def _fetch_messages_once(turn):
    result = subprocess.run(
        ["curl", "-sf", "--connect-timeout", "3", "-m", "10", *OPENCODE_AUTH,
         f"http://127.0.0.1:{turn.port}/api/session/{turn.sid}/message"],
        capture_output=True, text=True, timeout=15
    )
    if result.returncode != 0:
        return None
    data = json.loads(result.stdout)
    items = data.get("data") if isinstance(data, dict) and isinstance(data.get("data"), list) else data
    return items if isinstance(items, list) else []


def _await_turn_reply(turn, user_msg):
    """Polls the session's message list until the turn started by user_msg
    runs down (an idle entry), then parses the assistant reply that follows
    it. Honors turn.interrupted each poll; the hard cap is the turn timeout.

    Attribution is by list order, not wall clock: the list is newest-first,
    so everything ahead of our own user message is newer than this turn. An
    idle with outcome "interrupted" belongs to a run WE aborted — the turn
    object already reports that via turn.interrupted before polling — so it
    is never this turn's end. Matching one (same-second wall clock) made a
    superseding message report "Stopped." while its own run was still going."""
    user_created = user_msg.get("time", {}).get("created") or 0
    user_id = user_msg.get("id")
    deadline = time.time() + TURN_TIMEOUT_SECONDS
    while time.time() < deadline:
        with turn.cond:
            interrupted = turn.interrupted
        if interrupted:
            _abort_session(turn)
            return (INTERRUPTED_REPLY, False, False, False, None)
        try:
            items = _fetch_messages_once(turn)
        except Exception as e:
            print(f"WARNING: message poll failed: {e}", flush=True)
            items = None
        if items:
            idx = next((i for i, m in enumerate(items)
                        if isinstance(m, dict) and m.get("id") == user_id), None)
            if idx is not None:
                newer = items[:idx]
            else:
                # Our posted entry isn't listed yet: fall back to the old
                # same-second window, which can't attribute by position.
                newer = [m for m in items if isinstance(m, dict)
                         and (m.get("time", {}).get("created") or 0) >= user_created - 500]
            superseded = any(isinstance(m, dict) and m.get("type") == "user"
                             and m.get("id") != user_id for m in newer)
            idle = next((m for m in newer if isinstance(m, dict) and m.get("type") == "idle"
                         and m.get("outcome") != "interrupted" and not superseded), None)
            if idle:
                # With a newer user message in play this turn's own idle is
                # unknowable, so keep polling until our supersession resolves.
                assistant = next((m for m in newer if isinstance(m, dict)
                                  and m.get("type") == "assistant"), None)  # newest first
                if assistant is None:
                    return ("(no response)", False, False, False, None)
                return _parse_message_response(assistant, turn.tier)
        time.sleep(1.0)
    return ("Request timed out — the AI took too long to respond.", False, False, False, None)


def _finalize_turn(turn):
    """Removes temp files deferred because the message turn was delayed
    (stale-question recovery) — safe to call once the turn object is done."""
    if turn.cleanup_paths:
        for p in turn.cleanup_paths:
            try:
                os.unlink(p)
            except OSError:
                pass
        turn.cleanup_paths = None


def _get_turn(tier):
    with _turns_lock:
        return _turns.get(tier)


def _clear_turn(tier, turn):
    _finalize_turn(turn)
    with _turns_lock:
        if _turns.get(tier) is turn:
            _turns.pop(tier, None)


def _delete_paths(paths):
    if not paths:
        return
    for p in paths:
        try:
            os.unlink(p)
        except OSError:
            pass


def _poll_pending_question(turn):
    """Returns {"request_id":..., "questions":[...], "form": <raw>} for THIS
    session's first pending question, or None. OpenCode v2 turned the old
    /question tool endpoints into forms: the model's question tool creates a
    form whose fields ARE the questions (key/title/options/custom), answered
    per field key via the form reply endpoint."""
    try:
        result = subprocess.run(
            ["curl", "-sf", "--connect-timeout", "3", "-m", "8", *OPENCODE_AUTH,
             f"http://127.0.0.1:{turn.port}/api/form"],
            capture_output=True, text=True, timeout=12
        )
        if result.returncode != 0:
            return None
        pending = json.loads(result.stdout)
        # The global form listing is {"location":..., "data":[Form.Info]} and
        # spans every session; keep only this one's forms. A form fields array
        # — not "questions" — is the filter: a session with NO unanswered
        # question has no forms at all.
        forms = pending.get("data") if isinstance(pending, dict) else pending
        for q in forms or []:
            if not isinstance(q, dict) or q.get("sessionID") != turn.sid:
                continue
            fid = q.get("id")
            fields = q.get("fields") or []
            if not fid or not fields or fid in turn.answered_request_ids:
                continue
            questions = []
            for f in fields:
                questions.append({
                    "key": f.get("key"),
                    "question": f.get("title") or f.get("key") or "Question",
                    "description": f.get("description") or "",
                    "options": [
                        {"label": o.get("label"), "description": o.get("description")}
                        for o in (f.get("options") or [])
                    ],
                    "multiple": f.get("type") == "multiselect",
                    # Forms default to allowing a typed answer unless the
                    # field explicitly closes it (same default the old
                    # question tool had).
                    "custom": f.get("custom") is not False,
                })
            return {"request_id": fid, "questions": questions, "form": q}
    except Exception as e:
        print(f"WARNING: question poll failed: {e}", flush=True)
    return None


def _poll_pending_permission(turn):
    """Returns the first permission request OpenCode is blocked on for THIS
    session, or None.

    OpenCode raises these for things like a tool touching a path outside the
    session's working directory. In the interactive TUI it renders an
    "Allow once / Always / Reject" prompt; driven headlessly over HTTP there
    is nothing to answer it, so the tool sits at status=running forever and
    the user's turn hangs until the 900s timeout. Polling here is what turns
    that silent hang into a card the user can actually answer.

    v2 permissions are session-scoped: GET /api/session/{sid}/permission. The
    entry's v1 display vocabulary is kept — "permission" (the action name,
    v2: "action"), "patterns" (v2 "resources" list) and "metadata".command —
    so the web UI's card renderer is untouched.
    """
    try:
        result = subprocess.run(
            ["curl", "-sf", "--connect-timeout", "3", "-m", "8", *OPENCODE_AUTH,
             f"http://127.0.0.1:{turn.port}/api/session/{turn.sid}/permission"],
            capture_output=True, text=True, timeout=12
        )
        if result.returncode != 0:
            return None
        pending = json.loads(result.stdout)
        pending = pending.get("data") if isinstance(pending, dict) else pending
    except Exception as e:
        print(f"WARNING: permission poll failed: {e}", flush=True)
        return None
    if not isinstance(pending, list):
        return None
    for entry in pending:
        if not isinstance(entry, dict):
            continue
        if entry.get("sessionID") != turn.sid:
            continue
        request_id = entry.get("id")
        if not request_id or request_id in turn.answered_request_ids:
            continue
        if entry.get("permission") is None:
            entry["permission"] = entry.get("action")
        if entry.get("patterns") is None:
            entry["patterns"] = entry.get("resources") or []
        return entry
    return None


def _permission_payload(entry, tier):
    """Shapes an OpenCode v2 permission entry into the payload the web UI's
    card renderer reads (request_id, permission, patterns, command,
    directories). v2 names the card's fields differently (action/resources)
    and carries the command in metadata, so the mapping lives here once."""
    meta = entry.get("metadata") or {}
    return {
        "permission_required": True,
        "request_id": entry.get("id"),
        "permission": entry.get("permission") or entry.get("action"),
        "patterns": entry.get("patterns") or entry.get("resources") or [],
        "command": meta.get("command") or (entry.get("message") or None),
        "directories": meta.get("directories") or [],
        "tier": tier,
    }


def _resolve_permission(turn, request_id, reply, message=None):
    """Answers a pending permission request: "once" | "always" | "reject".
    v2 needs no ?directory= workaround — the session is in the path. Returns
    True when the request was actually resolved.
    """
    command = [
        "curl", "-sf", "--connect-timeout", "3", "-m", "12", *OPENCODE_AUTH,
        "-X", "POST", "-H", "Content-Type: application/json",
        "-d", json.dumps({"decision": reply, "message": message or ""}),
        f"http://127.0.0.1:{turn.port}/api/session/{turn.sid}/permission/{request_id}/reply",
    ]
    try:
        result = subprocess.run(command, capture_output=True, text=True, timeout=18)
        if result.returncode != 0:
            print(f"WARNING: permission {request_id} reply failed: {result.stderr[:200]}", flush=True)
            return False
        print(f"INFO: permission {request_id} answered ({reply})", flush=True)
        return True
    except Exception as e:
        print(f"WARNING: permission {request_id} reply failed: {e}", flush=True)
        return False


def _clear_pending_permissions(turn):
    """Rejects anything still blocked on this session. Used when resuming a
    session after a restart and when interrupting: an unanswered prompt left
    behind would stall every later turn in that session."""
    count = 0
    while True:
        entry = _poll_pending_permission(turn)
        if entry is None:
            return count
        request_id = entry["id"]
        turn.answered_request_ids.add(request_id)
        if not _resolve_permission(turn, request_id, "reject", "no longer waiting"):
            return count
        count += 1
        if count > 20:  # pathological; don't spin
            return count


def _schedule_autodismiss(turn):
    with turn.cond:
        if turn.dismiss_timer is not None:
            return
        turn.dismiss_timer = threading.Timer(AUTO_DISMISS_SECONDS, _autodismiss, args=(turn,))
        turn.dismiss_timer.daemon = True
        turn.dismiss_timer.start()


def _autodismiss(turn):
    with turn.cond:
        if turn.question is None or turn.question["request_id"] in turn.answered_request_ids:
            return
        request_id = turn.question["request_id"]
    try:
        subprocess.run(
            ["curl", "-sf", "-m", "10", *OPENCODE_AUTH, "-X", "DELETE",
             f"http://127.0.0.1:{turn.port}/api/session/{turn.sid}/form/{request_id}"],
            capture_output=True, timeout=15
        )
        print(f"INFO: auto-dismissed unanswered question {request_id}", flush=True)
    except Exception as e:
        print(f"WARNING: auto-dismiss failed: {e}", flush=True)
    with turn.cond:
        turn.question = None
        turn.answered_request_ids.add(request_id)
        turn.cond.notify_all()
    if not turn.began:
        # A never-started (stale) turn evaporates once its question is gone.
        _clear_turn(turn.tier, turn)


def _schedule_permission_autodismiss(turn):
    """Arms the auto-reject for a permission nobody has answered yet.

    The mirror of _schedule_autodismiss, and deliberately on a separate timer
    and a much shorter clock -- see PERMISSION_TIMEOUT_SECONDS for why a
    permission cannot be allowed to wait out the turn.
    """
    with turn.cond:
        if turn.permission_timer is not None:
            return
        turn.permission_timer = threading.Timer(
            PERMISSION_TIMEOUT_SECONDS, _autodismiss_permission, args=(turn,))
        turn.permission_timer.daemon = True
        turn.permission_timer.start()


def _autodismiss_permission(turn):
    """Rejects a permission that nobody answered in time.

    This is what makes `bash: "ask"` safe in a headless tier: rejecting
    unblocks the tool, so the model gets an immediate error and reports the
    boundary in its next message -- the same fast failure the old top-level
    `deny` produced, without removing `bash` from the request's tool list
    (which the Zen free tier answers with a 403).
    """
    with turn.cond:
        if turn.permission is None or turn.permission["id"] in turn.answered_request_ids:
            return
        request_id = turn.permission["id"]
    # Mark it answered FIRST, exactly as _autodismiss does for questions, so a
    # client answering at the same moment cannot double-reply or re-surface it.
    with turn.cond:
        turn.permission = None
        turn.answered_request_ids.add(request_id)
        turn.cond.notify_all()
    _resolve_permission(turn, request_id, "reject",
                        "Nobody approved this in time — Full Mode runs commands.")
    print(f"INFO: auto-rejected unanswered permission {request_id}", flush=True)
    if not turn.began:
        # A never-started (stale) turn evaporates once its permission is gone.
        _clear_turn(turn.tier, turn)


def _begin_turn(turn):
    with turn.cond:
        if turn.began:
            return
        turn.began = True
        threading.Thread(target=_worker_run_turn, args=(turn,), daemon=True).start()
        turn.cond.notify_all()


def _wait_session_idle(turn, timeout=IDLE_WAIT_TIMEOUT):
    """Waits until the session is no longer busy, so the message turn can be
    started without queueing silently behind whatever is still running."""
    deadline = time.time() + timeout
    while time.time() < deadline:
        try:
            result = subprocess.run(
                ["curl", "-sf", "--connect-timeout", "3", "-m", "5", *OPENCODE_AUTH,
                 f"http://127.0.0.1:{turn.port}/api/session/active"],
                capture_output=True, text=True, timeout=8
            )
            if result.returncode == 0:
                status_map = json.loads(result.stdout).get("data") or {}
                if turn.sid not in status_map:
                    return True
        except Exception:
            pass
        time.sleep(IDLE_WAIT_SECONDS)
    return False


def _wait_for_turn_outcome(turn):
    """Blocks until the turn yields a question, a permission request, or its
    final reply. Returns {"kind": "question"|"permission"|"reply", ...}."""
    while True:
        with turn.cond:
            if turn.permission is not None and turn.permission["id"] not in turn.answered_request_ids:
                return {"kind": "permission", "permission": turn.permission}
            if turn.question is not None and turn.question["request_id"] not in turn.answered_request_ids:
                return {"kind": "question",
                        "request_id": turn.question["request_id"],
                        "questions": turn.question["questions"]}
            if turn.finished and turn.result is not None:
                return {"kind": "reply", "reply": turn.result,
                        "interrupted": turn.interrupted}
            turn.cond.wait(QUESTION_POLL_SECONDS)
        if turn.permission is None:
            p = _poll_pending_permission(turn)
            if p is not None:
                with turn.cond:
                    if turn.permission is None:
                        turn.permission = p
                        turn.cond.notify_all()
                # Arm the auto-reject the moment it is surfaced. A permission
                # is a tool call blocked mid-turn, so an unanswered one holds
                # the whole tier -- voice and wake-word turns have no client to
                # answer it, and used to hang until the turn timeout.
                _schedule_permission_autodismiss(turn)
        if turn.question is None:
            q = _poll_pending_question(turn)
            if q is not None:
                with turn.cond:
                    if turn.question is None:
                        turn.question = q
                        turn.cond.notify_all()
                _schedule_autodismiss(turn)


def _wait_previous_turn(tier):
    """Waits for any still-active turn on the tier to fully finish, then
    removes it. Callers MUST NOT post a message while it is unanswered (a
    busy session silently queues the request), so new turns always start
    behind whatever came before them."""
    while True:
        prev = _get_turn(tier)
        if prev is None:
            return
        with prev.cond:
            if _get_turn(tier) is not prev:
                # The turn was cleared out from under us (e.g. auto-dismissed
                # while never started) — nothing left to wait for.
                return
            if prev.finished:
                if _get_turn(tier) is prev:
                    _clear_turn(tier, prev)
                return
            prev.cond.wait(QUESTION_POLL_SECONDS)


def _resolve_question(turn, request_id, answers=None, dismiss=False, form=None):
    """Forwards an answer (or a rejection/dismissal) to the OpenCode form that
    backs this question. Returns True on a successful forward.

    The form fields (key/title/options, kept on the turn's question dict) are
    the answer scheme: the UI's per-question answer arrays map back onto the
    field keys in order, option labels are matched to their values, a custom
    typed answer is passed through verbatim, and multi-select fields get the
    whole list.

    [form] is the caller's snapshot of that scheme. It matters because the
    HTTP path marks the question answered (and clears `turn.question`) BEFORE
    forwarding, so the turn no longer holds it by the time this runs; without
    the snapshot every answer mapped to an empty object and the model never
    saw what the user picked."""
    if form is None:
        form = (turn.question or {}).get("form") or {}
    fields = form.get("fields") or []
    session_id = form.get("sessionID") or turn.sid
    if dismiss:
        command = ["curl", "-sf", "-m", "15", *OPENCODE_AUTH, "-X", "DELETE",
                   f"http://127.0.0.1:{turn.port}/api/session/{session_id}/form/{request_id}"]
    else:
        values = {}
        for i, field in enumerate(fields):
            picks = (answers or [])[i] if answers and i < len(answers) else []
            by_label = {o.get("label"): o.get("value") for o in (field.get("options") or [])}
            mapped = [by_label.get(p, p) for p in picks if p]
            if field.get("type") == "multiselect":
                value = mapped
            elif mapped:
                value = mapped[0]
            else:
                value = ""
            values[field.get("key")] = value
        command = ["curl", "-sf", "-m", "15", *OPENCODE_AUTH, "-X", "POST",
                   "-H", "Content-Type: application/json",
                   "-d", json.dumps({"answer": values}),
                   f"http://127.0.0.1:{turn.port}/api/session/{session_id}/form/{request_id}/reply"]
    try:
        result = subprocess.run(command, capture_output=True, text=True, timeout=20)
        if result.returncode != 0:
            print(f"WARNING: question {request_id} resolve failed: {result.stderr[:200]}", flush=True)
            return False
        return True
    except Exception as e:
        print(f"WARNING: question resolve failed: {e}", flush=True)
        return False


INTERRUPTED_REPLY = "Stopped."


def _dismiss_turn_question(turn):
    """Rejects this turn's pending question, if any, so the blocked session
    un-sticks. Returns the dismissed request_id, or None if there wasn't one.
    Marks the question answered FIRST so the auto-dismiss timer can't reject it
    a moment later."""
    with turn.cond:
        if turn.question is None or turn.question["request_id"] in turn.answered_request_ids:
            return None
        request_id = turn.question["request_id"]
        turn.question = None
        turn.answered_request_ids.add(request_id)
        if turn.dismiss_timer is not None:
            turn.dismiss_timer.cancel()
            turn.dismiss_timer = None
        turn.cond.notify_all()
    _resolve_question(turn, request_id, dismiss=True)
    return request_id


def _abort_session(turn):
    """Tells the OpenCode server to stop the generation this turn started.
    (
    v2: the abort endpoint became /api/session/{id}/interrupt; unlike the v1
    abort, the prompt is now async, so interrupting ends the model's run
    server-side — the worker's polling loop notices turn.interrupted one way
    or the other."""
    try:
        subprocess.run(
            ["curl", "-sf", "--connect-timeout", "3", "-m", "10", *OPENCODE_AUTH,
             "-X", "POST", f"http://127.0.0.1:{turn.port}/api/session/{turn.sid}/interrupt"],
            capture_output=True, timeout=15
        )
    except Exception as e:
        print(f"WARNING: session abort failed: {e}", flush=True)


def _interrupt_turn(tier):
    """Stops whatever this tier is currently doing — an in-flight generation
    (aborted server-side) and/or a question the model is blocked on (rejected)
    — and releases whoever is waiting on it. Returns True if something was
    actually interrupted.

    This is what makes "send another message" an interrupt: the previous turn
    is stopped rather than waited out, and the session is free for the new
    message instead of queueing silently behind the abandoned one."""
    turn = _get_turn(tier)
    if turn is None:
        return False
    with turn.cond:
        if turn.finished:
            return False
        turn.interrupted = True
        running = turn.began
    _dismiss_turn_question(turn)
    # A permission prompt is answered by rejecting it: leaving it pending
    # would keep the tool blocked and stall the next turn on this session.
    _clear_pending_permissions(turn)
    if running:
        _abort_session(turn)
    else:
        # A never-started (stale-question) turn: nobody is blocked on the
        # server, just on this turn object — release those waiters directly.
        with turn.cond:
            turn.result = (INTERRUPTED_REPLY, False, False, False, None)
            turn.finished = True
            turn.cond.notify_all()
        _clear_turn(tier, turn)
    print(f"INFO: interrupted tier {tier} turn", flush=True)
    return True


def run_opencode_turn(sid, port, text, tier, image_path=None, cleanup_paths=None):
    """Turns a message (already formatted into an OpenCode body) into a
    background message turn, waiting its turn behind any previous one on this
    tier, then waiting for either a question or the final reply. Returns the
    same shape as _wait_for_turn_outcome with the turn attached so the caller
    can defer temp-file cleanup when a stale question postponed the start."""
    body = build_opencode_body(text, tier, image_path)
    turn = _Turn(tier, sid, port, body)
    if cleanup_paths:
        turn.cleanup_paths = cleanup_paths
    # A new message supersedes whatever this tier is doing: interrupt the
    # in-flight turn (or the question it's blocked on) rather than queueing
    # behind it, so the answer the user actually wants arrives now.
    interrupted = _interrupt_turn(tier)
    _wait_previous_turn(tier)
    with _turns_lock:
        _turns[tier] = turn
    if interrupted:
        # The server may still be winding the aborted run down; don't post
        # into a busy session (that queues silently).
        _wait_session_idle(turn)
    with _turns_lock:
        _turns[tier] = turn
    stale = _poll_pending_question(turn)
    if stale is not None:
        # The session already has an unanswered question from an earlier
        # (abandoned) turn. Surface it instead of posting into the busy
        # session; the phone re-answers it via /api/question, which then
        # starts THIS message's turn once the session has drained.
        with turn.cond:
            turn.question = stale
        _schedule_autodismiss(turn)
        return {"kind": "question", "turn": turn,
                "request_id": stale["request_id"], "questions": stale["questions"]}
    # A permission prompt left blocking by a dead turn would stall this one
    # too, and unlike a question it has no timer of its own — reject it.
    _clear_pending_permissions(turn)
    _begin_turn(turn)
    outcome = _wait_for_turn_outcome(turn)
    outcome["turn"] = turn
    return outcome


# ---------------------------------------------------------------------------
# Core functions
# ---------------------------------------------------------------------------


def _parse_message_response(data, tier):
        """Turn a completed OpenCode message response into the parsed 5-tuple
        (response_text, tool_used, obsidian_write, view_screen_used,
        sent_file_ref) that process_message and the web UI consume. Also
        surfaces OpenCode's embedded provider-error envelope so the real
        reason reaches the user instead of a silent "(no response)"
        placeholder.
        (v2: `data` is the newest assistant message — a content list of
        typed parts, not v1's top-level `parts` array.)"""
        content = [c for c in (data.get("content") or []) if isinstance(c, dict)]
        response_text = " ".join(
            c.get("text", "") for c in content if c.get("type") == "text"
        )

        # If the server answered but produced no response text AND carried an
        # embedded provider error (e.g. OpenCode's zen-gate 403 FreeTierError,
        # which arrives as the assistant message's structured `error`),
        # surface that error
        # to the user instead of the silent "(no response)" fallback — the
        # daemon previously swallowed the real reason and left the phone
        # staring at a placeholder. A real (partial) reply always wins over
        # the error, so we only fill the gap when there is no text at all.
        if not response_text:
            error = data.get("error")
            if isinstance(error, dict):
                detail = error.get("message") or ""
                status = error.get("status")
                if isinstance(detail, str) and detail.strip():
                    response_text = f"Model error: {detail.strip()}"
                    if status is not None:
                        response_text += f" (HTTP {status})"

        tool_used = any(c.get("type") == "tool" for c in content)

        obsidian_writes = {
            "obsidian_write_note", "obsidian_patch_note", "obsidian_append_to_note",
            "obsidian_replace_in_note", "obsidian_manage_tags", "obsidian_delete_note",
            "obsidian_manage_frontmatter",
            "create_reminder", "cancel_reminder",
        }
        obsidian_write = any(
            c.get("name", "") in obsidian_writes
            for c in content if c.get("type") == "tool"
        )

        # The view_screen MCP tool returns the screenshot to the MODEL as an
        # image part, but that image is consumed inside the OpenCode session
        # and never reaches the user. When the model used it, signal the
        # caller (process_message) so it captures a matching screenshot and
        # ships it to the UI, so the user actually SEES the picture — not
        # just asuna's text description of it. OpenCode names MCP tools as
        # "<server>_<tool>", so the view-screen server's tool shows up as
        # "view-screen_view_screen" — match on the ending to cover that and
        # any bare "view_screen". Matched case-insensitively.
        tool_parts = [c for c in content if c.get("type") == "tool"]
        tool_names = [c.get("name") or "" for c in tool_parts]
        view_screen_used = any(
            name.lower().endswith("view_screen") for name in tool_names
        )

        # send_file's result already contains everything the user needs
        # (an id + filename staged by the daemon itself when the tool
        # ran) — unlike view_screen, nothing needs to be re-captured
        # here, just extracted from the tool call's own return value and
        # threaded back to process_message so it can attach a download
        # link to the response.
        #
        # v2 puts a completed tool call's own return value in its
        # state.content list (of typed text items); older versions scattered
        # theirs (result/output/state/metadata), so those spots are still
        # checked before declaring a mismatch. Rather than betting on one
        # field silently, every plausible spot
        # is checked, and if send_file demonstrably ran (by name) but no
        # parseable {"ok": true, "id": ...} payload turns up anywhere, that
        # mismatch is logged loudly — a silently-dropped file send is a
        # confusing, hard-to-diagnose failure for the person on the other
        # end, so this should never fail quietly.
        def _extract_json_dict(value):
            if isinstance(value, dict):
                return value
            if isinstance(value, str):
                try:
                    parsed = json.loads(value)
                except (TypeError, ValueError):
                    return None
                return parsed if isinstance(parsed, dict) else None
            return None

        sent_file_ref = None
        for p in tool_parts:
            name = (p.get("name") or p.get("tool") or p.get("toolName") or "").lower()
            if not name.endswith("send_file"):
                continue

            state = p.get("state") if isinstance(p.get("state"), dict) else {}
            candidates = [
                t.get("text") for t in (state.get("content") or [])
                if isinstance(t, dict) and t.get("type") == "text"
            ] + [
                p.get("result"),
                p.get("output"),
                state.get("output"),
                state.get("result"),
                p.get("metadata", {}).get("output") if isinstance(p.get("metadata"), dict) else None,
            ]

            parsed_anything = False
            for raw in candidates:
                result_val = _extract_json_dict(raw)
                if result_val is None:
                    continue
                parsed_anything = True
                if result_val.get("ok") and result_val.get("id"):
                    sent_file_ref = {"id": result_val["id"], "filename": result_val.get("filename", "file")}
                    break
                if result_val.get("ok") is False:
                    # A legitimate "no match" / "ambiguous" / "error"
                    # response from send_file — not a schema mismatch,
                    # just nothing to attach.
                    break

            if not parsed_anything:
                print(
                    "WARNING: send_file tool ran but no parseable JSON result "
                    "was found on its tool part (checked result/output/"
                    f"state/metadata). Raw part keys: {list(p.keys())}. "
                    "Falling back to the daemon's own staged-file record for "
                    "this tier.",
                    flush=True,
                )

        # Fallback: if send_file's result couldn't be recovered from OpenCode's
        # response, fall back to the daemon's own in-process record of a file
        # staged during this exact turn (see _record_staged_file /
        # _pop_recently_staged_file).
        #
        # This gate used to require `send_file_called` — i.e. evidence found by
        # parsing the response for a part named *send_file. That made the
        # "schema-independent" fallback depend on the very schema it was meant
        # to be independent of, and it silently never fired: OpenCode's
        # POST /session/<id>/message returns ONLY the final step's parts
        # (step-start / text / step-finish), so a tool call made in an earlier
        # step is absent from the response altogether. The result was that a
        # file would be staged, the model would report its id, and the reply
        # carried "file": null — the web UI rendered nothing and the send
        # looked like a lie.
        #
        # The record is sufficient proof on its own: _record_staged_file is
        # written only after the daemon has actually copied the file, so if one
        # exists for this tier, a file really was sent this turn. A failed or
        # ambiguous send_file stages nothing, so this cannot invent a file.
        if sent_file_ref is None:
            fallback = _pop_recently_staged_file(tier)
            if fallback:
                sent_file_ref = fallback
                print(
                    f"INFO: recovered send_file result via staged-file "
                    f"fallback for tier {tier}: {fallback['filename']}",
                    flush=True,
                )

        return response_text or "(no response)", tool_used, obsidian_write, view_screen_used, sent_file_ref
