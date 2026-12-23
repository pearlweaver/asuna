"""The Asuna clip catalog: her recorded voice lines, and the reaction tags
that pick one of them.

Asuna has no synthesized voice any more. Her spoken voice is a fixed set of
330 recorded WAVs (assets/voices/asuna, deployed to ASUNA_CLIPS_DIR) whose
English translations live in translations_index.csv. The model may put
[[reaction:tag]] markers (tags from ALLOWED_TAGS) anywhere in a reply;
extract_reaction() strips every marker - it is invisible wherever it appears -
and maps the first allowed tag that resolves to one clip id, and the web layer
serves the file at GET /api/clip/<id> (or GET /api/clip/tag/<tag> for a
lifecycle sound such as a call's greeting).

Two rules shape this module:

- The id is the only thing a request ever contributes to a filesystem lookup.
  Clip filenames come from the index, and the index itself is validated to
  plain .wav basenames - never a separator, a parent reference or an absolute
  path (see read_index).
- Tag selection is a fixed, documented keyword table over the English
  Translation column, resolved at load time in index order. It is
  deterministic and never looks at the user's message: the model chooses the
  reaction, exactly like every other action in this repo.
"""
import csv
import itertools
import os
import re
import threading

from .config import ASUNA_CLIPS_DIR

INDEX_FILE = "translations_index.csv"

# The tag vocabulary the model may append. Each one must resolve to a clip in
# the committed catalog (tests/test_clips.sh enforces it); a tag the catalog
# cannot satisfy would only teach the model to emit dead markers. Lowercase
# letters only, 3-24 of them: the same shape GET /api/clip/tag/<tag> accepts.
ALLOWED_TAGS = (
    # the original ten
    "greeting",
    "agree",
    "deny",
    "ask",
    "laugh",
    "surprise",
    "sad",
    "worry",
    "thanks",
    "bye",
    # the expanded catalog categories
    "joy",
    "praise",
    "proud",
    "shy",
    "embarrassed",
    "angry",
    "excited",
    "determined",
    "apologize",
    "tease",
    "hmm",
    "yes",
    "nope",
    "encourage",
    "relieved",
)

# tag -> substrings matched case-insensitively against the CSV's English
# Translation column. EVERY row matching any keyword becomes a variant of the
# tag, kept in index order; resolve() rotates through them. The table is
# deterministic: a catalog update can only add/remove variants, never make a
# tag random. The comments name the FIRST line each tag lands on today.
REACTION_KEYWORDS = {
    "greeting": ("hello",),                       # 283 Hello
    "agree": ("roger", "got it", "understood",
              "sure", "that's right"),            # 1 Roger
    "deny": ("absolutely not", "nope",
             "no, you can't"),                    # 50 Absolutely not
    "ask": ("what do you think", "what is it",
            "did you understand"),                # 43 What do you think
    "laugh": ("hehe",),                           # 8 Hehe (giggle)
    "surprise": ("huh (surprised)", "whoa",
                 "eeeh (shocked)", "kya (startled)"),  # 168 Whoa, a rare item
    "sad": ("sigh",),                             # 40 Ugh (defeated sigh)
    "worry": ("are you okay", "watch out"),        # 18 Are you okay
    "thanks": ("thank you",),                     # 9 Thank you
    # お疲れ様 is the Japanese sign-off ("good work" said when parting), so
    # this is the catalog's farewell even though the English column does not
    # say "goodbye".
    "bye": ("good work",),                        # 330 Good work
    "joy": ("yay",),                               # 231 Yay, we did it
    "praise": ("impressive", "nice hit",
               "you're doing great"),             # 5 You're doing great
    "proud": ("as expected of you", "congrats",
              "that's kirito for you"),           # 10 As expected of you
    "shy": ("shy", "bashful"),                     # 277 Mmm (shy)
    "embarrassed": ("embarrassed",),               # 288 I'm getting embarrassed
    "angry": ("annoyed", "pouting"),               # 270 Jeez (annoyed)
    "excited": ("heart was racing", "eager"),      # 28 Amazing, my heart was racing
    "determined": ("can't lose", "won't let you"),  # 21 I can't lose either
    "apologize": ("i'm sorry", "sorry"),           # 25 I'm sorry, I couldn't protect you
    "tease": ("teasing",),                        # 301 Hey now (teasing)
    "hmm": ("hmm",),                               # 278 Hmm (thinking)
    "yes": ("yeah",),                             # 30 Yeah, in top form
    "nope": ("nope", "no, you can't"),             # 293 Nope
    "encourage": ("let's",),                      # 3 Let's do our best
    "relieved": ("that was close",
                 "that went well"),               # 37 That was close
}

