"""System actions: screen lock/screenshot, app launching and service control.

Every action runs from a fixed, named allowlist -- SYSTEM_ACTIONS for the
system_action MCP tool, SCOPED_COMMANDS for the Quick Actions UI -- so no
spoken or typed text ever becomes an argv element. Desktop apps are resolved
by reading installed .desktop files, never by handing free-form input to a
shell. Service restarts/status checks take a name that only SELECTS among
real systemd --user units, never an arbitrary argv position.
"""
import getpass
import os
import re
import shlex
import subprocess
import threading
import time
import uuid

from .config import PERLA_SCREENSHOT_DIR


# ---------------------------------------------------------------------------
# Tier 0 — direct dispatch, bypasses the LLM entirely.
# Moved here (from perla.sh) so BOTH local and remote callers get the
# shortcut, and so it can run before any OpenCode call regardless of
# which surface the request came from.
# ---------------------------------------------------------------------------
def get_screen_lock_state():
    """Determine whether the screen is currently locked, using
    systemd-logind's LockedHint — the same mechanism every lock path goes
    through (Noctalia's lock keybind, idle timeout, or a manual
    `loginctl lock-session`), regardless of which triggered it.

    Returns "locked", "unlocked", or "unknown" (fail-safe: unknown is
    treated as locked by the caller, since a false negative here would
    mean silently exposing a screenshot of a locked or suspended machine).

    Runs `loginctl list-sessions` first rather than relying on
    $XDG_SESSION_ID, since perla-companion runs as a systemd --user
    service and isn't guaranteed to inherit that variable the way an
    interactive login shell would.
    """
    try:
        whoami = subprocess.run(
            ["whoami"], capture_output=True, text=True, timeout=5
        ).stdout.strip()
        if not whoami:
            return "unknown"

        sessions = subprocess.run(
            ["loginctl", "list-sessions", "--no-legend"],
            capture_output=True, text=True, timeout=5
        )
        if sessions.returncode != 0:
            return "unknown"

        session_ids = []
        for line in sessions.stdout.splitlines():
            parts = line.split()
            if len(parts) >= 3 and parts[2] == whoami:
                session_ids.append(parts[0])

        if not session_ids:
            return "unknown"

        # Only the ACTIVE session's LockedHint matters when we can identify
        # it. Checking every session for this user unconditionally (the old
        # behavior) produced false positives whenever a stale/background
        # session (a leftover display-manager session, a spare TTY, etc.)
        # happened to carry LockedHint=yes while the real foreground session
        # was unlocked.
        #
        # "Active" isn't populated consistently across all compositor/login
        # setups (some manually-launched Wayland sessions outside a display
        # manager don't set it the way GNOME/logind expects), so this also
        # accepts State=active as an equivalent signal, and only degrades to
        # the old any-session check as a last resort — not straight to
        # "unknown" — since on single-session desktops (the common case)
        # that old check was already correct.
        active_results = []  # (locked_hint, is_active) per session, for fallback
        saw_active_session = False
        for sid in session_ids:
            # Query each property SEPARATELY. `loginctl show-session` with
            # multiple -p flags and --value prints the values sorted
            # alphabetically by property name (Active, LockedHint, State) —
            # NOT in the order requested — so parsing one combined call by
            # position silently swapped the fields and mis-detected an
            # unlocked screen as locked. Individual -p --value calls are
            # unambiguous.
            locked_hint = subprocess.run(
                ["loginctl", "show-session", sid, "-p", "LockedHint", "--value"],
                capture_output=True, text=True, timeout=5
            ).stdout.strip()
            active_prop = subprocess.run(
                ["loginctl", "show-session", sid, "-p", "Active", "--value"],
                capture_output=True, text=True, timeout=5
            ).stdout.strip()
            state_prop = subprocess.run(
                ["loginctl", "show-session", sid, "-p", "State", "--value"],
                capture_output=True, text=True, timeout=5
            ).stdout.strip()
            is_active = active_prop == "yes" or state_prop == "active"
            active_results.append((locked_hint == "yes", is_active))
            if not is_active:
                continue
            saw_active_session = True
            if locked_hint == "yes":
                return "locked"

        if saw_active_session:
            return "unlocked"

        # Couldn't positively identify an active session on this setup —
        # fall back to: locked if ANY session for this user reports
        # LockedHint=yes, unlocked otherwise. Less precise than the
        # active-session check above, but still better than an automatic
        # "unknown" refusal on setups where Active/State never resolve.
        if any(locked_hint for locked_hint, _ in active_results):
            return "locked"
        if active_results:
            return "unlocked"

        return "unknown"
    except Exception as e:
        print(f"WARNING: lock state check failed: {e}", flush=True)
        return "unknown"


