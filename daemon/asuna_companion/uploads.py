"""Upload decoding and prompt assembly: images, text/code and documents.

Turns the data: URLs the clients send into temp image files or inline text,
enforces the per-message size and count limits, and builds the JSON body for
an OpenCode turn. `asuna_textify`, the deployed document converter, is loaded
here by path (see the loader below).

`read_persona` / `_persona_marker` live in sessions.py (R7): the session
manager uses the marker to decide whether a resumed session already has the
persona, so uploads imports them instead of owning them.
"""
import base64
import importlib.util
import io
import json
import os
import re
import uuid

from .config import PASTE_PERSONA, ASUNA_FILES_DIR, ASUNA_SCREENSHOT_DIR
from . import sessions
from .sessions import _persona_marker, read_persona

try:
    # Pillow is already in the daemon's Python environment (python-pptx and
    # pdf2image both depend on it), but the import stays optional: a missing
    # Pillow should only narrow which image formats uploads accept, never
    # keep the daemon from starting.
    from PIL import Image
except Exception:  # pragma: no cover - only when the env is incomplete
    Image = None


# ---------------------------------------------------------------------------
# asuna-textify — the standalone document-conversion module (PDF/PPTX page
# rasterization, DOCX/XLSX/etc text extraction). Deployed as a SIBLING file
# next to the launcher (~/.local/bin/asuna-textify.py), not as a normal
# installed package: it is a hyphenated sibling that is not on sys.path, so
# `import asuna_textify` wouldn't find it, and the on-disk filename has a
# hyphen anyway (not a legal Python identifier to import directly).
#
# The launcher (asuna-companion.py) exports ASUNA_TEXTIFY_PATH pointing at
# its own directory's asuna-textify.py, so that env var is the primary
# source; the ~/.local/bin default below covers running the daemon
# directly. Loading the module explicitly by path is what makes this work
# regardless of the current working directory the systemd service happens
# to start from.
#
# This import is treated as OPTIONAL: if asuna-textify.py isn't deployed
# yet (e.g. mid-rollout of a home-manager generation) or fails to import
# for any reason, document-format uploads (.pdf/.docx/.pptx/.xlsx/etc)
# just report "not available" instead of the whole daemon failing to
# start — every other feature (images, plain-text uploads, reminders,
# system actions) has nothing to do with this module.
_TEXTIFY_PATH = os.environ.get("ASUNA_TEXTIFY_PATH", os.path.expanduser("~/.local/bin/asuna-textify.py"))
asuna_textify = None
try:
    _textify_spec = importlib.util.spec_from_file_location("asuna_textify", _TEXTIFY_PATH)
    if _textify_spec and _textify_spec.loader:
        asuna_textify = importlib.util.module_from_spec(_textify_spec)
        _textify_spec.loader.exec_module(asuna_textify)
except Exception as e:
    print(f"WARNING: asuna-textify.py failed to load ({e}) — document format uploads (PDF/DOCX/PPTX/XLSX/etc) will be unavailable.", flush=True)


MAX_IMAGE_UPLOAD_BYTES = 10 * 1024 * 1024
MAX_IMAGES_PER_MESSAGE = 6  # MiMo-V2.5 has no documented hard per-request
# image cap — images are tokenized into the 1M-token context window like
# any other input, so the real constraint is context budget, not a fixed
# count. 6 is a practical UI/UX ceiling (payload size, upload time,
# review time before sending), not a model limitation.
_UPLOAD_MIME_EXT = {"image/png": ".png", "image/jpeg": ".jpg"}


def _to_png(raw):
    """Re-encode any Pillow-readable image as PNG. Returns (png_bytes, error).

    The model channel is handed png/jpeg only, but the clients forward
    whatever the browser or phone produced (a webp pasted from the web, a
    gif, bmp/tiff). Converting here keeps those usable instead of rejecting
    them at the door; an undecodable payload still gets a clear error. An
    animated gif/webp becomes its first frame, which is what a still image
    upload means anyway.
    """
    if Image is None:
        return None, "that image type isn't supported here (use png or jpeg)"
    try:
        with Image.open(io.BytesIO(raw)) as im:
            im.load()
            if im.mode not in ("RGB", "RGBA", "L", "LA"):
                im = im.convert("RGBA")
            out = io.BytesIO()
            im.save(out, format="PNG")
            return out.getvalue(), None
    except Exception as e:
        return None, f"couldn't read that image ({e})"


