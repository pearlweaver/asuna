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
#   3. the life layer - the face table (real shapes only), the weight
#      cross-fade (converges and clamps), bounded breathing/sway, eased glances,
#      emote keyframes (return to rest, one at a time), the blink scheduler
#      (singles, doubles, the thinking rate), tiny saccades and the wink.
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
const { rmsToMouth, parseHostMessage, nextBlinkDelay, blinkAmount, restPose } = pure;
const {
  EMOTION_SHAPES, FACE_STATES, faceForState, faceValues, fadeWeights, EXPRESSION_FADE_MS,
  breathOffsets, swayOffsets, createGlanceScheduler, EMOTES, EMOTE_NAMES, emoteDuration,
  sampleEmote, createEmotePlayer, createBlinkScheduler, saccadeOffset, nextSaccadeDelay,
  SACCADE_MAX, visemeWeights, winkWeights, mergeOffsets,
} = pure;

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

// --- the arm-lowering pose -------------------------------------------------
// VRM 0.x faces -Z in bone-local space (left arm on -X), VRM 1.0 faces +Z
// (left arm on +X). A 180-degree turn about Y conjugates every rotation: an
// axis a becomes M*a, so z rotations flip (M*Z = -Z) while y rotations keep
// their sign (M*Y = Y). No VRM 1.0 model exists locally; the geometric check
// below pins the elbow direction the mirror rule implies.
const pose0 = Object.fromEntries(restPose("0").map(([n, ax, a]) => [n + "." + ax, a]));
t("the rest pose names both upper arms",
  ["leftUpperArm.z" in pose0, "rightUpperArm.z" in pose0], [true, true]);
t("the two upper arms lower in opposite directions",
  Math.sign(pose0["leftUpperArm.z"]) === -Math.sign(pose0["rightUpperArm.z"]), true);
const degrees = (rad) => (Math.abs(rad) * 180) / Math.PI;
t("the upper arms come down 60-75 degrees",
  [degrees(pose0["leftUpperArm.z"]) >= 60, degrees(pose0["leftUpperArm.z"]) <= 75], [true, true]);
t("a VRM 1.0 pose mirrors z and keeps y",
  JSON.stringify(restPose("1")),
  JSON.stringify(restPose("0").map(([n, ax, a]) => [n, ax, ax === "z" ? -a : a])));

// Geometric check: where does the left forearm actually point? Rotate the
// rest arm by the upper-arm z angle, then bend the elbow about the forearm's
// local Y (which the upper arm turned with it), and look at the z sign - it
// must point toward the model's front (-Z for 0.x, +Z for 1.0). Mirroring the
// elbow y for 1.0 makes the forearm point backward and fails this.
const cross = (a, b) => [a[1] * b[2] - a[2] * b[1], a[2] * b[0] - a[0] * b[2], a[0] * b[1] - a[1] * b[0]];
const dot = (a, b) => a[0] * b[0] + a[1] * b[1] + a[2] * b[2];
const scale = (a, k) => a.map((v) => v * k);
const add = (a, b) => a.map((v, i) => v + b[i]);
const rotateAbout = (v, axis, angle) => { // Rodrigues, axis unit
  const c = Math.cos(angle), s = Math.sin(angle);
  return add(add(scale(v, c), scale(cross(axis, v), s)), scale(axis, dot(axis, v) * (1 - c)));
};
const forearmDirection = (metaVersion) => {
  const angles = Object.fromEntries(restPose(metaVersion).map(([n, ax, a]) => [n + "." + ax, a]));
  const restArm = [metaVersion === "0" ? -1 : 1, 0, 0]; // the left arm in bone-local space
  const z = angles["leftUpperArm.z"];
  const afterUpperArm = rotateAbout(restArm, [0, 0, 1], z);
  const elbowAxis = rotateAbout([0, 1, 0], [0, 0, 1], z); // the forearm's local Y, turned with the arm
  return rotateAbout(afterUpperArm, elbowAxis, angles["leftLowerArm.y"]);
};
for (const version of ["0", "1"]) {
  const front = version === "0" ? -1 : 1;
  t(`the ${version === "0" ? "0.x" : "1.0"} elbow bends toward the model's front`,
    Math.sign(forearmDirection(version)[2]), front);
}

