"""Drive: the full filesystem browser rooted at $HOME.

Lists, creates, trashes/restores, copies, moves, uploads, downloads and
views files under DRIVE_ROOT, always through _drive_resolve -- the single
choke point that enforces the sensitive-path denylist and keeps every
resolved path inside the root. The add-to-chat extension check reads the
upload extension tables from uploads.py (R4: a downward edge the plan did
not list; uploads is extracted before drive in the dependency order).
"""
import os
from datetime import datetime
from urllib.parse import quote, unquote

from .uploads import DOCUMENT_UPLOAD_EXTENSIONS, TEXT_UPLOAD_EXTENSIONS


# ---------------------------------------------------------------------------
# Drive — a full filesystem browser rooted at $HOME (view/download/upload/
# create folders/delete + hand a file to the chat), NOT scoped to
# PERLA_FILES_DIR. It enforces a denylist of sensitive subpaths (keys,
# secrets, credential stores, browser profiles) that the rest of this
# config already treats as off-limits elsewhere (see fs_read_exclude_paths
# in perla-config.nix). The denylist comes from PERLA_FS_READ_EXCLUDE
# (colon-separated, relative to $HOME) so it stays in sync with that one
# Nix-side list instead of two copies drifting apart; a hardcoded fallback
# covers the case where the env var isn't set, so this is never silently
# unprotected.
#
# Hidden files (dotfiles) are excluded from listings BY DEFAULT, same
# convention as send_file/list_files elsewhere in this daemon, but this is
# now a per-request toggle (`hidden=1`) rather than unconditional — the
# person can choose to see dotfiles in the UI. The exclusion denylist
# above is separate and always enforced regardless of the hidden-files
# toggle: a dotfile the person chooses to reveal is still just a normal
# file, but a path on the denylist is never listed or reachable no matter
# what, since that list exists for a different reason (secrets/keys, not
# just visual clutter).
# ---------------------------------------------------------------------------
DRIVE_ROOT = os.path.expanduser("~")
MAX_DRIVE_UPLOAD_BYTES = 100 * 1024 * 1024

_DRIVE_EXCLUDE_DEFAULT = (
    ".ssh:.gnupg:.config/sops:.config/opencode:.password-store:"
    ".local/share/keyrings:.mozilla:.env:.envrc:"
    ".local/share/Trash:"
    "Documents/Obsidian/PerlaNew/Memory/Long-Term"
)


def _drive_add_to_chat_extensions():
    # Computed lazily (not a module-level constant) so it always reads the
    # current upload extension tables, which are imported from uploads.py
    # and are static after import.
    return TEXT_UPLOAD_EXTENSIONS | DOCUMENT_UPLOAD_EXTENSIONS | {".png", ".jpg", ".jpeg"}


def _drive_exclude_roots():
    """Realpath'd, existing-only absolute paths under $HOME that Drive
    must never list, read, upload into, or delete — computed fresh (not
    cached at import time) so a change to the env var takes effect on
    the next call without a daemon restart."""
    raw = os.environ.get("PERLA_FS_READ_EXCLUDE", _DRIVE_EXCLUDE_DEFAULT)
    home = os.path.realpath(os.path.expanduser("~"))
    out = []
    for rel in raw.split(":"):
        rel = rel.strip()
        if not rel:
            continue
        out.append(os.path.realpath(os.path.join(home, rel)))
    return out


def _drive_is_excluded(real_path):
    """True if real_path is inside (or equal to) any excluded root."""
    for excluded in _drive_exclude_roots():
        try:
            if os.path.commonpath([real_path, excluded]) == excluded:
                return True
        except ValueError:
            continue
    return False


def _drive_root_real():
    os.makedirs(DRIVE_ROOT, exist_ok=True)
    return os.path.realpath(DRIVE_ROOT)


def _drive_resolve(rel_path, must_exist=True, allow_root=True):
    """Resolve a client-supplied relative path (forward-slash separated,
    e.g. "reports/q3" or "" for the root) to an absolute path guaranteed
    to live inside DRIVE_ROOT. Returns (abs_path, error) — abs_path is
    None on any validation failure. `must_exist` additionally requires
    the resolved path to already exist on disk. Never follows a resolved
    path outside the root, even via symlinks (realpath + commonpath).
    Also rejects anything inside an excluded path (see
    _drive_exclude_roots) — this is the single choke point every Drive
    operation (list/mkdir/delete/upload/download) resolves through, so
    the exclusion only needs to be enforced here, once. Deliberately does
    NOT reject a path merely for having a dotfile component — the hidden-
    files toggle is a listing-time display choice (see drive_list), not a
    path-validity rule, so a person who knows the exact path to a visible
    dotfile they've chosen to reveal can still act on it directly."""
    root = _drive_root_real()
    rel_path = (rel_path or "").strip().strip("/")
    if rel_path in ("", "."):
        if not allow_root:
            return None, "no path given"
        return root, None
    parts = [p for p in rel_path.split("/") if p not in ("", ".")]
    if any(p == ".." for p in parts) or any("\\" in p for p in parts):
        return None, "invalid path"
    candidate = os.path.join(root, *parts)
    real_candidate = os.path.realpath(candidate)
    try:
        if os.path.commonpath([real_candidate, root]) != root:
            return None, "invalid path"
    except ValueError:
        return None, "invalid path"
    if _drive_is_excluded(real_candidate):
        return None, "this path isn't accessible"
    if must_exist and not os.path.exists(real_candidate):
        return None, "not found"
    return real_candidate, None