def decode_upload_image(data_url, filename=None):
    """Decode a client-supplied image data URL into a temp file in
    ASUNA_SCREENSHOT_DIR. Returns (path, error); path is None on error.
    The caller feeds path to call_opencode and then deletes it — an upload
    only ever lives on disk long enough to be sent. The 15-minute screenshot
    sweep is a safety net if a path ever leaks.
    """
    if not isinstance(data_url, str) or not data_url.startswith("data:"):
        return None, "image must be a base64 data: URL"
    m = re.match(r"^data:([^;,]+);base64,(.*)$", data_url, re.S)
    if not m:
        return None, "image must be base64-encoded"
    mime, b64 = m.group(1), m.group(2).strip()
    if mime not in _UPLOAD_MIME_EXT and not mime.startswith("image/"):
        return None, f"unsupported image type: {mime} (use png or jpeg)"
    try:
        raw = base64.b64decode(b64, validate=True)
    except (ValueError, TypeError):
        return None, "image data is not valid base64"
    if len(raw) > MAX_IMAGE_UPLOAD_BYTES:
        return None, "image too large (max 10MB)"
    if mime in _UPLOAD_MIME_EXT:
        payload, ext = raw, _UPLOAD_MIME_EXT[mime]
    else:
        payload, error = _to_png(raw)
        if error:
            return None, f"unsupported image type: {mime} ({error})"
        ext = ".png"
    os.makedirs(ASUNA_SCREENSHOT_DIR, exist_ok=True)
    path = os.path.join(
        ASUNA_SCREENSHOT_DIR,
        f"upload-{uuid.uuid4().hex}{ext}",
    )
    with open(path, "wb") as f:
        f.write(payload)
    return path, None


def decode_upload_images(data_urls):
    """Plural form of decode_upload_image for multi-image messages.
    Returns (paths, error). On any single failure, every path already
    decoded earlier in the batch is cleaned up and (None, error) is
    returned — an all-or-nothing batch is simpler to reason about for
    the caller than a partial list with holes."""
    if not isinstance(data_urls, list) or not data_urls:
        return None, "images must be a non-empty list"
    if len(data_urls) > MAX_IMAGES_PER_MESSAGE:
        return None, f"too many images (max {MAX_IMAGES_PER_MESSAGE} per message)"
    paths = []
    for data_url in data_urls:
        path, error = decode_upload_image(data_url)
        if error:
            for p in paths:
                try:
                    os.unlink(p)
                except OSError:
                    pass
            return None, error
        paths.append(path)
    return paths, None


# ---------------------------------------------------------------------------
# Text/code file uploads — deepseek-v4.1-flash-free (like most models) has no document
# ingestion channel, only vision (images). For plain-text files (markdown,
# source code, config, etc.) there's nothing to "attach" at the model level:
# instead the daemon reads the file itself and inlines its content into the
# text part of the message, fenced and labeled with its filename, so the
# model just sees it as part of the prompt it's already reading. This is
# NOT sent through OpenCode's file-part mechanism at all — no image_path,
# no data: URL to the model; it's pasted as text before call_opencode ever
# builds its message parts.
#
# Unlike decode_upload_images (all-or-nothing batch), this is per-file:
# one bad/oversized/binary file in a batch is dropped with its own error
# message, and every other valid file + the user's typed text still goes
# through. That matches the requested UX — a bad attachment shouldn't
# block the rest of the message.
MAX_TEXT_UPLOAD_BYTES = 512 * 1024  # per file — plenty for source/config
# files, small enough that a handful together won't blow the context
# window the way a handful of full-res images could.
MAX_TEXT_FILES_PER_MESSAGE = 8
MAX_TEXT_TOTAL_BYTES = 1.5 * 1024 * 1024  # across the whole batch

