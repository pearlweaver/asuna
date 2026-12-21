"""File transfer: resolving, staging and listing files, plus the last-staged tracker.

The send_file / list_files MCP tools (perla-file-mcp.py) proxy into here, same
"daemon does the work, MCP server just proxies" split as view_screen and
system_action. This module NEVER touches paths outside the allowlisted roots
below, regardless of what a caller (model or user) provides as input.

It also owns the last-staged-file tracker, the schema-independent fallback for
detecting a successful send_file call (see the comment above the state). That
state is mutable, so it lives here with the only functions that touch it.
"""
import os
import threading
import time
import uuid

from .config import (
    MAX_FUZZY_CANDIDATES,
    MAX_SEND_FILE_BYTES,
    PERLA_EXTRA_SEARCH_DIRS,
    PERLA_FILES_DIR,
    PERLA_SENT_FILES_DIR,
)


# ---------------------------------------------------------------------------
# File transfer — resolving, staging, and listing files for the send_file /
# list_files MCP tools (perla-file-mcp.py). All real logic lives here, same
# "daemon does the work, MCP server just proxies" split as view_screen and
# system_action. NEVER touches paths outside the allowlisted roots below,
# regardless of what a caller (model or user) provides as input.
# ---------------------------------------------------------------------------
def _send_file_search_roots():
    """Allowlisted roots, existing directories only, de-duplicated by real
    path. PERLA_FILES_DIR is always included (it's the default output dir
    as well as a search root) alongside any configured extras."""
    roots = [PERLA_FILES_DIR] + PERLA_EXTRA_SEARCH_DIRS
    seen = set()
    out = []
    for r in roots:
        rp = os.path.realpath(r)
        if rp not in seen and os.path.isdir(rp):
            seen.add(rp)
            out.append(rp)
    return out


def _is_within_roots(path, roots):
    rp = os.path.realpath(path)
    for root in roots:
        try:
            if os.path.commonpath([rp, root]) == root:
                return True
        except ValueError:
            continue
    return False


def resolve_send_file(query):
    """Resolve a filename/path query to exactly one file, a list of
    candidates, or an error. See module docstring in perla-file-mcp.py
    for the user-facing contract. Matching order: exact path under a
    root -> exact filename (case-insensitive) anywhere under the roots
    -> fuzzy substring match. Ambiguous results (0 or 2+ hits) are
    returned as `candidates`, never guessed."""
    query = (query or "").strip()
    if not query:
        return {"error": "no filename or path given"}
    if ".." in query.replace("\\", "/").split("/"):
        return {"error": "invalid path"}

    roots = _send_file_search_roots()
    if not roots:
        return {"error": "no search directories are configured or exist"}

    expanded = os.path.expanduser(query)
    check_paths = []
    if os.path.isabs(expanded):
        check_paths.append(expanded)
    else:
        check_paths.extend(os.path.join(root, expanded) for root in roots)
    for p in check_paths:
        if os.path.isfile(p) and _is_within_roots(p, roots):
            return {"match": os.path.realpath(p)}

    query_lower = os.path.basename(query).lower()
    exact_name_hits = []
    substring_hits = []
    for root in roots:
        for dirpath, dirnames, filenames in os.walk(root):
            dirnames[:] = [d for d in dirnames if not d.startswith(".")]
            for fname in filenames:
                if fname.startswith("."):
                    continue
                fname_lower = fname.lower()
                full = os.path.join(dirpath, fname)
                if fname_lower == query_lower:
                    exact_name_hits.append(full)
                elif query_lower in fname_lower:
                    substring_hits.append(full)

    if len(exact_name_hits) == 1:
        return {"match": os.path.realpath(exact_name_hits[0])}
    if len(exact_name_hits) > 1:
        names = [os.path.basename(p) for p in exact_name_hits[:MAX_FUZZY_CANDIDATES]]
        return {
            "candidates": names,
            "note": f"{len(exact_name_hits)} files are named exactly '{os.path.basename(query)}' in different folders.",
        }

    if len(substring_hits) == 1:
        return {"match": os.path.realpath(substring_hits[0])}
    if len(substring_hits) == 0:
        return {"candidates": [], "note": f"No file matching '{query}' was found."}

    truncated = len(substring_hits) > MAX_FUZZY_CANDIDATES
    shown = substring_hits[:MAX_FUZZY_CANDIDATES]
    names = [os.path.basename(p) for p in shown]
    note = f"No exact match for '{query}', but found {len(substring_hits)} similarly named file(s)."
    if truncated:
        note += f" Showing the first {MAX_FUZZY_CANDIDATES}."
    return {"candidates": names, "note": note}


