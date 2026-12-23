#!/usr/bin/env bash
# Architecture test for the daemon split.
#
# The daemon is being moved out of one file into daemon/asuna_companion/. This
# test is what keeps a series of "extract module X" commits honest:
#
#   1. EXPECTED pins a few sentinel definitions to the module that owns them,
#      so a later task cannot quietly move (or lose) them.
#   2. Every top-level definition must appear EXACTLY ONCE across the package.
#      A split that copies a function instead of moving it leaves two copies
#      that drift apart; this fails on the duplicate, not months later.
#   3. Relative imports may only follow ALLOWED_IMPORTS edges, which encodes
#      the layering: a low-level module must not reach up into the web layer
#      just because the import happens to work at runtime.
#   4. LOCAL_TOKEN / ELEVATE_TOKEN are rebindable (SIGHUP re-reads them), so
#      outside auth.py they may only be read as auth.LOCAL_TOKEN /
#      auth.ELEVATE_TOKEN -- never bare, never imported by value, and
#      `from .auth import *` is banned outright.
#   5. The package entrypoint (`from asuna_companion.main import main`) must
#      import with PYTHONPATH=daemon, which is the launcher's half of the
#      contract and catches a module that only imports when the cwd happens to
#      contain the package -- or a broken submodule/name that importing the
#      empty package would never touch.
#   6. The split is finished: daemon.py is gone and no `# transitional` star
#      import is left behind anywhere.
#   7. The rebrand is complete here: the legacy env prefix, package name and
#      display name survive nowhere under daemon/.
#
# EXPECTED and ALLOWED_IMPORTS pin the final layout. An empty
# ALLOWED_IMPORTS entry means "this module has no relative imports at all".
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$HERE/.." && pwd)"

exec python3 - "$REPO" <<'PY'
import ast
import os
import subprocess
import sys
from pathlib import Path

repo = Path(sys.argv[1])
pkg = repo / "daemon" / "asuna_companion"

EXPECTED = {
    "config": ["PORT", "OPENCODE_AUTH", "ASUNA_FILES_DIR"],
    "settings": ["RuntimeSettings", "runtime_settings"],
    "auth": ["SessionTokenStore", "LOCAL_TOKEN"],
    "sessions": ["SessionManager", "session_mgr"],
    "uploads": ["build_opencode_body", "attachment_manifest_line", "decode_upload_images"],
    "speech": ["transcribe_audio", "clean_transcript"],
    "clips": ["extract_reaction", "resolve", "CLIPS"],
    "transfer": ["resolve_send_file", "stage_file_for_sending"],
    "drive": ["drive_list", "drive_save_upload", "_drive_resolve"],
    "system": ["execute_system_action", "resolve_app_target", "capture_screenshot"],
    "history": ["log_request", "get_history_for_day", "log_memory_mismatch"],
    "morning": ["build_greeting_prompt", "delivery_decision"],
    "reminders": ["get_reminders", "_append_reminder", "_cancel_reminder"],
    "turns": ["_Turn", "run_opencode_turn", "_wait_session_idle"],
    "conversation": ["process_message", "is_memory_worthy"],
    "web": ["CompanionHandler"],
    "main": ["main"],
}
ALLOWED_IMPORTS = {
    "config": [],
    # The runtime settings overlay reads the Nix-provided defaults from config.
    "settings": ["config"],
    "auth": ["config"],
    "sessions": ["config", "auth", "settings"],
    # R7: read_persona/_persona_marker stayed in sessions; uploads imports them.
    "uploads": ["config", "sessions"],
    "speech": ["config", "settings"],
    "clips": ["config"],
    "transfer": ["config"],
    # R4: the plan listed only config, but drive's add-to-chat extension check
    # reads the upload extension tables, and uploads is extracted before drive
    # in the dependency order, so drive -> uploads is a downward edge.
    "drive": ["config", "uploads"],
    "system": ["config"],
    "history": ["config"],
    # The morning greeting reads nothing from the package: the job around it
    # gathers the stamp and the daemon's answer.
    "morning": [],
    "reminders": ["config"],
    # R4: the plan listed config/sessions/uploads, but the reply parser's
    # send_file fallback reads the last-staged record transfer.py owns, and
    # transfer is extracted before turns, so turns -> transfer is downward.
    "turns": ["config", "sessions", "uploads", "transfer"],
    # R4: the plan listed config/turns/uploads/speech/reminders/system/history,
    # but process_message resolves each tier's session through the shared
    # session_mgr singleton that sessions.py owns, so conversation -> sessions
    # is a downward edge.
    "conversation": [
        "config", "turns", "uploads", "clips", "reminders", "system",
        "history", "sessions", "settings",
    ],
    # web is the top of the graph: the handler routes into every domain module.
    "web": [
        "auth", "config", "conversation", "drive", "history", "reminders",
        "clips", "speech", "system", "transfer", "turns", "uploads",
        "sessions", "settings",
    ],
    # main only wires the handler to the server and loads the tokens.
    "main": ["auth", "config", "web"],
}

failures = 0


def check(good, name, detail=""):
    global failures
    if good:
        print(f"PASS {name}")
    else:
        failures += 1
        print(f"FAIL {name}" + (f" {detail}" if detail else ""))


modules = {}
for path in sorted(pkg.glob("*.py")):
    if path.name == "__init__.py":
        continue
    modules[path.stem] = ast.parse(path.read_text(), filename=str(path))