# Extensions treated as safe-to-inline plain text. Deliberately an
# allowlist, not "anything that decodes as UTF-8" — a stray binary file
# can sometimes decode as UTF-8 by accident (mojibake) and dumping that
# into the prompt wastes tokens on garbage. Filtered client-side too (see
# the attach menu's file picker `accept` list) so most rejects never
# reach here, but the server re-validates since the client's `accept`
# attribute is only ever a UI hint, never a security/correctness boundary.
TEXT_UPLOAD_EXTENSIONS = {
    # docs
    ".md", ".markdown", ".txt", ".rst", ".adoc",
    # config / data
    ".json", ".yaml", ".yml", ".toml", ".ini", ".cfg", ".conf", ".env",
    ".xml", ".csv", ".tsv",
    # code
    ".py", ".js", ".jsx", ".ts", ".tsx", ".nix", ".sh", ".bash", ".zsh",
    ".c", ".h", ".cpp", ".hpp", ".cc", ".cxx", ".rs", ".go", ".java",
    ".kt", ".rb", ".php", ".lua", ".pl", ".sql", ".gd", ".swift", ".cs",
    ".html", ".css", ".scss", ".vue", ".svelte",
    # misc plaintext-ish
    ".log", ".diff", ".patch", ".gitignore", ".dockerfile",
}
_TEXT_UPLOAD_MIME_REJECT_PREFIXES = (
    "image/", "audio/", "video/", "font/",
)
_TEXT_UPLOAD_MIME_REJECT_EXACT = {
    "application/pdf", "application/zip", "application/x-7z-compressed",
    "application/x-rar-compressed", "application/x-tar", "application/gzip",
    "application/x-msdownload", "application/vnd.ms-excel",
    "application/vnd.openxmlformats-officedocument.wordprocessingml.document",
    "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet",
    "application/vnd.openxmlformats-officedocument.presentationml.presentation",
}


def _text_upload_extension_ok(filename):
    if not filename:
        return False
    ext = os.path.splitext(filename)[1].lower()
    return ext in TEXT_UPLOAD_EXTENSIONS


# ---------------------------------------------------------------------------
# Document format uploads (PDF, DOCX, PPTX, XLSX, etc.) — routed through
# asuna_textify.convert() rather than decoded as plain text. Two possible
# outcomes per file, same "images vs text" split asuna_textify itself
# uses: PDF/PPTX come back as page-image PNGs and are merged into the
# same attach_paths list as any other user-uploaded image (deepseek-v4.1 sees
# them exactly like a photo the user attached); DOCX/XLSX/etc come back
# as text and are merged into the same text_attachments list as a plain
# .py/.md upload, using the same format_text_attachments() fencing.
#
# This is a SEPARATE allowlist from TEXT_UPLOAD_EXTENSIONS on purpose —
# these files are NOT valid UTF-8 source text (they're zipped XML,
# binary-packed, etc), so letting them fall through to
# decode_upload_text_file's raw-UTF-8-decode path would always fail with
# a confusing "isn't valid UTF-8 text" error. Extension decides which
# pipeline a file enters before any content is even looked at.
DOCUMENT_UPLOAD_MAX_BYTES = 25 * 1024 * 1024  # generous for a real-world
# slide deck or report PDF — separate from MAX_TEXT_UPLOAD_BYTES (512KB)
# since these formats are legitimately much larger for the same amount
# of actual content (embedded fonts, images, XML overhead).

# Static, independent of whether asuna_textify actually loaded — this is
# what decode_upload_text_files uses to decide WHICH PIPELINE a file
# enters. Keeping it static (rather than deriving from
# asuna_textify.SUPPORTED_EXTENSIONS, which is empty if the module failed
# to import) means a .pdf/.docx/etc upload still routes to
# decode_upload_document_file even when the converter is unavailable, so
# the user gets the accurate "document converter isn't available on this
# machine" message instead of a misleading "unsupported file type" one
# that implies .pdf itself is the problem.
_DOCUMENT_UPLOAD_KNOWN_EXTENSIONS = frozenset({
    ".pdf", ".pptx", ".docx", ".xlsx", ".ipynb", ".odt",
})
# DOCUMENT_UPLOAD_EXTENSIONS is what's ACTUALLY usable right now (empty if
# asuna_textify failed to load) — used for surfacing accurate capability
# elsewhere (e.g. an /api/capabilities-style endpoint, if one is added
# later) and for _document_upload_extension_ok's file-type gate inside
# decode_upload_document_file itself.
DOCUMENT_UPLOAD_EXTENSIONS = frozenset(
    getattr(asuna_textify, "SUPPORTED_EXTENSIONS", ())
)