# Every [[reaction:tag]] marker, anywhere in the reply. The tag is letters
# only, any case (it is lowered before lookup); anything else (spaces, digits)
# is not a reaction and stays as ordinary text.
REACTION_RE = re.compile(r"\[\[reaction:([A-Za-z]+)\]\]")

# A clip id is the CSV index: 1-3 digits, nothing else.
CLIP_ID_RE = re.compile(r"[0-9]{1,3}")

# A tag in the URL: the same lowercase-letters shape ALLOWED_TAGS uses.
TAG_RE = re.compile(r"[a-z]{3,24}")


def read_index(clips_dir):
    """Validated rows from translations_index.csv, in file order.

    Each row is {"index": int, "english": str, "filename": str}. A row is
    kept only when its index is a unique 1-999 number and its filename is a
    plain .wav basename - the filename is joined to clips_dir later, so a
    separator, a parent reference or an absolute path would escape it. Bad
    rows are skipped, not fatal: a catalog with one broken line still has 329
    usable clips. A missing or unreadable index is an empty catalog, so the
    daemon boots without clips rather than refusing to start.
    """
    path = os.path.join(clips_dir, INDEX_FILE)
    try:
        with open(path, newline="", encoding="utf-8-sig") as f:
            raw = list(csv.DictReader(f))
    except (OSError, UnicodeDecodeError, csv.Error):
        return []

    rows, seen = [], set()
    for entry in raw:
        index_text = (entry.get("Index") or "").strip()
        english = (entry.get("English Translation") or "").strip()
        filename = (entry.get("New Filename") or "").strip()
        if not index_text.isdigit():
            continue
        index = int(index_text)
        if index < 1 or index > 999 or index in seen:
            continue
        if (not filename.endswith(".wav")
                or os.path.basename(filename) != filename
                or "\\" in filename
                or filename in (".", "..")):
            continue
        seen.add(index)
        rows.append({"index": index, "english": english, "filename": filename})
    return rows


def build_catalog(rows):
    """{clip id: filename} from validated rows; the first row for an id wins."""
    catalog = {}
    for row in rows:
        catalog.setdefault(row["index"], row["filename"])
    return catalog


def build_reaction_map(rows):
    """{tag: tuple of clip ids} from the keyword table, in index order.

    Every matching row is kept: those ids are the tag's variants, rotated per
    reaction by next_clip_id(). A tag whose keywords match nothing is simply
    absent - resolve() then returns None and the reply keeps its text without
    a clip.
    """
    ordered = sorted(rows, key=lambda row: row["index"])
    mapping = {}
    for tag in ALLOWED_TAGS:
        keywords = REACTION_KEYWORDS.get(tag, ())
        ids = tuple(
            row["index"] for row in ordered
            if any(keyword in row["english"].lower() for keyword in keywords)
        )
        if ids:
            mapping[tag] = ids
    return mapping


# Loaded once at import from ASUNA_CLIPS_DIR. The CSV ships beside the WAVs
# (both are deployed together), so the runtime catalog and the reaction map
# always describe the same files.
_ROWS = read_index(ASUNA_CLIPS_DIR)
CLIPS = build_catalog(_ROWS)
REACTION_TAGS = build_reaction_map(_ROWS)

