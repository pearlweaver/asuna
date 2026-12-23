"""The Asuna clip catalog: her recorded voice lines, and the reaction tags
that pick one of them.

Asuna has no synthesized voice any more. Her spoken voice is a fixed set of
330 recorded WAVs (assets/voices/asuna, deployed to ASUNA_CLIPS_DIR) whose
English translations live in translations_index.csv. The model may end a
reply with exactly one [[reaction:tag]] from ALLOWED_TAGS; extract_reaction()
strips that marker and maps the tag to a clip id, and the web layer serves the
file at GET /api/clip/<id>.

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
import os
import re

from .config import ASUNA_CLIPS_DIR

INDEX_FILE = "translations_index.csv"

# The tag vocabulary the model may append. Each one must resolve to a clip in
# the committed catalog (tests/test_clips.sh enforces it); a tag the catalog
# cannot satisfy would only teach the model to emit dead markers.
ALLOWED_TAGS = (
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
)

# tag -> substrings matched case-insensitively against the CSV's English
# Translation column. For each tag the FIRST row in index order matching any
# keyword wins, so the table is deterministic and a catalog update can only
# move a tag to an earlier or later clip, never make it random. The comments
# name the line each tag lands on today.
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
}

# One trailing marker, anchored at the very end of the reply. The tag is
# letters only; anything else (spaces, digits, a marker mid-text) is not a
# reaction and stays as ordinary text.
REACTION_RE = re.compile(r"\[\[reaction:([A-Za-z]+)\]\]\s*$")

# A clip id is the CSV index: 1-3 digits, nothing else.
CLIP_ID_RE = re.compile(r"[0-9]{1,3}")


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
    """{tag: clip id} from the keyword table, first match in index order.

    A tag whose keywords match nothing is simply absent - resolve() then
    returns None and the reply keeps its text without a clip.
    """
    ordered = sorted(rows, key=lambda row: row["index"])
    mapping = {}
    for tag in ALLOWED_TAGS:
        keywords = REACTION_KEYWORDS.get(tag, ())
        for row in ordered:
            english = row["english"].lower()
            if any(keyword in english for keyword in keywords):
                mapping[tag] = row["index"]
                break
    return mapping


# Loaded once at import from ASUNA_CLIPS_DIR. The CSV ships beside the WAVs
# (both are deployed together), so the runtime catalog and the reaction map
# always describe the same files.
_ROWS = read_index(ASUNA_CLIPS_DIR)
CLIPS = build_catalog(_ROWS)
REACTION_TAGS = build_reaction_map(_ROWS)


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
    """Absolute path of the clip for a reaction tag, or None.

    None means the tag is unknown OR its file is not deployed - either way
    there is nothing to play, and the reply still goes through as text.
    """
    index = REACTION_TAGS.get(str(tag or "").lower())
    if index is None:
        return None
    path = clip_path(index)
    return path if path and os.path.isfile(path) else None


def extract_reaction(text):
    """Strip trailing [[reaction:tag]] markers; return (clean text, clip id).

    The marker is always removed, known or not: it is a control marker for the
    voice, never something the user should read. An unknown tag (or a known
    tag whose clip is missing) yields no clip id. Repeats are stripped too, so
    no marker can be left behind, and the LAST one decides the clip.

    Never raises on odd input: the turn must not fail because of a tag.
    """
    if not text:
        return text, None
    text = str(text)
    clip_id = None
    while True:
        match = REACTION_RE.search(text)
        if not match:
            break
        tag = match.group(1).lower()
        if clip_id is None and resolve(tag) is not None:
            clip_id = REACTION_TAGS[tag]
        text = text[:match.start()].rstrip()
    return text, clip_id