def capture_screenshot():
    """Take a full-screen screenshot via grim, after confirming the
    session isn't locked or (as a side effect of the check above)
    unreachable. Returns (path, error) — path is None on failure, error
    is a short user-facing string explaining why.
    """
    lock_state = get_screen_lock_state()
    if lock_state in ("locked", "unknown"):
        return None, (
            "Can't grab a screenshot right now — the screen's locked."
            if lock_state == "locked"
            else "Can't confirm the screen isn't locked, so I'm not grabbing a screenshot."
        )

    os.makedirs(PERLA_SCREENSHOT_DIR, exist_ok=True)
    shot_id = str(uuid.uuid4())
    path = os.path.join(PERLA_SCREENSHOT_DIR, f"{shot_id}.png")

    try:
        result = subprocess.run(
            ["grim", path], capture_output=True, timeout=10
        )
        if result.returncode != 0 or not os.path.exists(path):
            stderr = result.stderr.decode(errors="replace").strip()
            print(f"ERROR: grim failed: {stderr}", flush=True)
            return None, "Couldn't capture the screen — grim failed."
        return path, None
    except FileNotFoundError:
        return None, "grim isn't installed — can't capture the screen."
    except subprocess.TimeoutExpired:
        return None, "Screen capture timed out."
    except Exception as e:
        print(f"ERROR: capture_screenshot failed: {e}", flush=True)
        return None, "Something went wrong capturing the screen."


# ---------------------------------------------------------------------------
# System actions — the fixed allowlist the system_action MCP tool can
# trigger. There is deliberately NO keyword/phrase matching anywhere here:
# an action only ever runs because the model called the tool with an
# explicit action name, so nothing in the spoken/texted message can match
# accidentally. (The old tier0 pre-LLM dispatcher fired on substrings —
# "block" locked the screen, "commute" muted audio, "sleep well" suspended
# the machine.) Execution happens in this daemon, not in the MCP server, so
# it reuses the user-session environment the daemon already runs in
# (Wayland/Noctalia bus, PipeWire, user systemd bus).
# ---------------------------------------------------------------------------
SYSTEM_ACTIONS = ("lock", "shutdown", "restart", "suspend", "mute", "unmute",
                  "mute_mic", "unmute_mic", "play_pause", "next_track", "prev_track",
                  "open_app", "open_folder")

# Normalized app name -> (launch args, stable systemd-run unit name).
# "unlock" is deliberately absent from the allowlist. This map is the fast
# path; open_app ALSO resolves any installed app from its .desktop file
# (see resolve_app_target below), so the model is never limited to these.
APP_LAUNCH = {
    "firefox": (["firefox"], "perla-firefox"),
    "browser": (["firefox"], "perla-firefox"),
    "terminal": (["kitty"], "perla-terminal"),
    "kitty": (["kitty"], "perla-terminal"),
    "code": (["codium"], "perla-code"),
    "codium": (["codium"], "perla-code"),
    "editor": (["codium"], "perla-code"),
}
APP_LABELS = "firefox (browser), terminal, code (editor) — or any installed app by name"


def run_detached(cmd_list, unit):
    subprocess.Popen(
        ["systemd-run", "--user", f"--unit={unit}"] + cmd_list,
        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL
    )


PERLA_COMPANION_UNIT = os.environ.get("PERLA_COMPANION_UNIT", "perla-companion.service")


def restart_self_delayed(delay_seconds=1.0):
    """Restart the perla-companion systemd --user service from a background
    thread, after a short delay. The delay matters: this is called from
    inside an HTTP request handler answering /api/internal/restart, and the
    HTTP response for that request must actually reach the client before
    systemctl kills this same process — restarting synchronously in the
    handler would cut the connection before the client ever sees a reply.
    `systemctl --user restart` on the unit currently running this process is
    safe to call from within that same process: systemd stops the old cgroup
    and starts a fresh one: it does not require the caller to survive.
    """
    def _do_restart():
        time.sleep(delay_seconds)
        try:
            subprocess.Popen(
                ["systemctl", "--user", "restart", PERLA_COMPANION_UNIT],
                stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                start_new_session=True,
            )
        except Exception as e:
            print(f"ERROR: failed to trigger companion restart: {e}", flush=True)

    threading.Thread(target=_do_restart, daemon=True).start()


