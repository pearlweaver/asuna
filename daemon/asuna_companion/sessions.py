"""OpenCode session management: the per-tier session cache and server lifecycle.

`SessionManager` keeps exactly one OpenCode session per tier, shared by every
surface (local and remote), and can start or resume that tier's server.
`session_mgr` is the one process-wide instance; nothing rebinds it (its
methods mutate it), so importing the object by value is safe.

`read_persona` / `_persona_marker` live here too: the manager uses the marker
to decide whether a resumed session already had the persona pasted in.
"""
import hashlib
import json
import os
import subprocess
import threading
import time

from .config import (
    OPENCODE_AUTH,
    ASUNA_NAME,
    ASUNA_PERSONA,
    SERVER_PORT_T1,
    SERVER_PORT_T2,
)
from .settings import runtime_settings


def read_persona():
    try:
        with open(ASUNA_PERSONA, "r") as f:
            return f.read()
    except FileNotFoundError:
        return f"IMPORTANT — Your name is {ASUNA_NAME}. You are NOT opencode."


def _persona_marker():
    """A short fingerprint of the persona, stamped into the message it gets
    pasted into so the session itself records which version it received.
    Editing persona.md changes the hash, which is how a long-lived session
    learns about the edit on its next turn."""
    return "[asuna-persona sha256:%s]" % hashlib.sha256(
        read_persona().encode("utf-8", "replace")
    ).hexdigest()[:12]