// --- faces: only real shapes, and the cross-fade converges and clamps ------
// The model has no surprised/blush preset, so a face table that names one is a
// bug even though setValue() would silently ignore it.
const faceNames = Object.values(FACE_STATES).flatMap((f) => Object.keys(f));
t("faces only use the model's real shapes", faceNames.every((n) => EMOTION_SHAPES.includes(n)), true);
t("every face weight is within 0..1",
  Object.values(FACE_STATES).flatMap((f) => Object.values(f)).every((w) => w >= 0 && w <= 1), true);
const converge = (from, to, ms) => {
  let w = from;
  for (let elapsed = 0; elapsed < ms; elapsed += 16) w = fadeWeights(w, to, 16);
  return w;
};
t("the fade lands exactly on the target after its duration",
  JSON.stringify(converge({ happy: 1 }, { sad: 0.6 }, EXPRESSION_FADE_MS)), JSON.stringify({ sad: 0.6 }));
t("a half-faded weight is between the two ends",
  (() => { const v = fadeWeights({ happy: 1 }, {}, EXPRESSION_FADE_MS / 2).happy; return v > 0 && v < 1; })(), true);
const wild = fadeWeights({ happy: 9, sad: -3 }, { angry: 4 }, 100);
t("the fade clamps every weight to 0..1",
  Object.values(wild).every((v) => v >= 0 && v <= 1), true);
t("face values are clamped, complete and drop unknown shapes",
  faceValues({ happy: 5, sad: -1, surprised: 1 }),
  { neutral: 0, happy: 1, relaxed: 0, angry: 0, sad: 0 });

// --- idle life: bounded breathing and sway --------------------------------
const breathSamples = Array.from({ length: 2001 }, (_, i) => breathOffsets(i * 0.05));
t("breathing stays within 0.15 rad",
  breathSamples.every((b) => Math.abs(b.spine.x) <= 0.15 && Math.abs(b.chest.x) <= 0.15), true);
t("breathing repeats every 4 s",
  Math.abs(breathOffsets(0.7).spine.x - breathOffsets(4.7).spine.x) < 1e-9, true);
t("breathing actually moves",
  Math.abs(breathOffsets(1).spine.x - breathOffsets(3).spine.x) > 0.05, true);
const swaySamples = Array.from({ length: 2001 }, (_, i) => swayOffsets(i * 0.05));
t("the weight shift stays subtle",
  swaySamples.every((s) => Math.abs(s.hips.y) <= 0.05 && Math.abs(s.hips.z) <= 0.05 &&
    Math.abs(s.spine.z) <= 0.05), true);

// Glance scheduler: starts after 6-14 s, eased, bounded.
const firstGlanceMs = (r) => {
  const scheduler = createGlanceScheduler(() => r);
  for (let ms = 16; ms <= 20000; ms += 16) {
    const g = scheduler.update(16);
    if (Math.abs(g.yaw) > 1e-6 || Math.abs(g.tilt) > 1e-6) return ms;
  }
  return -1;
};
t("the first glance comes after 6-14 s", [firstGlanceMs(0) >= 6000, firstGlanceMs(1) <= 14100], [true, true]);
const easedGlance = createGlanceScheduler(() => 0.75);
let nearStart = 0, midGlance = 0, glanceMax = 0;
for (let ms = 16; ms <= 13200; ms += 16) {
  const g = easedGlance.update(16);
  if (ms === 12016) nearStart = Math.abs(g.yaw);
  if (ms === 13200) midGlance = Math.abs(g.yaw);
  glanceMax = Math.max(glanceMax, Math.abs(g.yaw), Math.abs(g.tilt));
}
t("the glance is eased in", [nearStart < midGlance * 0.2, midGlance > 0.02], [true, true]);
t("the glance stays small", glanceMax <= 0.1, true);

// --- emotes: return to rest, bounded, one at a time ------------------------
t("the emote vocabulary covers the brief", EMOTE_NAMES.length >= 9, true);
t("every emote starts at rest",
  EMOTE_NAMES.every((n) => Object.keys(sampleEmote(n, 0)).length === 0), true);
t("every emote returns to rest at its duration",
  EMOTE_NAMES.every((n) => Object.keys(sampleEmote(n, emoteDuration(n))).length === 0), true);
t("no emote pops on its last frame",
  EMOTE_NAMES.every((n) => Object.values(sampleEmote(n, emoteDuration(n) - 1))
    .every((axes) => Object.values(axes).every((a) => Math.abs(a) < 0.02))), true);