def _drive_rel(abs_path):
    root = _drive_root_real()
    rel = os.path.relpath(os.path.realpath(abs_path), root)
    return "" if rel == "." else rel.replace(os.sep, "/")


def drive_list(rel_path="", show_hidden=False):
    """List one directory's immediate children. Returns (result, error);
    result is {"path": rel, "entries": [{"name","is_dir","size","modified"}]}
    sorted folders-first then alphabetically (case-insensitive). Dotfiles
    are hidden unless show_hidden is true (a per-request UI toggle) — but
    the exclusion denylist (_drive_exclude_roots) always applies
    regardless of show_hidden, since that list exists to keep secrets/
    keys unreachable, not just visually declutter the listing."""
    abs_path, error = _drive_resolve(rel_path, must_exist=True)
    if error:
        return None, error
    if not os.path.isdir(abs_path):
        return None, "not a folder"
    entries = []
    try:
        with os.scandir(abs_path) as it:
            for de in it:
                if de.name.startswith(".") and not show_hidden:
                    continue
                full_real = os.path.realpath(os.path.join(abs_path, de.name))
                if _drive_is_excluded(full_real):
                    continue
                try:
                    stat = de.stat(follow_symlinks=True)
                except OSError:
                    continue
                is_dir = de.is_dir(follow_symlinks=True)
                entries.append({
                    "name": de.name,
                    "is_dir": is_dir,
                    "is_hidden": de.name.startswith("."),
                    "size": None if is_dir else stat.st_size,
                    "modified": datetime.fromtimestamp(stat.st_mtime).isoformat(timespec="seconds"),
                })
    except OSError as e:
        return None, f"couldn't list folder: {e}"
    entries.sort(key=lambda e: (not e["is_dir"], e["name"].lower()))
    return {"path": _drive_rel(abs_path), "entries": entries}, None


def drive_mkdir(parent_rel, name):
    name = (name or "").strip()
    if not name or "/" in name or "\\" in name or name in (".", ".."):
        return False, "invalid folder name"
    parent_abs, error = _drive_resolve(parent_rel, must_exist=True)
    if error:
        return False, error
    if not os.path.isdir(parent_abs):
        return False, "parent is not a folder"
    target = os.path.join(parent_abs, name)
    if os.path.exists(target):
        return False, f"'{name}' already exists here"
    try:
        os.makedirs(target)
    except OSError as e:
        return False, f"couldn't create folder: {e}"
    return True, _drive_rel(target)


def _drive_trash_candidates():
    """Absolute paths for the freedesktop.org system trash, all under
    $HOME/.local/share/Trash — the 'files' directory (actual moved items),
    the 'info' directory (.trashinfo metadata), and the enclosing root.
    Computed fresh on every call like _drive_exclude_roots, so no daemon
    restart is needed to pick up anything that changes. DRIVE_ROOT is our
    $HOME, so every Drive item shares this one home-filesystem trash."""
    home = os.path.realpath(os.path.expanduser("~"))
    trash_root = os.path.join(home, ".local", "share", "Trash")
    return trash_root, os.path.join(trash_root, "files"), os.path.join(trash_root, "info")