def _document_upload_extension_ok(filename):
    if not filename or asuna_textify is None:
        return False
    ext = os.path.splitext(filename)[1].lower()
    return ext in DOCUMENT_UPLOAD_EXTENSIONS


def decode_upload_document_file(data_url, filename):
    """Decode + convert a single client-supplied document (PDF/DOCX/PPTX/
    XLSX/etc) upload. Returns (kind, payload, filename, error):
      - kind == "text":   payload is a str
      - kind == "images": payload is a list of raw PNG bytes
      - kind is None on any failure, payload is None, error is set.

    Mirrors decode_upload_text_file's contract (content/None + error)
    but tags the result type since document formats split into the two
    different downstream pipelines described above.
    """
    filename = (filename or "upload").strip() or "upload"
    filename = os.path.basename(filename)

    if asuna_textify is None:
        return None, None, filename, (
            f"'{filename}' can't be processed — the document converter "
            "isn't available on this machine"
        )

    if not _document_upload_extension_ok(filename):
        ext = os.path.splitext(filename)[1] or "(no extension)"
        return None, None, filename, f"'{filename}' has an unsupported file type ({ext})"

    if not isinstance(data_url, str) or not data_url.startswith("data:"):
        return None, None, filename, f"'{filename}' must be a base64 data: URL"
    m = re.match(r"^data:([^;,]*);base64,(.*)$", data_url, re.S)
    if not m:
        return None, None, filename, f"'{filename}' must be base64-encoded"
    b64 = m.group(2).strip()

    try:
        raw = base64.b64decode(b64, validate=True)
    except (ValueError, TypeError):
        return None, None, filename, f"'{filename}' is not valid base64"

    if len(raw) > DOCUMENT_UPLOAD_MAX_BYTES:
        return None, None, filename, (
            f"'{filename}' is too large "
            f"(max {DOCUMENT_UPLOAD_MAX_BYTES // (1024 * 1024)}MB per file)"
        )

    try:
        kind, payload, error = asuna_textify.convert(raw, filename)
    except Exception as e:
        # Last-resort guard — asuna_textify's own convert() already
        # catches per-format exceptions internally, this only covers
        # something genuinely unanticipated so one bad upload can never
        # take down the request handler.
        return None, None, filename, f"'{filename}' failed to convert ({e})"

    if error:
        return None, None, filename, error

    return kind, payload, filename, None


def decode_upload_text_file(data_url, filename):
    """Decode a single client-supplied text/code file data URL into a
    plain string. Returns (content, filename, error) — content is None
    on error. Never touches disk: unlike images, text content is inlined
    straight into the prompt string and no file needs to outlive this
    call."""
    filename = (filename or "upload.txt").strip() or "upload.txt"
    # Defend against path separators in a client-supplied filename —
    # this is never used as a filesystem path, only as a label, but keep
    # it a bare name regardless so nothing downstream (logs, UI) can be
    # confused into treating it as a path.
    filename = os.path.basename(filename)

    if not _text_upload_extension_ok(filename):
        ext = os.path.splitext(filename)[1] or "(no extension)"
        return None, filename, f"'{filename}' has an unsupported file type ({ext})"

    if not isinstance(data_url, str) or not data_url.startswith("data:"):
        return None, filename, f"'{filename}' must be a base64 data: URL"
    m = re.match(r"^data:([^;,]*);base64,(.*)$", data_url, re.S)
    if not m:
        return None, filename, f"'{filename}' must be base64-encoded"
    mime, b64 = m.group(1), m.group(2).strip()
    # The EXTENSION allowlist above is the real gate — browsers guess
    # wildly different mime strings for the same file depending on OS/
    # browser/version (text/x-lua, text/x-csrc, text/x-rustsrc, or no
    # mime at all for anything they don't recognize), and hardcoding a
    # per-language allowlist here means legitimate files keep getting
    # rejected as new extensions are added above. Instead only reject a
    # mime that actively contradicts "this is text" — an image/audio/
    # video/font/archive/office-doc content-type on a file claiming a
    # .py or .md extension is the real red flag (e.g. a renamed image).
    # Anything else (including empty, text/*, or an unrecognized guess)
    # is allowed through to the UTF-8 decode check below, which is the
    # actual backstop against non-text content.
    if mime:
        mime_lower = mime.lower()
        if mime_lower in _TEXT_UPLOAD_MIME_REJECT_EXACT or any(
            mime_lower.startswith(p) for p in _TEXT_UPLOAD_MIME_REJECT_PREFIXES
        ):
            return None, filename, f"'{filename}' doesn't look like a text file ({mime})"

    try:
        raw = base64.b64decode(b64, validate=True)
    except (ValueError, TypeError):
        return None, filename, f"'{filename}' is not valid base64"

    if len(raw) > MAX_TEXT_UPLOAD_BYTES:
        return None, filename, (
            f"'{filename}' is too large "
            f"(max {MAX_TEXT_UPLOAD_BYTES // 1024}KB per file)"
        )

    try:
        content = raw.decode("utf-8")
    except UnicodeDecodeError:
        return None, filename, f"'{filename}' isn't valid UTF-8 text"

    # A NUL byte (or other odd control chars) surviving UTF-8 decoding
    # still means "probably not really a text file" — bail rather than
    # inline binary-ish content into the prompt.
    if "\x00" in content:
        return None, filename, f"'{filename}' looks like a binary file, not text"

    return content, filename, None


