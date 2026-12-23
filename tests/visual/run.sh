#!/usr/bin/env bash
# Visual regression for the web companion UI.
#
# Renders the page assembled exactly like Nix does (HTML + CSS + JS spliced by
# marker) in headless Firefox at a fixed viewport, and compares the screenshot
# against a committed baseline pixel-by-pixel (a tiny tolerance for
# anti-aliasing, not a byte hash: the PNG bytes change with any encoder
# detail). The page is served locally with `connect-src 'none'`, so the
# screenshot always shows the same offline state no matter whether a daemon
# happens to be running.
#
# Usage:
#   bash tests/visual/run.sh            # compare (SKIP without firefox)
#   bash tests/visual/run.sh --update   # rewrite the baseline deliberately
#
# A failure writes the actual shot and a diff image under /tmp/asuna-visual/.
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$HERE/../.." && pwd)"
BASELINE="$HERE/baseline/companion-gate.png"
UPDATE=0
[ "${1:-}" = "--update" ] && UPDATE=1

FIREFOX="$(command -v firefox || true)"
if [ -z "$FIREFOX" ]; then
  echo "  SKIP  firefox is not available"
  exit 0
fi

WORK=$(mktemp -d)
SERVER_PID=""
cleanup() {
  [ -n "$SERVER_PID" ] && kill "$SERVER_PID" 2>/dev/null
  rm -rf "$WORK"
}
trap cleanup EXIT

# --- 1. assemble the page exactly like nix/asuna.nix ----------------------
python3 - "$REPO/ui/asuna-companion.html" "$REPO/ui/asuna-companion.css" \
  "$REPO/ui/asuna-companion.js" "$WORK/page.html" <<'PY'
import sys

html_path, css_path, js_path, out_path = sys.argv[1:5]
read = lambda p: open(p, "rb").read()
page = read(html_path).replace(
    b"/* @@ASUNA_CSS@@ */", read(css_path)
).replace(
    b"// @@ASUNA_JS@@", read(js_path)
)
open(out_path, "wb").write(page)
PY
[ -s "$WORK/page.html" ] || { echo "  FAIL  the page assembles"; exit 1; }

# --- 2. serve it locally, with no network access from the page ------------
python3 - "$WORK" <<'PY' &
import functools
import http.server
import os
import sys

directory = sys.argv[1]


class Handler(http.server.SimpleHTTPRequestHandler):
    def __init__(self, *args, **kwargs):
        super().__init__(*args, directory=directory, **kwargs)

    def end_headers(self):
        # The page must render the same offline state everywhere: without
        # this, a running daemon would change the gate's status line.
        self.send_header("Content-Security-Policy", "connect-src 'none'")
        super().end_headers()

    def log_message(self, *args):
        pass


server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
with open(os.path.join(directory, "port"), "w") as f:
    f.write(str(server.server_address[1]))
server.serve_forever()
PY
SERVER_PID=$!
for _ in $(seq 50); do
  [ -s "$WORK/port" ] && break
  sleep 0.1
done
PORT=$(cat "$WORK/port" 2>/dev/null || true)
if [ -z "$PORT" ]; then
  echo "  FAIL  the local page server started"
  exit 1
fi

# --- 3. screenshot -------------------------------------------------------
mkdir -p "$WORK/profile"
"$FIREFOX" --headless --profile "$WORK/profile" --window-size=1280,900 \
  --screenshot "$WORK/shot.png" \
  "http://127.0.0.1:$PORT/page.html" >"$WORK/firefox.log" 2>&1
if [ ! -s "$WORK/shot.png" ]; then
  echo "  FAIL  firefox produced a screenshot"
  tail -5 "$WORK/firefox.log"
  exit 1
fi

# --- 4. compare (or update) ----------------------------------------------
python3 - "$BASELINE" "$WORK/shot.png" "$UPDATE" <<'PY'
import os
import shutil
import sys

from PIL import Image, ImageChops

baseline_path, shot_path, update = sys.argv[1], sys.argv[2], sys.argv[3] == "1"
shot = Image.open(shot_path).convert("RGB")

if not os.path.exists(baseline_path) or update:
    os.makedirs(os.path.dirname(baseline_path), exist_ok=True)
    Image.open(shot_path).save(baseline_path)
    print(f"  {'UPDATED' if update else 'CREATED'}  baseline {baseline_path}")
    sys.exit(0)

baseline = Image.open(baseline_path).convert("RGB")
if baseline.size != shot.size:
    print(f"  FAIL  viewport size {baseline.size} -> {shot.size}")
    sys.exit(1)

diff = ImageChops.difference(baseline, shot).convert("L")
histogram = diff.histogram()
changed = sum(histogram[16:])  # pixels differing by more than 15/255
ratio = changed / (shot.size[0] * shot.size[1])
tolerance = 0.002
if ratio <= tolerance:
    print(f"  PASS  the gate matches its baseline ({ratio:.4%} pixels changed)")
    sys.exit(0)

out_dir = "/tmp/asuna-visual"
os.makedirs(out_dir, exist_ok=True)
shot.save(os.path.join(out_dir, "actual.png"))
diff.save(os.path.join(out_dir, "diff.png"))
print(
    f"  FAIL  the gate matches its baseline ({ratio:.2%} pixels changed, "
    f"tolerance {tolerance:.2%}) - see {out_dir}/actual.png and diff.png; "
    "rerun with --update after reviewing"
)
sys.exit(1)
PY
