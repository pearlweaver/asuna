#!/usr/bin/env bash
# Guards the pure helpers behind the Asuna avatar page (ui/avatar/src/pure.js).
#
# The avatar page is a WebGL page and most of it can only be checked by eye,
# but two pieces are decisions rather than pixels and are exactly the ones a
# refactor breaks silently:
#
#   1. rmsToMouth - the lip-sync smoothing. A mouth that follows the raw RMS
#      jitters on every frame, and one smoothed symmetrically lags the speech
#      on the way up as much as it lingers on the way down. So this pins the
#      shape of the curve, not just "it returns a number": silent is closed,
#      loud opens, and the release is measurably SLOWER than the attack.
#   2. parseHostMessage - the trust boundary. The page is embedded in the web
#      UI's iframe and in the Android WebView, and it takes method calls from
#      whatever posts to it. Only the same origin, only the avatar marker,
#      only known methods.
#
# pure.js is extracted to a temp dir and imported as an ES module, so the test
# does not depend on node_modules, on a browser, or on the rest of the page.
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
PURE="$HERE/../ui/avatar/src/pure.js"
WORK=$(mktemp -d); trap 'rm -rf "$WORK"' EXIT

pass=0; fail=0
ok()  { echo "  PASS  $1"; pass=$((pass + 1)); }
bad() { echo "  FAIL  $1"; echo "        $2"; fail=$((fail + 1)); }

if [ ! -f "$PURE" ]; then
  bad "pure.js exists" "not found: $PURE"
  echo
  echo "=================================="
  echo "  $pass passed, $fail failed"
  exit 1
fi
ok "pure.js exists"

cp "$PURE" "$WORK/pure.mjs"

cat > "$WORK/run.mjs" <<'JS'
import { pathToFileURL } from "node:url";
const pure = await import(pathToFileURL(process.argv[2]).href);

const results = [];
const t = (name, actual, expected) => {
  const a = JSON.stringify(actual), e = JSON.stringify(expected);
  results.push({ name, ok: a === e, got: a, want: e });
};
const { rmsToMouth, parseHostMessage, nextBlinkDelay, blinkAmount } = pure;

const ORIGIN = "https://asuna.example";

// --- rmsToMouth: silent closed, loud open, fast attack, slow release --------
t("silence is a closed mouth", rmsToMouth(0, 0), 0);
t("a loud frame opens the mouth", rmsToMouth(0.9, 0) > 0.5, true);
t("louder opens further", rmsToMouth(0.9, 0) > rmsToMouth(0.3, 0), true);
t("the output stays within 0..1", [rmsToMouth(10, 0) <= 1, rmsToMouth(-10, 0) >= 0], [true, true]);

// Two-step comparison, not one: a single step cannot separate "fast" from
// "slow" when both start at 0. Attack twice toward 0.8 and release twice from
// 0.8 toward 0; the attack must have closed more of its gap than the release
// has. Mutation: swap the two factors in rmsToMouth -> red.
const a1 = rmsToMouth(0.8, 0), a2 = rmsToMouth(0.8, a1);
const r1 = rmsToMouth(0, 0.8), r2 = rmsToMouth(0, r1);
t("attack closes more of the gap than release after two steps", (0.8 - a2) < r2, true);

// --- parseHostMessage: the trust boundary --------------------------------
const iframeMsg = { type: "asuna-avatar", method: "play", args: ["/api/audio/a.mp3", "turn-1"] };
t("the iframe shape is accepted", parseHostMessage(iframeMsg, ORIGIN, ORIGIN),
  { method: "play", args: ["/api/audio/a.mp3", "turn-1"] });
t("setToken is a known method",
  parseHostMessage({ type: "asuna-avatar", method: "setToken", args: ["tok"] }, ORIGIN, ORIGIN),
  { method: "setToken", args: ["tok"] });
t("missing args default to an empty list",
  parseHostMessage({ type: "asuna-avatar", method: "stop" }, ORIGIN, ORIGIN),
  { method: "stop", args: [] });
t("another origin is rejected", parseHostMessage(iframeMsg, "https://evil.example", ORIGIN), null);
t("another message marker is rejected",
  parseHostMessage({ type: "other-page", method: "play", args: [] }, ORIGIN, ORIGIN), null);
t("an unknown method is ignored",
  parseHostMessage({ type: "asuna-avatar", method: "formatDisk", args: [] }, ORIGIN, ORIGIN), null);
t("a non-string method is rejected",
  parseHostMessage({ type: "asuna-avatar", method: 7 }, ORIGIN, ORIGIN), null);
t("non-object payloads are rejected",
  [parseHostMessage(null, ORIGIN, ORIGIN), parseHostMessage("asuna-avatar", ORIGIN, ORIGIN),
   parseHostMessage(42, ORIGIN, ORIGIN)], [null, null, null]);

// --- the blink timer ------------------------------------------------------
t("the blink delay stays within 2-6 s",
  [nextBlinkDelay(0), nextBlinkDelay(0.5), nextBlinkDelay(1)], [2000, 4000, 6000]);
t("the blink closes and reopens",
  [blinkAmount(0), blinkAmount(0.5), blinkAmount(1)], [0, 1, 0]);

let failed = 0;
for (const r of results) {
  process.stdout.write((r.ok ? "PASS" : "FAIL") + "\t" + r.name +
    (r.ok ? "" : "\n\tgot  " + r.got + "\n\twant " + r.want) + "\n");
  if (!r.ok) failed++;
}
process.stdout.write("TOTAL\t" + results.length + "\t" + failed + "\n");
JS

out=$(node "$WORK/run.mjs" "$WORK/pure.mjs" 2>&1); status=$?
tab=$'\t'
n=0
while IFS="$tab" read -r state name rest; do
  case "$state" in
    PASS) ok "$name"; n=$((n + 1)) ;;
    FAIL) bad "$name" "$(awk -v nm="$name" -F'\t' '$1=="FAIL" && $2==nm {getline g; getline w; print g " " w}' <<<"$out")" ;;
    TOTAL) : ;;
  esac
done <<<"$out"
if [ "$status" -ne 0 ] && [ "$n" -eq 0 ]; then
  bad "the pure helpers load and run" "$(head -5 <<<"$out" | tr '\n' ' ')"
elif [ "$n" -lt 15 ]; then
  bad "all assertions ran" "only $n reported (expected >= 15): $(head -2 <<<"$out" | tr '\n' ' ')"
else
  ok "all assertions ran ($n)"
fi

echo
echo "=================================="
echo "  $pass passed, $fail failed"
[ "$fail" = 0 ] || exit 1