# --- Desktop-file resolution for open_app ----------------------------------
# open_app is not limited to the alias map: ANY installed app can be opened
# by name. The resolver reads the standard applications dirs, so anything
# the user installed shows up automatically. It still never passes free-form
# input to a shell — it only ever runs the Exec line from an installed
# .desktop file, detached (setsid-ish via systemd-run), same as the aliases.
#
# NixOS does not populate /usr/share/applications (no FHS /usr merge by
# default) — that's why those two paths are nearly always empty here, and
# why open_app previously failed to resolve ANY app, not just uncommon
# ones. On NixOS, .desktop files instead live under two profile locations:
#   - home-manager packages (home.packages): symlinked into the user's Nix
#     profile — /etc/profiles/per-user/<user>/share/applications with
#     home-manager's useUserPackages, or ~/.nix-profile/share/applications
#     / ~/.local/state/nix/profile/share/applications otherwise, depending
#     on which profile mechanism is active.
#   - environment.systemPackages: symlinked into the activated system
#     profile at /run/current-system/sw/share/applications.
# All of these are included below; ~/.local and /usr paths are kept too as
# harmless fallbacks (e.g. non-NixOS testing, or a future FHS-compat env) —
# scan_desktop_apps() already skips any directory that doesn't exist.
DESKTOP_SCAN_DIRS = (
    # Home-manager profile (per-user activation, useUserPackages = true)
    f"/etc/profiles/per-user/{getpass.getuser()}/share/applications",
    # Home-manager profile (classic ~/.nix-profile symlink)
    os.path.expanduser("~/.nix-profile/share/applications"),
    # Home-manager profile (newer `nix profile` state directory)
    os.path.expanduser("~/.local/state/nix/profile/share/applications"),
    # System-wide packages (environment.systemPackages), current generation
    "/run/current-system/sw/share/applications",
    # Non-NixOS / FHS fallbacks — harmless if absent
    os.path.expanduser("~/.local/share/applications"),
    "/usr/local/share/applications",
    "/usr/share/applications",
)

_FIELD_CODE_RE = re.compile(r"%[A-Za-z]")


def desktop_dir_override():
    env = os.environ.get("PERLA_DESKTOP_DIRS", "").strip()
    return tuple(d for d in env.split(":") if d) if env else None


def field_strip(exec_line):
    """Remove .desktop field codes (%U, %F, %f, …) and collapse %% -> %,
    leaving a bare launchable command line."""
    out = re.sub(r"%%", "\0", exec_line)
    out = _FIELD_CODE_RE.sub("", out)
    return out.replace("\0", "%")


def desktop_unit(label):
    """Stable systemd-run unit name derived from an arbitrary app label."""
    slug = re.sub(r"[^a-z0-9]+", "-", label.lower()).strip("-")
    return "perla-app-" + (slug[:50] or "app")


def parse_desktop_file(path):
    """Minimal .desktop parser. Returns {name, exec, type, nodisplay,
    hidden} from the [Desktop Entry] section (localized Name keys are
    ignored — the plain Name wins), or None if malformed/lacking a Name."""
    fields = {}
    in_desktop_entry = False
    try:
        with open(path, "r", errors="replace") as f:
            for line in f:
                line = line.rstrip("\r\n")
                if not line:
                    continue
                if line.startswith("["):
                    in_desktop_entry = line.strip() == "[Desktop Entry]"
                    continue
                if not in_desktop_entry or "=" not in line:
                    continue
                key, _, value = line.partition("=")
                value = value.strip()
                if key == "Name":
                    fields["name"] = value
                elif key == "Exec":
                    fields["exec"] = value
                elif key == "Type":
                    fields["type"] = value
                elif key == "NoDisplay":
                    fields["nodisplay"] = value.lower() == "true"
                elif key == "Hidden":
                    fields["hidden"] = value.lower() == "true"
    except OSError:
        return None
    if not fields.get("name"):
        return None
    return fields