def decode_upload_text_files(files):
    """Plural, PER-FILE-TOLERANT dispatcher across BOTH upload pipelines:
    plain text/code (decode_upload_text_file) and converter-backed
    document formats (decode_upload_document_file). Which pipeline a file
    enters is decided purely by its extension — TEXT_UPLOAD_EXTENSIONS vs
    DOCUMENT_UPLOAD_EXTENSIONS are disjoint sets, so there's no ambiguity.

    `files` is a list of {"data": <data URL>, "filename": <name>} dicts.
    Returns (accepted_text, accepted_images, errors):
      - accepted_text: list of (filename, content) tuples — plain text
        AND converted document text (DOCX/XLSX/etc), merged, since both
        get inlined into the prompt the same way.
      - accepted_images: list of (filename, [png_bytes, ...]) tuples —
        one entry per PDF/PPTX upload, each holding that document's
        rendered pages, kept grouped by source file for logging/warnings
        (the caller flattens all pages across all entries when actually
        attaching to the message).
      - errors: short human-readable strings for files that were
        dropped, same as before.

    Never fails the whole batch — a bad file (wrong type, too large,
    conversion failure, etc) is dropped with its own error message so
    the rest of the message (other valid files, and any typed text)
    still goes through. Caller decides what to do if everything ends up
    empty (e.g. no message text was typed either).
    """
    accepted_text = []
    accepted_images = []
    errors = []

    if not isinstance(files, list):
        return accepted_text, accepted_images, ["invalid file upload payload"]

    truncated = False
    if len(files) > MAX_TEXT_FILES_PER_MESSAGE:
        truncated = True
        files = files[:MAX_TEXT_FILES_PER_MESSAGE]

    total_text_bytes = 0
    total_image_count = 0

    for item in files:
        if not isinstance(item, dict):
            errors.append("skipped a malformed file entry")
            continue
        data_url = item.get("data")
        filename = item.get("filename")
        ext = os.path.splitext((filename or ""))[1].lower()

        if ext in _DOCUMENT_UPLOAD_KNOWN_EXTENSIONS:
            kind, payload, safe_name, error = decode_upload_document_file(data_url, filename)
            if error:
                errors.append(error)
                continue
            if kind == "text":
                content_bytes = len(payload.encode("utf-8"))
                if total_text_bytes + content_bytes > MAX_TEXT_TOTAL_BYTES:
                    errors.append(
                        f"'{safe_name}' skipped — attaching it would exceed the "
                        f"{int(MAX_TEXT_TOTAL_BYTES // 1024)}KB total text limit for this message"
                    )
                    continue
                total_text_bytes += content_bytes
                accepted_text.append((safe_name, payload))
            else:  # kind == "images"
                if total_image_count + len(payload) > MAX_IMAGES_PER_MESSAGE:
                    errors.append(
                        f"'{safe_name}' skipped — its {len(payload)} page(s) would "
                        f"exceed the {MAX_IMAGES_PER_MESSAGE}-image limit for this message"
                    )
                    continue
                total_image_count += len(payload)
                accepted_images.append((safe_name, payload))
            continue

        # Not a document-converter extension — fall through to the plain
        # text/code path, same behavior as before this function grew a
        # second pipeline.
        content, safe_name, error = decode_upload_text_file(data_url, filename)
        if error:
            errors.append(error)
            continue
        content_bytes = len(content.encode("utf-8"))
        if total_text_bytes + content_bytes > MAX_TEXT_TOTAL_BYTES:
            errors.append(
                f"'{safe_name}' skipped — attaching it would exceed the "
                f"{int(MAX_TEXT_TOTAL_BYTES // 1024)}KB total limit for this message"
            )
            continue
        total_text_bytes += content_bytes
        accepted_text.append((safe_name, content))

    if truncated:
        errors.append(
            f"only the first {MAX_TEXT_FILES_PER_MESSAGE} files were "
            "considered (max per message)"
        )

    return accepted_text, accepted_images, errors