# ---------------------------------------------------------------------------
# OpenCode session management — THE unification point.
# Exactly one session per tier, shared by every surface (local + remote).
# ---------------------------------------------------------------------------
class SessionManager:
    def __init__(self):
        self._sessions = {}         # tier -> session_id
        self._persona_pending = set()   # tiers whose current session still needs the persona
        self._persona_probe = {}        # tier -> (session_id, marker) already checked
        self._applied_model = {}        # tier -> (session_id, model, variant) already applied
        self._lock = threading.Lock()

    def _server_port(self, tier):
        return SERVER_PORT_T1 if tier == 1 else SERVER_PORT_T2

    def _server_alive(self, tier):
        port = self._server_port(tier)
        try:
            result = subprocess.run(
                ["curl", "-sf", "--connect-timeout", "2", "-m", "3", *OPENCODE_AUTH,
                 f"http://127.0.0.1:{port}/api/info"],
                capture_output=True, timeout=5
            )
            return result.returncode == 0
        except Exception:
            return False

    def _start_server(self, tier):
        port = self._server_port(tier)
        print(f"Starting OpenCode server (Tier {tier}, port {port})...", flush=True)
        if tier == 1:
            subprocess.Popen(
                [os.path.expanduser("~/.local/bin/asuna-t1-server")],
                stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                start_new_session=True
            )
        else:
            # Tier 2 = full mode, from its own isolated config dir
            # (asuna-t2-server provisions it with opencode-t2.json), exactly
            # like Tier 1 — never the user's interactive opencode config.
            subprocess.Popen(
                [os.path.expanduser("~/.local/bin/asuna-t2-server"), str(port)],
                stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                start_new_session=True
            )
        for _ in range(15):
            time.sleep(1)
            if self._server_alive(tier):
                print(f"Tier {tier} server ready.", flush=True)
                return True
        print(f"WARNING: Tier {tier} server did not start in time.", flush=True)
        return False

    def get_session(self, tier):
        # NOTE: note_persona_for_session acquires self._lock itself, so it must
        # be called with the lock RELEASED. Calling it inside the `with` below
        # self-deadlocks on the cached-session path (Lock is not reentrant) and
        # hangs every request.
        with self._lock:
            sid = self._sessions.get(tier)
            if not (sid and self._session_alive(tier, sid)):
                sid = self._create_session(tier)
                self._sessions[tier] = sid
        self.note_persona_for_session(tier, sid)
        # A model/effort change from the app only reaches the next turn by
        # switching the session before the prompt is posted (v2 has no
        # per-message model key). No-op when nothing changed; best effort.
        self.apply_model_preference(tier, sid)
        return sid

    def _session_alive(self, tier, sid):
        port = self._server_port(tier)
        try:
            result = subprocess.run(
                ["curl", "-sf", "--connect-timeout", "3", "-m", "5", *OPENCODE_AUTH,
                 f"http://127.0.0.1:{port}/api/session/{sid}"],
                capture_output=True, timeout=10
            )
            return result.returncode == 0
        except Exception:
            return False

    def _session_title(self, tier):
        """The title this tier's sessions are created with.

        Both tiers' OpenCode servers share ONE session store — the two
        /session listings come back byte-identical, same ids, same
        directory, no field marking which tier made them. So a single shared
        title would make both tiers resume the SAME session and silently
        merge their conversations, leaking Tier 1's restricted context into
        Full Mode (and vice versa). Distinct per-tier titles keep them apart.
        """
        return "asuna" if tier == 1 else "asuna-full"

    def _newest_asuna_session(self, tier):
        """The most recently created live session belonging to THIS tier, or
        None. Scoped by title because the store is shared across tiers."""
        port = self._server_port(tier)
        want = self._session_title(tier)
        try:
            result = subprocess.run(
                ["curl", "-sf", "--connect-timeout", "3", "-m", "10", *OPENCODE_AUTH,
                 f"http://127.0.0.1:{port}/api/session"],
                capture_output=True, text=True, timeout=15
            )
            if result.returncode != 0:
                return None
            data = json.loads(result.stdout)
            if isinstance(data, dict) and isinstance(data.get("data"), list):
                data = data["data"]
        except Exception as e:
            print(f"WARNING: session resume scan failed (tier {tier}): {e}", flush=True)
            return None
        items = data if isinstance(data, list) else (data.get("data") or data.get("sessions") or [])
        best_id, best_created = None, -1
        for s in items:
            if not isinstance(s, dict):
                continue
            if str(s.get("title") or "").strip().lower() != want.lower():
                continue
            sid = s.get("id")
            if not sid:
                continue
            t = s.get("time")
            created = t.get("created") if isinstance(t, dict) else t
            try:
                created = int(created or 0)
            except (TypeError, ValueError):
                created = 0
            if created > best_created:
                best_created, best_id = created, sid
        return best_id

    def _clear_pending_questions(self, tier, sid):
        """Reject any question a resumed session is still blocked on.

        The daemon may have died while the model was waiting for an answer
        that never came. Resuming into that state would stall every later turn
        behind a question nobody is going to see, so drop it on the way in."""
        port = self._server_port(tier)
        try:
            result = subprocess.run(
                ["curl", "-sf", "--connect-timeout", "3", "-m", "8", *OPENCODE_AUTH,
                 f"http://127.0.0.1:{port}/api/form"],
                capture_output=True, text=True, timeout=12
            )
            if result.returncode != 0:
                return
            payload = json.loads(result.stdout)
        except Exception as e:
            print(f"WARNING: could not scan for stale questions: {e}", flush=True)
            return
        pending = payload.get("data") if isinstance(payload, dict) else payload
        if not isinstance(pending, list):
            return
        for q in pending:
            if not isinstance(q, dict) or q.get("sessionID") != sid:
                continue
            rid = q.get("id")
            if not rid:
                continue
            try:
                subprocess.run(
                    ["curl", "-sf", "-m", "10", *OPENCODE_AUTH, "-X", "DELETE",
                     f"http://127.0.0.1:{port}/api/session/{sid}/form/{rid}"],
                    capture_output=True, timeout=15
                )
                print(f"INFO: rejected stale question {rid} left on resumed session", flush=True)
            except Exception as e:
                print(f"WARNING: stale question {rid} reject failed: {e}", flush=True)

    def _clear_pending_permissions(self, tier, sid):
        """Reject permission prompts left blocking on a session being resumed.

        Same hazard as a stale question, but worse: a question has an
        auto-dismiss timer, a permission prompt has nothing. One left pending
        keeps its tool parked forever and stalls every later turn, so clear it
        on the way back in.
        """
        port = self._server_port(tier)
        try:
            result = subprocess.run(
                ["curl", "-sf", "--connect-timeout", "3", "-m", "8", *OPENCODE_AUTH,
                 f"http://127.0.0.1:{port}/api/session/{sid}/permission"],
                capture_output=True, text=True, timeout=12
            )
            if result.returncode != 0:
                return
            payload = json.loads(result.stdout)
        except Exception as e:
            print(f"WARNING: could not scan for stale permissions: {e}", flush=True)
            return
        pending = payload.get("data") if isinstance(payload, dict) else payload
        if not isinstance(pending, list):
            return
        for entry in pending:
            if not isinstance(entry, dict) or entry.get("sessionID") != sid:
                continue
            request_id = entry.get("id")
            if not request_id:
                continue
            try:
                subprocess.run(
                    ["curl", "-sf", "-m", "10", *OPENCODE_AUTH, "-X", "POST",
                     "-H", "Content-Type: application/json",
                     "-d", json.dumps({"decision": "reject", "message": "stale after restart"}),
                     f"http://127.0.0.1:{port}/api/session/{sid}/permission/{request_id}/reply"],
                    capture_output=True, timeout=15
                )
                print(f"INFO: rejected stale permission {request_id} on resumed session", flush=True)
            except Exception as e:
                print(f"WARNING: stale permission {request_id} reject failed: {e}", flush=True)

    def _resume_session(self, tier):
        """Reattach to the previous conversation instead of starting a new one.

        OpenCode persists every session to disk, so the whole conversation is
        still there after a daemon restart — the daemon was just throwing away
        the id, which silently stranded it and made Asuna forget everything
        said minutes earlier. The id is durable state, so it should be
        recovered, not discarded."""
        sid = self._newest_asuna_session(tier)
        if not sid:
            return None
        if not self._session_alive(tier, sid):
            return None
        self._clear_pending_questions(tier, sid)
        self._clear_pending_permissions(tier, sid)
        print(f"INFO: resumed tier {tier} session {sid} (conversation kept across restart)", flush=True)
        return sid

    def _create_session(self, tier):
        port = self._server_port(tier)
        if not self._server_alive(tier):
            if not self._start_server(tier):
                return None
        resumed = self._resume_session(tier)
        if resumed:
            return resumed
        title = self._session_title(tier)
        try:
            result = subprocess.run(
                ["curl", "-sf", "--connect-timeout", "3", "-m", "10", *OPENCODE_AUTH,
                 "-X", "POST", f"http://127.0.0.1:{port}/api/session",
                 "-H", "Content-Type: application/json",
                 "-d", json.dumps({"title": title})],
                capture_output=True, text=True, timeout=15
            )
            data = json.loads(result.stdout)
            if isinstance(data, dict) and isinstance(data.get("data"), dict):
                data = data["data"]
            print(f"INFO: started new tier {tier} session {data['id']} ({title})", flush=True)
            return data["id"]
        except Exception as e:
            print(f"ERROR: failed to create session (tier {tier}): {e}", flush=True)
            return None

    def should_inject_persona(self, tier):
        with self._lock:
            return tier in self._persona_pending

    def mark_persona_injected(self, tier):
        with self._lock:
            self._persona_pending.discard(tier)

    def note_persona_for_session(self, tier, sid):
        """Decide whether THIS session still needs the persona pasted in.

        The persona is ~17KB and used to be re-pasted on every daemon
        restart, because the "already injected" flag lived in memory and a
        restart wiped it. Once sessions started being resumed across
        restarts (rather than replaced), those pastes piled up in the same
        conversation — six copies, 223k tokens of mostly-duplicated context.

        The right question isn't "has this process injected it?" but "does
        this session already contain it?". A brand-new session has never
        had it, so it always gets the persona; the check only suppresses
        redundant re-pastes. Answered by asking the session itself, so it
        self-corrects: edit persona.md and the new text reaches even a
        long-lived session on its next turn, and nothing extra is stored
        that could drift from reality.
        """
        if not sid:
            return
        marker = _persona_marker()
        with self._lock:
            cached = self._persona_probe.get(tier)
            if cached == (sid, marker):
                return
        try:
            has = self._session_has_persona(tier, sid, marker)
        except Exception as e:
            # If we can't tell, inject. A duplicate persona is recoverable
            # noise; a session with no persona at all is a broken assistant.
            print(f"WARNING: persona probe failed (tier {tier}); injecting anyway: {e}", flush=True)
            has = False
        with self._lock:
            self._persona_probe[tier] = (sid, marker)
            if has:
                self._persona_pending.discard(tier)
            else:
                self._persona_pending.add(tier)

    def _session_model(self, tier, sid):
        """The model this session is actually pinned to, or None.

        The session's model is NOT necessarily opencode.json's default: the
        TUI lets a model be switched for a session and the choice persists,
        so asking the session is the only answer that stays true after one.
        Returns the model dict ({id, providerID, ...}) or None on any failure.
        """
        port = self._server_port(tier)
        try:
            result = subprocess.run(
                ["curl", "-sf", "--connect-timeout", "3", "-m", "8", *OPENCODE_AUTH,
                 f"http://127.0.0.1:{port}/api/session/{sid}"],
                capture_output=True, text=True, timeout=12
            )
            if result.returncode != 0:
                return None
            data = json.loads(result.stdout)
            if isinstance(data, dict) and isinstance(data.get("data"), dict):
                data = data["data"]
            model = data.get("model") if isinstance(data, dict) else None
            if isinstance(model, dict) and model.get("id"):
                return model
        except Exception as e:
            print(f"WARNING: session model lookup failed (tier {tier}): {e}", flush=True)
        return None

    def model_catalog(self, tier=None):
        """Every model an OpenCode server advertises, with its variants.

        Each entry is {id, providerID, name, variants: [variant ids]} - the
        shape the model switch takes and the app's model/effort pickers
        render. Variants are the model's reasoning efforts (e.g. low/high/
        max for the free DeepSeek). Tries Tier 1 first, then Tier 2 (the two
        configs may differ), and returns [] when no server is up: reading a
        setting must never start one.
        """
        tiers = [tier] if tier in (1, 2) else [1, 2]
        for candidate in tiers:
            if not self._server_alive(candidate):
                continue
            port = self._server_port(candidate)
            try:
                result = subprocess.run(
                    ["curl", "-sf", "--connect-timeout", "3", "-m", "8", *OPENCODE_AUTH,
                     f"http://127.0.0.1:{port}/api/model"],
                    capture_output=True, text=True, timeout=12
                )
                if result.returncode != 0:
                    continue
                data = json.loads(result.stdout)
            except Exception as e:
                print(f"WARNING: model catalog lookup failed (tier {candidate}): {e}", flush=True)
                continue
            items = data.get("data") if isinstance(data, dict) else data
            if not isinstance(items, list):
                continue
            catalog = []
            for entry in items:
                if not isinstance(entry, dict) or entry.get("enabled") is False:
                    continue
                model_id = entry.get("id") or entry.get("modelID")
                provider = entry.get("providerID")
                if not model_id or not provider:
                    continue
                variants = [
                    v.get("id") for v in entry.get("variants") or []
                    if isinstance(v, dict) and v.get("id")
                ]
                catalog.append({
                    "id": model_id,
                    "providerID": provider,
                    "name": entry.get("name") or model_id,
                    "variants": variants,
                })
            if catalog:
                return catalog
        return []

    def apply_model_preference(self, tier, sid):
        """Pin the runtime setting's model and effort variant onto [sid].

        OpenCode v2 keeps the model on the SESSION (POST
        /api/session/{sid}/model) - the prompt body has no model key - so a
        changed setting only reaches the next turn by switching the session
        before the prompt is posted. No-op when the session already runs the
        configured combination. Best effort: on failure the session keeps its
        current model, exactly what a turn would have used without the
        setting, so a settings hiccup never blocks a conversation.
        """
        model_ref = runtime_settings.get("opencode_model") or ""
        effort = runtime_settings.get("opencode_effort") or ""
        if "/" not in model_ref:
            return False
        key = (sid, model_ref, effort)
        with self._lock:
            if self._applied_model.get(tier) == key:
                return False
        provider, model_id = model_ref.split("/", 1)
        current = self._session_model(tier, sid)
        if (current and current.get("id") == model_id
                and current.get("providerID") == provider
                and (current.get("variant") or "") == effort):
            with self._lock:
                self._applied_model[tier] = key
            return False
        model = {"id": model_id, "providerID": provider}
        if effort:
            model["variant"] = effort
        port = self._server_port(tier)
        try:
            result = subprocess.run(
                ["curl", "-sf", "--connect-timeout", "3", "-m", "10", *OPENCODE_AUTH,
                 "-X", "POST", "-H", "Content-Type: application/json",
                 "-d", "@-",
                 f"http://127.0.0.1:{port}/api/session/{sid}/model"],
                input=json.dumps({"model": model}),
                capture_output=True, text=True, timeout=15
            )
            if result.returncode == 0:
                with self._lock:
                    self._applied_model[tier] = key
                suffix = f"#{effort}" if effort else ""
                print(f"INFO: tier {tier} model set to {model_ref}{suffix}", flush=True)
                return True
            print(f"WARNING: model switch failed (tier {tier}): "
                  f"{(result.stderr or '').strip()[:200]}", flush=True)
        except Exception as e:
            print(f"WARNING: model switch failed (tier {tier}): {e}", flush=True)
        return False

    def session_accepts_images(self, tier, sid):
        """Whether the model pinned to `sid` can take image input.

        True/False when the OpenCode model list says so, None when it can't
        be determined (server down, unknown model, unreadable payload) so a
        caller fails OPEN: a lookup hiccup must never block an image turn
        the model could actually have handled. This is what keeps a
        text-only model from being handed a file part that only comes back
        as an opaque provider error.
        """
        model = self._session_model(tier, sid)
        if not model:
            return None
        port = self._server_port(tier)
        try:
            result = subprocess.run(
                ["curl", "-sf", "--connect-timeout", "3", "-m", "8", *OPENCODE_AUTH,
                 f"http://127.0.0.1:{port}/api/model"],
                capture_output=True, text=True, timeout=12
            )
            if result.returncode != 0:
                return None
            data = json.loads(result.stdout)
        except Exception as e:
            print(f"WARNING: model capability lookup failed (tier {tier}): {e}", flush=True)
            return None
        items = data.get("data") if isinstance(data, dict) and isinstance(data.get("data"), list) else data
        if not isinstance(items, list):
            return None
        for entry in items:
            if not isinstance(entry, dict) or entry.get("id") != model.get("id"):
                continue
            if model.get("providerID") and entry.get("providerID") \
                    and entry["providerID"] != model["providerID"]:
                continue
            return _model_accepts_images(entry)
        return None

    def _session_has_persona(self, tier, sid, marker):
        port = self._server_port(tier)
        result = subprocess.run(
            ["curl", "-sf", "--connect-timeout", "3", "-m", "10", *OPENCODE_AUTH,
             f"http://127.0.0.1:{port}/api/session/{sid}/message"],
            capture_output=True, text=True, timeout=15
        )
        if result.returncode != 0:
            return False
        data = json.loads(result.stdout)
        items = data.get("data") if isinstance(data, dict) and isinstance(data.get("data"), list) else data
        for m in items or []:
            if not isinstance(m, dict):
                continue
            # v2 shapes: user messages carry plain text, assistant ones a
            # content list of typed parts — scan both.
            texts = [m.get("text")]
            for c in (m.get("content") or []):
                if isinstance(c, dict) and c.get("type") == "text":
                    texts.append(c.get("text"))
            if any(t and marker in t for t in texts):
                return True
        return False


def _model_accepts_images(entry):
    """Whether one /api/model entry advertises image input.

    The server has answered this in two shapes over its life:
    capabilities.input as a list of modality names (["text", "image"]) and
    as a boolean map ({"text": true, "image": true}). Both mean the same
    thing. A missing/unreadable capability block is None ("unknown"), never
    a silent no.
    """
    caps = entry.get("capabilities") if isinstance(entry, dict) else None
    inputs = caps.get("input") if isinstance(caps, dict) else None
    if isinstance(inputs, list):
        return "image" in inputs
    if isinstance(inputs, dict):
        return bool(inputs.get("image"))
    return None


session_mgr = SessionManager()
