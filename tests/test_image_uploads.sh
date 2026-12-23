#!/usr/bin/env bash
# Image upload decoding: what the daemon accepts and what it hands the model.
#
# The clients offer whatever the browser or phone produced (png/jpeg, but
# also webp pasted from the web, gif, bmp/tiff), while the model channel only
# takes png/jpeg. decode_upload_image keeps png/jpeg byte-identical and
# re-encodes anything else Pillow can read as png; an undecodable payload
# must come back as a clear error, never a temp file with junk in it.
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$HERE/.." && pwd)"
WORK=$(mktemp -d); trap 'rm -rf "$WORK"' EXIT
# An empty converter module: uploads.py loads it by path and this test is not
# about document conversion, so the real deployed one must not leak in.
: > "$WORK/textify.py"

ASUNA_TEXTIFY_PATH="$WORK/textify.py" \
ASUNA_SCREENSHOT_DIR="$WORK/shots" \
PYTHONPATH="$REPO/daemon" PYTHONDONTWRITEBYTECODE=1 \
python3 - "$WORK" <<'PY'
import base64, io, os, sys

from asuna_companion import uploads

work = sys.argv[1]
passed = failed = 0

def check(cond, name, detail=""):
    global passed, failed
    if cond:
        print(f"  PASS  {name}")
        passed += 1
    else:
        print(f"  FAIL  {name}  {detail}")
        failed += 1

def data_url(mime, raw):
    return f"data:{mime};base64," + base64.b64encode(raw).decode()

try:
    from PIL import Image
except Exception:
    Image = None

# A tiny png made by hand, so the png/jpeg cases need no Pillow.
PNG = base64.b64decode(
    "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==")
JPEG = base64.b64decode(
    "/9j/4AAQSkZJRgABAQEASABIAAD/2wBDAP//////////////////////////////////////"
    "////////////////////////////////////////////////////wgALCAABAAEBAREA/8QAFBAB"
    "AAAAAAAAAAAAAAAAAAAAAP/aAAgBAQABPxA=")

path, err = uploads.decode_upload_image(data_url("image/png", PNG))
check(err is None and path and path.endswith(".png"), "png upload keeps its type", err or path)
check(path and open(path, "rb").read() == PNG, "png upload is byte-identical")

path, err = uploads.decode_upload_image(data_url("image/jpeg", JPEG))
check(err is None and path and path.endswith(".jpg"), "jpeg upload keeps its type", err or path)

path, err = uploads.decode_upload_image(data_url("text/plain", b"hello"))
check(path is None and "unsupported image type" in (err or ""), "non-image mime is rejected clearly", err)

path, err = uploads.decode_upload_image("data:image/png;base64,!!!")
check(path is None and "not valid base64" in (err or ""), "invalid base64 is rejected clearly", err)

old_limit = uploads.MAX_IMAGE_UPLOAD_BYTES
uploads.MAX_IMAGE_UPLOAD_BYTES = 10
path, err = uploads.decode_upload_image(data_url("image/png", PNG))
uploads.MAX_IMAGE_UPLOAD_BYTES = old_limit
check(path is None and "too large" in (err or ""), "oversized upload is rejected clearly", err)

if Image is None:
    print("  SKIP  conversion cases (Pillow not available)")
else:
    src = Image.new("RGB", (24, 12), (10, 200, 30))
    for mime, fmt in (("image/webp", "WEBP"), ("image/gif", "GIF"),
                      ("image/bmp", "BMP"), ("image/tiff", "TIFF")):
        buf = io.BytesIO()
        src.save(buf, format=fmt)
        path, err = uploads.decode_upload_image(data_url(mime, buf.getvalue()))
        good = err is None and path and path.endswith(".png")
        if good:
            with Image.open(path) as out:
                good = out.format == "PNG" and out.size == (24, 12)
        check(good, f"{mime} is converted to a real png", err or (path or ""))

    path, err = uploads.decode_upload_image(data_url("image/webp", b"not an image"))
    check(path is None and "unsupported image type" in (err or ""),
          "an undecodable image payload is rejected clearly", err)

    saved = uploads.Image
    uploads.Image = None
    path, err = uploads.decode_upload_image(data_url("image/webp", b"whatever"))
    uploads.Image = saved
    check(path is None and "png or jpeg" in (err or ""),
          "without Pillow the fallback error still names usable formats", err)

# No junk left behind: every file written must be a valid image the caller
# would delete, and nothing was written for the rejected cases.
shots = os.listdir(os.path.join(work, "shots")) if os.path.isdir(os.path.join(work, "shots")) else []
check(all(name.endswith((".png", ".jpg")) for name in shots),
      "only image files were written", str(shots))

print()
if failed:
    print(f"{failed} failed, {passed} passed")
    sys.exit(1)
print(f"ALL PASS ({passed} checks)")
PY