_CODE_FENCE_LANG_BY_EXT = {
    ".py": "python", ".js": "javascript", ".jsx": "jsx", ".ts": "typescript",
    ".tsx": "tsx", ".nix": "nix", ".sh": "bash", ".bash": "bash",
    ".zsh": "bash", ".c": "c", ".h": "c", ".cpp": "cpp", ".hpp": "cpp",
    ".cc": "cpp", ".cxx": "cpp", ".rs": "rust", ".go": "go", ".java": "java",
    ".kt": "kotlin", ".rb": "ruby", ".php": "php", ".lua": "lua",
    ".pl": "perl", ".sql": "sql", ".gd": "gdscript", ".swift": "swift",
    ".cs": "csharp", ".html": "html", ".css": "css", ".scss": "scss",
    ".vue": "vue", ".svelte": "svelte", ".json": "json", ".yaml": "yaml",
    ".yml": "yaml", ".toml": "toml", ".xml": "xml", ".diff": "diff",
    ".patch": "diff", ".md": "markdown", ".markdown": "markdown",
}


def format_text_attachments(files):
    """Render accepted (filename, content) pairs as fenced, labeled blocks
    to append after the user's own message text. Kept as its own function
    (rather than inlined in process_message) so the exact prompt format is
    defined in one place and easy to tune later."""
    if not files:
        return ""
    blocks = []
    for filename, content in files:
        ext = os.path.splitext(filename)[1].lower()
        lang = _CODE_FENCE_LANG_BY_EXT.get(ext, "")
        blocks.append(f"--- file: {filename} ---\n```{lang}\n{content}\n```")
    return "\n\n".join(blocks)


def attachment_manifest_line(typed_message, files):
    """What the LOG records for a turn that carried uploaded text files.

    The model genuinely needs the file bodies — they are folded into the prompt
    text by format_text_attachments, because OpenCode has no document-ingestion
    channel, only vision. But that same string was being handed to log_request,
    so every uploaded file was pasted in full into Conversations/{date}.md and
    into the History view. One pasted source file swamps a day of conversation.

    So the log keeps the user's own words plus a one-line manifest of what was
    attached. The content is still sent to the model; it is simply not filed.
    """
    if not files:
        return typed_message
    names = []
    for entry in files:
        filename = entry[0] if isinstance(entry, (tuple, list)) else str(entry)
        content = entry[1] if isinstance(entry, (tuple, list)) and len(entry) > 1 else ""
        size = len(content.encode("utf-8")) if isinstance(content, str) else 0
        if size >= 1024 * 1024:
            detail = f"{size / (1024 * 1024):.1f} MB"
        elif size >= 1024:
            detail = f"{size // 1024} KB"
        else:
            detail = f"{size} B"
        names.append(f"{filename} ({detail})")
    manifest = "[attached: " + ", ".join(names) + " — contents not logged]"
    return f"{typed_message}\n\n{manifest}" if typed_message else manifest