def drive_delete(rel_path):
    """Move a file or folder into the system trash (~/.local/share/Trash,
    freedesktop spec) instead of permanently deleting it, so BOTH Perla's
    Undo and the OS file manager's Trash can bring it back. Returns
    (ok, detail): on success detail is a {"trash_name", "name", "path"}
    dict the undo popup needs to restore it; on failure it's an error
    string (same shape every other drive_* returns)."""
    abs_path, error = _drive_resolve(rel_path, must_exist=True, allow_root=False)
    if error:
        return False, error
    if os.path.realpath(abs_path) == _drive_root_real():
        return False, "can't delete the root folder"
    original_real = os.path.realpath(abs_path)
    _, files_dir, info_dir = _drive_trash_candidates()
    try:
        os.makedirs(files_dir, exist_ok=True)
        os.makedirs(info_dir, exist_ok=True)
    except OSError as e:
        return False, f"couldn't prepare the trash: {e}"

    # Dedupe a colliding name the same way an upload/copy would, so two
    # same-named items trashed over time each keep their own entry.
    trash_name = os.path.basename(_drive_unique_dest(files_dir, os.path.basename(original_real)))
    try:
        import shutil as _shutil
        _shutil.move(original_real, os.path.join(files_dir, trash_name))
    except OSError as e:
        return False, f"couldn't move to trash: {e}"

    # The .trashinfo file is what makes a trashed item restorable (by
    # Perla's undo AND by the file manager). Path must be the URL-encoded
    # absolute original location per the spec.
    try:
        with open(os.path.join(info_dir, trash_name + ".trashinfo"), "w", encoding="utf-8") as f:
            f.write("[Trash Info]\n")
            f.write("Path=" + quote(original_real) + "\n")
            f.write("DeletionDate=" + datetime.now().strftime("%Y-%m-%dT%H:%M:%S") + "\n")
    except OSError as e:
        # The item is already safely in the trash — the delete succeeded;
        # surface only that the metadata write failed (restore-from-OS-trash
        # needs it, Perla's undo does not since it re-resolves anyway).
        return True, {
            "trash_name": trash_name,
            "name": os.path.basename(original_real),
            "path": rel_path,
            "info_warning": str(e),
        }
    return True, {
        "trash_name": trash_name,
        "name": os.path.basename(original_real),
        "path": rel_path,
    }


def drive_restore(trash_name):
    """Bring a trashed item back to its original location (the Path from
    its .trashinfo), deduping if something new now sits at that exact
    spot. Returns (new_rel_path, error). Validation uses _drive_resolve
    on the restored location's parent, so the exclusion denylist and
    traversal protection apply to the destination just like any other
    Drive target. The .trashinfo is removed once the move succeeds."""
    trash_name = (trash_name or "").strip()
    if not trash_name or "/" in trash_name or "\\" in trash_name or trash_name in (".", ".."):
        return None, "invalid trash name"
    files_path = os.path.join(_drive_trash_candidates()[1], trash_name)
    info_path = os.path.join(_drive_trash_candidates()[2], trash_name + ".trashinfo")
    if not os.path.exists(files_path):
        return None, "that item isn't in the trash"
    if not os.path.exists(info_path):
        return None, "missing trash metadata for that item"
    try:
        with open(info_path, encoding="utf-8") as f:
            info = f.read()
    except OSError as e:
        return None, f"couldn't read trash metadata: {e}"
    original_abs = None
    for line in info.splitlines():
        if line.startswith("Path="):
            original_abs = unquote(line[len("Path="):].strip())
            break
    if not original_abs:
        return None, "trash metadata has no original path"

    parent_abs, error = _drive_resolve(
        os.path.dirname(os.path.relpath(original_abs, _drive_root_real())),
        must_exist=True,
    )
    if error:
        return None, error
    dest = _drive_unique_dest(parent_abs, os.path.basename(original_abs))
    try:
        import shutil as _shutil
        _shutil.move(files_path, dest)
    except OSError as e:
        return None, f"couldn't restore: {e}"
    try:
        os.remove(info_path)
    except OSError:
        pass
    return _drive_rel(dest), None


def drive_save_upload(parent_rel, filename, raw_bytes):
    """Write raw bytes as a new file under parent_rel. Auto-dedupes a
    colliding filename ("photo.png" -> "photo (1).png") rather than
    silently overwriting — an upload should never clobber an existing
    file without the person explicitly deleting it first."""
    parent_abs, error = _drive_resolve(parent_rel, must_exist=True)
    if error:
        return None, error
    if not os.path.isdir(parent_abs):
        return None, "target is not a folder"
    if len(raw_bytes) > MAX_DRIVE_UPLOAD_BYTES:
        return None, f"file too large (max {MAX_DRIVE_UPLOAD_BYTES // (1024 * 1024)}MB)"

    safe_name = os.path.basename((filename or "upload").strip()) or "upload"
    if safe_name in (".", ".."):
        safe_name = "upload"

    base, ext = os.path.splitext(safe_name)
    candidate = safe_name
    n = 1
    while os.path.exists(os.path.join(parent_abs, candidate)):
        candidate = f"{base} ({n}){ext}"
        n += 1

    dest = os.path.join(parent_abs, candidate)
    real_dest = os.path.realpath(dest)
    root = _drive_root_real()
    try:
        if os.path.commonpath([real_dest, root]) != root:
            return None, "invalid path"
    except ValueError:
        return None, "invalid path"

    try:
        with open(dest, "wb") as f:
            f.write(raw_bytes)
    except OSError as e:
        return None, f"couldn't save file: {e}"
    return _drive_rel(dest), None