def scan_desktop_apps():
    """Map lowercased app Name -> (display Name, raw Exec) for every
    installed .desktop launcher: Type=Application (absent defaults to
    Application per the spec), not Hidden, not NoDisplay, with an Exec.
    PERLA_DESKTOP_DIRS (colon-separated; replaces the standard dirs
    entirely) exists only for tests."""
    dirs = desktop_dir_override() or DESKTOP_SCAN_DIRS
    apps = {}
    for directory in dirs:
        try:
            entries = os.listdir(directory)
        except OSError:
            continue
        for filename in entries:
            if not filename.endswith(".desktop"):
                continue
            info = parse_desktop_file(os.path.join(directory, filename))
            if not info:
                continue
            if (info.get("type", "Application") != "Application"
                    or info.get("nodisplay") or info.get("hidden")):
                continue
            exec_line = (info.get("exec") or "").strip()
            if not exec_line:
                continue
            apps[info["name"].strip().lower()] = (info["name"].strip(), exec_line)
    return apps


def resolve_app_target(target):
    """Resolve an app name to a detached launch — (display label, command
    list, systemd-run unit), or None if nothing matches. Known aliases win
    instantly; otherwise installed apps are matched by exact Name, then
    exact Exec basename ("vlc" -> its player), then best case-insensitive
    substring against Name (shortest label wins, so "spot" -> Spotify).
    The returned command is the desktop Exec with field codes stripped and
    tokenized — no shell is ever involved."""
    query = (target or "").strip().lower()
    if not query:
        return None
    if query in APP_LAUNCH:
        cmd, unit = APP_LAUNCH[query]
        return (query, cmd, unit)
    apps = scan_desktop_apps()
    match = None
    if query in apps:
        match = apps[query]
    if match is None:
        for _, (label, exec_line) in apps.items():
            if os.path.basename(exec_line.split(" ", 1)[0]).lower() == query:
                match = (label, exec_line)
                break
    if match is None:
        best_key, best = "", None
        for key, (label, exec_line) in apps.items():
            if query in key or key in query:
                if best is None or len(key) < len(best_key):
                    best_key, best = key, (label, exec_line)
        if best is not None:
            match = best
    if match is None:
        return None
    label, exec_line = match
    cmd = shlex.split(field_strip(exec_line))
    if not cmd:
        return None
    return (label, cmd, desktop_unit(label))


# ---------------------------------------------------------------------------
# Scoped commands — a fixed, named table of commands the Quick Actions UI
# (and nothing else) can trigger, extending SYSTEM_ACTIONS' "name selects a
# hardcoded argv, never free text" guarantee to ops that don't fit that
# allowlist's shape (log tails, rebuilds, disk/memory checks). Every entry's
# argv is either fully hardcoded, or — for the one parameterized command,
# restart_service — built from a value validated against the real list of
# systemd --user units first, so a caller-supplied string can only ever
# SELECT an existing unit, never inject a flag, path, or second command.
# ---------------------------------------------------------------------------
NIXOS_CONFIG_DIR = os.path.expanduser("~/nixos-config")

SCOPED_COMMANDS = {
    "disk_usage": {
        "label": "Disk usage",
        "argv": ["df", "-h"],
        "timeout": 15,
    },
    "memory_usage": {
        "label": "Memory usage",
        "argv": ["free", "-h"],
        "timeout": 15,
    },
    "uptime": {
        "label": "Uptime",
        "argv": ["uptime"],
        "timeout": 10,
    },
    "tail_companion_log": {
        "label": "Companion log (last 100 lines)",
        "argv": ["journalctl", "--user", "-u", "perla-companion.service", "-n", "100", "--no-pager"],
        "timeout": 15,
    },
    "tail_t1_log": {
        "label": "Tier 1 server log (last 100 lines)",
        "argv": ["journalctl", "--user", "-u", "perla-t1.service", "-n", "100", "--no-pager"],
        "timeout": 15,
    },
    "rebuild_nixos": {
        "label": "Rebuild NixOS (nixos-rebuild switch)",
        # NOTE: this requires the user running perla-companion to have
        # passwordless sudo for exactly this command (e.g. via a
        # /etc/sudoers.d/ rule scoped to the nixos-rebuild binary and these
        # args) — nothing here can supply an interactive sudo password.
        "argv": ["sudo", "nixos-rebuild", "switch", "--flake", "."],
        "cwd": NIXOS_CONFIG_DIR,
        "timeout": 600,
    },
    "rebuild_home_manager": {
        "label": "Rebuild Home Manager (home-manager switch)",
        "argv": ["home-manager", "switch", "--flake", ".#thedreamdev"],
        "cwd": NIXOS_CONFIG_DIR,
        "timeout": 600,
    },
}