def stage_file_for_sending(abs_path):
    """Copy an already-resolved, already-validated absolute path into the
    sent-files serve directory under a random id. Returns
    (file_id, filename, error)."""
    try:
        size = os.path.getsize(abs_path)
    except OSError as e:
        return None, None, f"couldn't read '{abs_path}': {e}"
    if size > MAX_SEND_FILE_BYTES:
        return None, None, (
            f"'{os.path.basename(abs_path)}' is too large to send "
            f"(max {MAX_SEND_FILE_BYTES // (1024 * 1024)}MB)"
        )

    os.makedirs(PERLA_SENT_FILES_DIR, exist_ok=True)
    file_id = uuid.uuid4().hex
    filename = os.path.basename(abs_path)
    dest_dir = os.path.join(PERLA_SENT_FILES_DIR, file_id)
    os.makedirs(dest_dir, exist_ok=True)
    dest_path = os.path.join(dest_dir, filename)
    try:
        with open(abs_path, "rb") as src, open(dest_path, "wb") as dst:
            dst.write(src.read())
    except OSError as e:
        return None, None, f"couldn't stage '{filename}' for sending: {e}"
    return file_id, filename, None


# ---------------------------------------------------------------------------
# Last-staged-file tracker — a fallback path for detecting a successful
# send_file call that does NOT depend on parsing OpenCode's tool-result
# JSON shape (which varies across server versions/fields and isn't
# reliably documented; see call_opencode's primary extraction attempt).
#
# handle_internal_send_file runs IN-PROCESS in this same daemon, mid-
# request, when the MCP server calls back into it — so recording "a file
# was just staged for tier N" here and reading it back in call_opencode
# right after the OpenCode round-trip completes is a schema-independent
# way to notice the send happened, even if the tool-result parsing above
# comes up empty. Keyed by tier (not by session/request id) since only
# one turn is ever in flight per tier at a time in this daemon's model.
# A short TTL guards against a stale entry from an earlier turn leaking
# into a later one if a response is ever somehow not consumed.
# ---------------------------------------------------------------------------
_LAST_STAGED_LOCK = threading.Lock()
_LAST_STAGED_BY_TIER = {}  # tier -> (file_id, filename, staged_at_epoch)
_LAST_STAGED_TTL_SECONDS = 60


def _record_staged_file(tier, file_id, filename):
    with _LAST_STAGED_LOCK:
        _LAST_STAGED_BY_TIER[tier] = (file_id, filename, time.time())


def _pop_recently_staged_file(tier):
    """Consume (and clear) the most recent staged-file record for this
    tier, if any and if still fresh. Returns {"id", "filename"} or None."""
    with _LAST_STAGED_LOCK:
        entry = _LAST_STAGED_BY_TIER.pop(tier, None)
    if entry is None:
        return None
    file_id, filename, staged_at = entry
    if time.time() - staged_at > _LAST_STAGED_TTL_SECONDS:
        return None
    return {"id": file_id, "filename": filename}


def list_files_in(subdir=None):
    """Directory listing for list_files — restricted to the same
    allowlisted roots as resolve_send_file. Omitted `subdir` lists
    PERLA_FILES_DIR (the default directory) non-recursively. Returns
    (entries, error); entries is [{"name", "is_dir"}, ...]."""
    roots = _send_file_search_roots()
    if not roots:
        return None, "no search directories are configured or exist"

    target = PERLA_FILES_DIR
    if subdir:
        if ".." in subdir.replace("\\", "/").split("/"):
            return None, "invalid path"
        expanded_sub = os.path.expanduser(subdir)
        candidate = expanded_sub if os.path.isabs(expanded_sub) else os.path.join(PERLA_FILES_DIR, expanded_sub)
        if not _is_within_roots(candidate, roots):
            return None, f"'{subdir}' is outside the folders I'm allowed to look in"
        target = candidate

    if not os.path.isdir(target):
        return None, f"'{target}' doesn't exist or isn't a folder"

    try:
        entries = []
        for name in sorted(os.listdir(target)):
            if name.startswith("."):
                continue
            full = os.path.join(target, name)
            entries.append({"name": name, "is_dir": os.path.isdir(full)})
        return entries, None
    except OSError as e:
        return None, f"couldn't list '{target}': {e}"