def build_opencode_body(text, tier, image_path=None):
    """Build the JSON request body for an OpenCode message turn. If
    image_path is given, attaches it as one or more file parts alongside the
    text part — deepseek-v4.1-flash-free (the deployed model per
    asuna-config.nix) accepts multi-image input natively; the model tokenizes
    each image into its context window like any other input, so there's no
    fixed per-message image count to enforce here beyond
    MAX_IMAGES_PER_MESSAGE (checked earlier, at upload time). image_path may
    be a single path string (backward compatible with existing callers) or a
    list of paths. The body is built here as a JSON string; it is piped over
    stdin to curl rather than passed as a -d argv string because inlined
    base64 images can be large enough to risk hitting OS argument-length
    limits.
    """
    # The persona now lives in each tier's opencode `instructions` (a system
    # prompt re-sent on every request), which is the only placement that
    # survives a long conversation. This paste path is retained purely as a
    # rollback lever: set ASUNA_PASTE_PERSONA=1 to restore the old behaviour
    # without a code change. Left off, the model is never handed a duplicate
    # 17KB persona mid-conversation.
    if PASTE_PERSONA and sessions.session_mgr.should_inject_persona(tier):
        persona = read_persona()
        addendum = ""
        if tier == 2:
            # Tier 2 has no dedicated AGENTS.md (it runs OpenCode's default
            # agent + superpowers with full write/edit/bash) — this is the
            # natural one-time injection point for file-handling
            # instructions specific to Full Mode, without polluting
            # persona.md (shared identity content) or duplicating a whole
            # second instructions file.
            addendum = (
                "\n\n---\n"
                "## File handling (Full Mode)\n"
                f"When asked to create a file (a document, script, export, "
                f"whatever), save it under {ASUNA_FILES_DIR} by default "
                f"unless the user names a different location. After "
                f"creating a file the user should receive, call the "
                f"`send_file` tool with its filename so it actually reaches "
                f"them in the chat — writing the file alone does not "
                f"deliver it.\n\n"
                f"When asked to send, share, or deliver a file that already "
                f"exists (\"send me X\", \"can I get that file\", \"send "
                f"/path/to/thing.png\"), you MUST call the `send_file` tool "
                f"— do not just describe, comment on, or answer questions "
                f"about the file instead of sending it, and do not treat "
                f"the request as answered until the tool has actually run. "
                f"`send_file` never opens or reads the file's contents "
                f"(this applies to every file type, including PDFs and "
                f"images) — it only copies the raw bytes for download, so "
                f"there is no file type you can't send. Never comment on, "
                f"describe, or guess at a file's contents from its name "
                f"alone; you have not seen them. `send_file` also searches "
                f"Downloads, Documents, and Pictures in addition to "
                f"{ASUNA_FILES_DIR}; if it comes back with multiple or no "
                f"candidates, ask the user which one they meant rather "
                f"than guessing, and if a specific path you tried comes "
                f"back with no matches, say plainly that the path doesn't "
                f"exist or the name doesn't match rather than inventing a "
                f"different explanation.\n"
            )
        text = (
            f"ATTENTION — Read and follow these rules for your identity and behavior:\n\n"
            f"{persona}{addendum}\n\n"
            f"{_persona_marker()}\n\n"
            f"Now respond to the user:\n\n"
            f"{text}"
        )
        sessions.session_mgr.mark_persona_injected(tier)

    files = []

    if image_path:
        image_paths = [image_path] if isinstance(image_path, str) else list(image_path)
        for path in image_paths:
            try:
                with open(path, "rb") as f:
                    encoded = base64.b64encode(f.read()).decode("ascii")
                ext = os.path.splitext(path)[1].lower()
                mime = {".png": "image/png", ".jpg": "image/jpeg", ".jpeg": "image/jpeg"}.get(ext, "image/png")
                files.append({
                    "uri": f"data:{mime};base64,{encoded}",
                    "name": os.path.basename(path),
                })
            except Exception as e:
                print(f"ERROR: failed to read image for OpenCode: {e}", flush=True)
                # Skip this one image rather than failing the whole
                # request — Asuna will just not have that particular
                # image to look at, but still sees the rest plus the text.

    # v2 prompt bodies carry plain text plus file attachments (data: URIs;
    # verified live that the model receives them). The per-message model key
    # is gone — each tier's model is fixed by its opencode.json config.
    return json.dumps({"text": text, "files": files})