# systemd unit-name charset per systemd.unit(5): letters, digits, and
# ":-_.\@" — kept conservative here (no "\" or "@", since this tool never
# needs templated/instance units) so a name can't smuggle in path
# separators, spaces, or shell metacharacters, even though it's never
# passed through a shell either way (subprocess.run with a list, no
# shell=True).
_SERVICE_NAME_RE = re.compile(r"^[A-Za-z0-9:_.-]+$")


def _list_user_units():
    """Real, currently-known systemd --user unit names (with and without
    a trailing .service), for validating a restart target against
    something that actually exists rather than trusting the input."""
    try:
        result = subprocess.run(
            ["systemctl", "--user", "list-units", "--all", "--type=service",
             "--no-legend", "--plain", "--full"],
            capture_output=True, text=True, timeout=10
        )
    except Exception:
        return set()
    names = set()
    for line in result.stdout.splitlines():
        parts = line.split()
        if not parts:
            continue
        unit = parts[0]
        if unit.endswith(".service"):
            names.add(unit)
            names.add(unit[: -len(".service")])
    return names


def restart_named_service(name):
    """Restart exactly one systemd --user unit chosen by name — only if
    that name matches an existing unit. Returns (ok, message). This is
    the ONE parameterized scoped command: the argument SELECTS among
    real units, it never becomes part of a shell string or an arbitrary
    argv position."""
    raw = (name or "").strip()
    if not raw:
        return False, "No service name given."
    if not _SERVICE_NAME_RE.match(raw):
        return False, f"'{raw}' isn't a valid service name."

    unit = raw if raw.endswith(".service") else raw + ".service"
    known = _list_user_units()
    if unit not in known and raw not in known:
        return False, (
            f"'{raw}' doesn't match a known systemd --user service. "
            "Check the name with `systemctl --user list-units` first."
        )

    try:
        result = subprocess.run(
            ["systemctl", "--user", "restart", unit],
            capture_output=True, text=True, timeout=30
        )
    except subprocess.TimeoutExpired:
        return False, f"Restarting '{unit}' timed out."
    except Exception as e:
        return False, f"Couldn't restart '{unit}': {e}"

    if result.returncode != 0:
        stderr = (result.stderr or "").strip()
        return False, f"Restarting '{unit}' failed: {stderr[:300] or 'unknown error'}"
    return True, f"Restarted {unit}."


def status_named_service(name):
    """Show the runtime status of exactly one systemd --user unit chosen by
    name — only if that name matches an existing unit. Same trust model as
    restart_named_service: the argument SELECTS among real units, it never
    becomes part of a shell string or an arbitrary argv position.

    Returns (ok, output). Unlike restart, a non-zero systemctl exit isn't a
    failure: systemctl status returns non-zero for stopped/failed/inactive
    units, and that state IS the answer we're reporting rather than an error
    condition. ok is only False when the unit name is invalid/unknown or
    the check itself couldn't run."""
    raw = (name or "").strip()
    if not raw:
        return False, "No service name given."
    if not _SERVICE_NAME_RE.match(raw):
        return False, f"'{raw}' isn't a valid service name."

    unit = raw if raw.endswith(".service") else raw + ".service"
    known = _list_user_units()
    if unit not in known and raw not in known:
        return False, (
            f"'{raw}' doesn't match a known systemd --user service. "
            "Check the name with `systemctl --user list-units` first."
        )

    try:
        result = subprocess.run(
            ["systemctl", "--user", "status", unit],
            capture_output=True, text=True, timeout=30
        )
    except subprocess.TimeoutExpired:
        return False, f"Checking status of '{unit}' timed out."
    except Exception as e:
        return False, f"Couldn't check status of '{unit}': {e}"

    output = (result.stdout or "") + (("\n" + result.stderr) if result.stderr else "")
    output = output.strip() or f"'{unit}' returned no output."
    # Same payload cap as run_scoped_command — status shouldn't balloon HTTP.
    if len(output) > 20000:
        output = output[:20000] + "\n\n[... output truncated ...]"
    return True, output