def top_level_defs(tree):
    """Names bound at the top level: functions, classes AND assignments.

    The env constants are assignments, so a sentinel like PORT can only be
    pinned to its module if plain module-level assignments count as
    definitions here.
    """
    for node in tree.body:
        if isinstance(node, (ast.FunctionDef, ast.AsyncFunctionDef, ast.ClassDef)):
            yield node.name
        elif isinstance(node, ast.Assign):
            for target in node.targets:
                if isinstance(target, ast.Name):
                    yield target.id
        elif isinstance(node, ast.AnnAssign) and isinstance(node.target, ast.Name):
            yield node.target.id


# 1. Each sentinel is defined at the top level of the module that owns it.
for module, sentinels in EXPECTED.items():
    tree = modules.get(module)
    if tree is None:
        check(False, f"module {module} exists", f"{module}.py is missing")
        continue
    defined = set(top_level_defs(tree))
    for sentinel in sentinels:
        check(sentinel in defined, f"{sentinel} is defined in {module}.py")

# 2. No top-level definition exists in two modules (or twice in one).
owners = {}
for module, tree in modules.items():
    for name in top_level_defs(tree):
        owners.setdefault(name, []).append(module)
for name, where in sorted(owners.items()):
    check(len(where) == 1, f"top-level definition {name} appears exactly once",
          f"defined in: {', '.join(where)}")

# 3. Relative imports stay inside the allowed edges for their module.
for module, tree in modules.items():
    allowed = set(ALLOWED_IMPORTS.get(module, []))
    for node in ast.walk(tree):
        if not isinstance(node, ast.ImportFrom) or not node.level:
            continue
        targets = [node.module] if node.module else [a.name for a in node.names]
        for target in targets:
            root = target.split(".")[0]
            check(root in allowed, f"{module}.py may import .{root}",
                  f"allowed from {module}: {sorted(allowed) or 'none'}")

# 4. LOCAL_TOKEN / ELEVATE_TOKEN are REBINDABLE: load_tokens() reassigns them on
# SIGHUP. Outside auth.py they may therefore only be read through the module --
# auth.LOCAL_TOKEN, never a bare name and never imported by value, because a
# by-value binding keeps the pre-reload string forever. `from .auth import *`
# would copy them by value too, so it is banned outright.
TOKENS = {"LOCAL_TOKEN", "ELEVATE_TOKEN"}
token_violations = []
for module, tree in modules.items():
    if module == "auth":
        continue
    for node in ast.walk(tree):
        if isinstance(node, ast.Name) and node.id in TOKENS:
            token_violations.append(f"{module}.py:{node.lineno} bare {node.id}")
        elif isinstance(node, ast.ImportFrom) and node.module == "auth":
            for alias in node.names:
                if alias.name == "*":
                    token_violations.append(f"{module}.py:{node.lineno} from .auth import *")
                elif alias.name in TOKENS:
                    token_violations.append(f"{module}.py:{node.lineno} from .auth import {alias.name}")
check(not token_violations,
      "LOCAL_TOKEN/ELEVATE_TOKEN are auth-qualified outside auth.py",
      "; ".join(token_violations))

# 5. The package entrypoint imports with PYTHONPATH=daemon (bytecode off so the
# check does not leave __pycache__ in the working tree). Importing
# asuna_companion.main pulls in web and every domain module, so a broken
# submodule import -- or a missing name in a `from .x import y` -- fails here;
# importing the empty package alone would not.
env = dict(os.environ, PYTHONPATH="daemon", PYTHONDONTWRITEBYTECODE="1")
proc = subprocess.run([sys.executable, "-c", "from asuna_companion.main import main"],
                      cwd=repo, env=env, capture_output=True, text=True)
check(proc.returncode == 0, "from asuna_companion.main import main succeeds with PYTHONPATH=daemon",
      proc.stderr.strip())

# 6. The transitional bridge is gone. daemon.py was the catch-all that
# re-exported every extracted module through star imports; keeping it (or any
# `# transitional` star import) would shadow the explicit imports the split
# relies on and hide a missing name behind a wildcard.
check(not (pkg / "daemon.py").exists(), "daemon.py is deleted")
transitional = []
for path in sorted(pkg.glob("*.py")):
    for lineno, line in enumerate(path.read_text().splitlines(), start=1):
        stripped = line.strip()
        if stripped.startswith("from ") and " import *" in stripped and "transitional" in stripped:
            transitional.append(f"{path.name}:{lineno}")
check(not transitional, "no transitional star imports remain", "; ".join(transitional))

# 7. The rebrand is complete in daemon/: the old product name survives nowhere
# -- not in an env prefix, an import, a path, a comment or a display string.
# Bytecode caches are skipped: they are build artifacts, not source, and a
# stale .pyc from before the rename would fail this on its embedded strings.
legacy = []
for path in sorted((repo / "daemon").rglob("*")):
    if not path.is_file() or "__pycache__" in path.parts:
        continue
    try:
        text = path.read_text()
    except UnicodeDecodeError:
        continue
    for lineno, line in enumerate(text.splitlines(), start=1):
        for needle in ("PERLA_", "perla_companion", "Perla"):
            if needle in line:
                legacy.append(f"{path.relative_to(repo)}:{lineno} contains {needle}")
        # The three needles above are the specific old spellings; a bare
        # `perla` in any casing catches the leftovers they miss (PerlaTTS,
        # perla.env, ...). One entry per line, not one per needle.
        if "perla" in line.lower() and not any(
                needle in line for needle in ("PERLA_", "perla_companion", "Perla")):
            legacy.append(f"{path.relative_to(repo)}:{lineno} contains perla (case-insensitive)")
check(not legacy, "no legacy Perla names remain under daemon/", "; ".join(legacy[:10]))

print(f"\n{len(modules)} module(s) checked")
sys.exit(1 if failures else 0)
PY