def _drive_unique_dest(parent_abs, filename):
    """Same collision-dedupe drive_save_upload already used inline
    ("photo.png" -> "photo (1).png"), factored out so copy/move share it
    instead of duplicating the loop a third time. Works for directories
    too (no extension to preserve, the "(n)" suffix just goes on the
    whole name)."""
    safe_name = os.path.basename((filename or "item").strip()) or "item"
    if safe_name in (".", ".."):
        safe_name = "item"
    base, ext = os.path.splitext(safe_name)
    candidate = safe_name
    n = 1
    while os.path.exists(os.path.join(parent_abs, candidate)):
        candidate = f"{base} ({n}){ext}"
        n += 1
    return os.path.join(parent_abs, candidate)


def drive_copy(src_rel, dest_parent_rel):
    """Copy a file or folder (recursively) into dest_parent_rel, deduping
    a colliding name the same way an upload would. Returns (new_rel_path,
    error). Both source and destination parent are resolved through
    _drive_resolve, so the exclusion denylist and traversal protection
    apply to each end independently — copying FROM or INTO an excluded
    path is rejected either way."""
    src_abs, error = _drive_resolve(src_rel, must_exist=True, allow_root=False)
    if error:
        return None, error
    dest_parent_abs, error = _drive_resolve(dest_parent_rel, must_exist=True)
    if error:
        return None, error
    if not os.path.isdir(dest_parent_abs):
        return None, "destination is not a folder"

    real_src = os.path.realpath(src_abs)
    if os.path.commonpath([real_src, dest_parent_abs]) == real_src:
        return None, "can't copy a folder into itself"

    dest = _drive_unique_dest(dest_parent_abs, os.path.basename(src_abs))
    try:
        if os.path.isdir(src_abs) and not os.path.islink(src_abs):
            import shutil as _shutil
            _shutil.copytree(src_abs, dest)
        else:
            import shutil as _shutil
            _shutil.copy2(src_abs, dest)
    except OSError as e:
        return None, f"couldn't copy: {e}"
    return _drive_rel(dest), None


def drive_move(src_rel, dest_parent_rel):
    """Move (rename, if dest_parent_rel is the same folder) a file or
    folder into dest_parent_rel, deduping a colliding name. Returns
    (new_rel_path, error). Same dual-resolve safety as drive_copy."""
    src_abs, error = _drive_resolve(src_rel, must_exist=True, allow_root=False)
    if error:
        return None, error
    if os.path.realpath(src_abs) == _drive_root_real():
        return None, "can't move the root folder"
    dest_parent_abs, error = _drive_resolve(dest_parent_rel, must_exist=True)
    if error:
        return None, error
    if not os.path.isdir(dest_parent_abs):
        return None, "destination is not a folder"

    real_src = os.path.realpath(src_abs)
    if real_src == dest_parent_abs or os.path.commonpath([real_src, dest_parent_abs]) == real_src:
        return None, "can't move a folder into itself"

    dest = _drive_unique_dest(dest_parent_abs, os.path.basename(src_abs))
    try:
        import shutil as _shutil
        _shutil.move(src_abs, dest)
    except OSError as e:
        return None, f"couldn't move: {e}"
    return _drive_rel(dest), None


def drive_read_for_download(rel_path):
    """Resolve + validate a path for download, returning (abs_path,
    filename, error). Only ever serves a file that already exists inside
    DRIVE_ROOT, never a folder. A dotfile is downloadable directly by
    exact path even with the hidden-files toggle off — the toggle only
    affects what drive_list surfaces, not what a known path can reach."""
    abs_path, error = _drive_resolve(rel_path, must_exist=True, allow_root=False)
    if error:
        return None, None, error
    if os.path.isdir(abs_path):
        return None, None, "can't download a folder directly"
    return abs_path, os.path.basename(abs_path), None


def drive_read_for_view(rel_path, max_bytes=2 * 1024 * 1024):
    """Resolve + read a text-viewable file's content for the in-browser
    file viewer (View action in the item menu), separate from download
    (which streams raw bytes with a Content-Disposition). Returns
    (text, filename, error). Caps at max_bytes so a huge log file doesn't
    get pulled entirely into a JSON response; the viewer notes the
    truncation same as the chat upload path already does elsewhere."""
    abs_path, filename, error = drive_read_for_download(rel_path)
    if error:
        return None, None, error
    try:
        size = os.path.getsize(abs_path)
        with open(abs_path, "rb") as f:
            raw = f.read(max_bytes + 1)
    except OSError as e:
        return None, filename, f"couldn't read file: {e}"
    try:
        text = raw.decode("utf-8")
    except UnicodeDecodeError:
        return None, filename, "this file isn't viewable as text"
    if size > max_bytes:
        text = text[:max_bytes] + "\n\n[... truncated for preview — download the file to see the rest ...]"
    return text, filename, None