def run_scoped_command(name):
    """Run exactly one fixed, pre-registered command by name. Returns
    (ok, output_or_error). No caller-supplied text ever becomes part of
    the argv for these — the name only selects an index into
    SCOPED_COMMANDS, whose argv lists are hardcoded above."""
    entry = SCOPED_COMMANDS.get(name)
    if entry is None:
        return False, f"'{name}' isn't a registered scoped command."

    cwd = entry.get("cwd")
    if cwd and not os.path.isdir(cwd):
        return False, f"Configured directory '{cwd}' doesn't exist."

    try:
        result = subprocess.run(
            entry["argv"], capture_output=True, text=True,
            timeout=entry.get("timeout", 30), cwd=cwd,
        )
    except subprocess.TimeoutExpired:
        return False, f"'{entry['label']}' timed out."
    except FileNotFoundError as e:
        return False, f"Command not found for '{entry['label']}': {e}"
    except Exception as e:
        return False, f"'{entry['label']}' failed to run: {e}"

    output = (result.stdout or "") + (("\n" + result.stderr) if result.stderr else "")
    output = output.strip() or "(no output)"
    # Cap what comes back over HTTP/into the UI — a runaway log tail or
    # rebuild output shouldn't balloon the response payload.
    if len(output) > 20000:
        output = output[:20000] + "\n\n[... output truncated ...]"
    return result.returncode == 0, output


def execute_system_action(action, target=None):
    """Execute one allowlisted system action. Returns (ok, message) — errors
    are phrased so the model can relay them to the user as-is. `target` is
    only meaningful for open_app / open_folder."""
    action = (action or "").strip().lower()
    if action not in SYSTEM_ACTIONS:
        return False, (
            f"'{action}' isn't a system action I'm allowed to run. I can: "
            "lock, shutdown, restart, suspend, mute, unmute, mute_mic, unmute_mic, "
            f"play_pause, next_track, prev_track, open_app ({APP_LABELS}), open_folder."
        )

    def run(cmd, timeout=5):
        subprocess.run(cmd, timeout=timeout)

    try:
        if action == "lock":
            run(["noctalia", "msg", "session", "lock"])
            return True, "Locked."
        if action == "unmute":
            run(["wpctl", "set-mute", "@DEFAULT_AUDIO_SINK@", "0"])
            return True, "Unmuted."
        if action == "mute":
            run(["wpctl", "set-mute", "@DEFAULT_AUDIO_SINK@", "1"])
            return True, "Muted."
        if action == "unmute_mic":
            run(["wpctl", "set-mute", "@DEFAULT_AUDIO_SOURCE@", "0"])
            return True, "Microphone unmuted."
        if action == "mute_mic":
            run(["wpctl", "set-mute", "@DEFAULT_AUDIO_SOURCE@", "1"])
            return True, "Microphone muted."
        if action == "play_pause":
            run(["playerctl", "play-pause"])
            return True, "Playback toggled."
        if action == "next_track":
            run(["playerctl", "next"])
            return True, "Next track."
        if action == "prev_track":
            run(["playerctl", "previous"])
            return True, "Previous track."
        if action == "suspend":
            run(["systemctl", "suspend"])
            return True, "Suspending."
        if action == "shutdown":
            run(["systemctl", "poweroff"])
            return True, "Shutting down."
        if action == "restart":
            run(["systemctl", "reboot"])
            return True, "Restarting."
        if action == "open_app":
            name = (target or "").strip().lower()
            if not name:
                return False, "open_app needs an app name."
            resolved = resolve_app_target(name)
            if resolved is None:
                return False, (
                    f"I couldn't find an app called '{name}' on this system. "
                    f"I can open: {APP_LABELS}."
                )
            label, cmd, unit = resolved
            run_detached(cmd, unit)
            return True, f"Opening {label}."
        if action == "open_folder":
            path = (target or "").strip()
            if not path:
                return False, "open_folder needs a folder path."
            path = os.path.expanduser(os.path.expandvars(path))
            if not os.path.isdir(path):
                return False, f"'{path}' doesn't exist or isn't a folder."
            unit = "perla-folder-" + re.sub(r"[^a-z0-9]+", "-", path.lower()).strip("-")[:50]
            run_detached(["nautilus", path], unit)
            return True, f"Opening {path}."
    except Exception as e:
        print(f"ERROR: system action '{action}' failed: {e}", flush=True)
        return False, f"Couldn't run '{action}', try again."

    return False, f"Couldn't run '{action}'."