# Rotation state: one itertools.cycle per tag, advanced under a lock so two
# daemon turn threads cannot corrupt a cycle or hand out the same variant.
_ROTATION_LOCK = threading.Lock()
_ROTATION = {}


def next_clip_id(tag):
    """The next variant's clip id for a tag, or None for an unknown tag.

    Variants rotate in index order, so two consecutive reactions with the
    same tag differ when the catalog has more than one matching line; a
    single-variant tag always returns that one id. The cycle is guarded by a
    lock: the daemon handles turns on several threads.
    """
    key = str(tag or "").lower()
    ids = REACTION_TAGS.get(key)
    if not ids:
        return None
    with _ROTATION_LOCK:
        cycle = _ROTATION.get(key)
        if cycle is None:
            cycle = itertools.cycle(ids)
            _ROTATION[key] = cycle
        return next(cycle)


def clip_path(clip_id):
    """Absolute path of the clip with this id, or None.

    The id is validated as 1-3 digits BEFORE anything touches the filesystem;
    the filename then comes from the validated index. A caller-supplied id can
    therefore never name a file of its own choosing. Existence is not checked
    here - the caller's send_file turns a missing file into a 404.
    """
    if isinstance(clip_id, bool):  # bool is an int; True is not clip 1
        return None
    text = str(clip_id)
    if not CLIP_ID_RE.fullmatch(text):
        return None
    filename = CLIPS.get(int(text))
    if not filename:
        return None
    return os.path.join(ASUNA_CLIPS_DIR, filename)


def resolve(tag):
    """Absolute path of the next clip for a reaction tag, or None.

    The tag's variants rotate (next_clip_id), so repeated reactions with one
    tag vary. None means the tag is unknown OR its file is not deployed -
    either way there is nothing to play, and the reply still goes through as
    text.
    """
    index = next_clip_id(tag)
    if index is None:
        return None
    path = clip_path(index)
    return path if path and os.path.isfile(path) else None


def _strip_marker(text, start, end):
    """Remove text[start:end] and collapse the gap it leaves at the seam.

    Whitespace on both sides of the marker becomes at most one space (a
    newline stays a newline), no space is left before closing punctuation,
    and a marker at either edge takes the adjacent whitespace with it.
    """
    before, after = text[:start], text[end:]
    left = before.rstrip()
    right = after.lstrip()
    left_gap = before[len(left):]
    right_gap = after[:len(after) - len(right)]
    if not left:
        return right
    if not right:
        return left
    if "\n" in left_gap or "\n" in right_gap:
        gap = "\n"
    elif left_gap or right_gap:
        gap = " "
    else:
        gap = ""
    if gap == " " and right[0] in ",.;:!?)]}":
        gap = ""
    return left + gap + right


def extract_reaction(text):
    """Strip every [[reaction:tag]] marker; return (clean text, clip id).

    A marker is a control marker for the voice, never something the user
    should read, so all of them are removed wherever they appear, known or
    not. The FIRST marker whose tag is allowed and resolves to a deployed clip
    picks the single clip id; an unknown tag (or a known tag with no clip)
    yields none. Removing a marker collapses the whitespace gap it leaves
    behind: no doubled spaces, no leading or trailing space, and no space
    before punctuation.

    Never raises on odd input: the turn must not fail because of a tag.
    """
    if not text:
        return text, None
    text = str(text)
    matches = list(REACTION_RE.finditer(text))

    clip_id = None
    for match in matches:
        index = next_clip_id(match.group(1).lower())
        if index is None:
            continue
        path = clip_path(index)
        if path and os.path.isfile(path):
            clip_id = index
            break

    # Reverse order keeps the earlier matches' offsets valid.
    for match in reversed(matches):
        text = _strip_marker(text, match.start(), match.end())
    return text, clip_id