t("emote angles are bounded", (() => {
  let max = 0;
  for (const n of EMOTE_NAMES) {
    for (let ms = 0; ms < emoteDuration(n); ms += 40) {
      for (const axes of Object.values(sampleEmote(n, ms))) {
        for (const a of Object.values(axes)) max = Math.max(max, Math.abs(a));
      }
    }
  }
  return max <= 1.6;
})(), true);
const nod0 = sampleEmote("nod", 140, "0"), nod1 = sampleEmote("nod", 140, "1");
t("a VRM 1.0 emote mirrors x", nod1.head.x, -nod0.head.x);
const emotePlayer = createEmotePlayer();
emotePlayer.play("nod");
emotePlayer.update(100);
emotePlayer.play("shake");
t("a second emote replaces the first instead of stacking",
  JSON.stringify(emotePlayer.update(100)), JSON.stringify(sampleEmote("shake", 100)));
t("the emote player forgets an emote when it ends", (() => {
  const p = createEmotePlayer();
  p.play("nod");
  for (let i = 0; i < 100; i++) p.update(16);
  return p.current() === null;
})(), true);
t("an unknown emote is ignored", createEmotePlayer().play("backflip"), false);

// --- blink scheduler: singles, doubles, and the thinking rate -------------
const blinkEpisodes = (scheduler, ms) => {
  const out = [];
  let inside = false, start = 0;
  for (let t = 16; t <= ms; t += 16) {
    const w = scheduler.update(16);
    if (w > 0 && !inside) { inside = true; start = t; }
    if (w === 0 && inside) { inside = false; out.push([start, t]); }
  }
  return out;
};
const singles = blinkEpisodes(createBlinkScheduler(() => 0.9), 20000);
t("the default blink is a single",
  singles.length >= 2 && singles.slice(1).every(([s], i) => s - singles[i][1] > 1000), true);
const doubles = blinkEpisodes(createBlinkScheduler(() => 0.1), 20000);
t("a double blink keeps the two blinks close together",
  doubles.slice(1).some(([s], i) => s - doubles[i][1] < 150), true);
const blinkCount = (rate) => {
  const scheduler = createBlinkScheduler(() => 0.5);
  scheduler.setRate(rate);
  return blinkEpisodes(scheduler, 30000).length;
};
t("a higher rate blinks more (thinking)", blinkCount(2) > blinkCount(1), true);

// --- saccades: tiny offsets around the camera ------------------------------
const saccades = [0, 0.25, 0.5, 0.75, 1].map((r) => saccadeOffset(() => r));
t("the saccade offsets stay small",
  saccades.every((o) => Math.abs(o.x) <= SACCADE_MAX && Math.abs(o.y) <= SACCADE_MAX), true);
t("the saccade target moves", saccades.some((o) => o.x !== 0 || o.y !== 0), true);
t("the saccade delay is 1-3 s",
  [nextSaccadeDelay(0), nextSaccadeDelay(0.5), nextSaccadeDelay(1)], [1000, 2000, 3000]);

// --- visemes and the wink --------------------------------------------------
t("a silent mouth has no viseme", visemeWeights(0, 1.2), { aa: 0, ih: 0, ou: 0, ee: 0, oh: 0 });
const loudVisemes = [0, 0.7, 1.4].map((ms) => visemeWeights(1, ms));
t("visemes stay within 0..1 and never overdrive",
  loudVisemes.every((v) => Object.values(v).every((x) => x >= 0 && x <= 1) &&
    Object.values(v).reduce((a, b) => a + b, 0) <= 1), true);
t("a wink closes one eye only",
  [winkWeights(0.5).blinkLeft, winkWeights(0.5).blinkRight, winkWeights(0.5).blink], [1, 0, 0]);
t("a wink can use the other eye",
  [winkWeights(0.5, "right").blinkLeft, winkWeights(0.5, "right").blinkRight], [0, 1]);

// --- pose merging ---------------------------------------------------------
const merged = mergeOffsets({ head: { x: 0.1 } }, { head: { x: 0.05, y: 0.2 } });
t("pose layers add instead of replacing", [Math.abs(merged.head.x - 0.15) < 1e-9, merged.head.y], [true, 0.2]);

// --- the emote host method ------------------------------------------------
t("emote is a known host method",
  parseHostMessage({ type: "asuna-avatar", method: "emote", args: ["nod"] }, ORIGIN, ORIGIN),
  { method: "emote", args: ["nod"] });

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
elif [ "$n" -lt 55 ]; then
  bad "all assertions ran" "only $n reported (expected >= 55): $(head -2 <<<"$out" | tr '\n' ' ')"
else
  ok "all assertions ran ($n)"
fi

echo
echo "=================================="
echo "  $pass passed, $fail failed"
[ "$fail" = 0 ] || exit 1
