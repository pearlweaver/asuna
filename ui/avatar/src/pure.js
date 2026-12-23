// Pure helpers for the avatar page. No DOM, no three.js, no imports - this
// file is imported by main.js and extracted by tests/test_avatar_page.sh so the
// decisions that a refactor breaks silently (the lip-sync curve, the host trust
// boundary, the blink timer) are node-testable without a browser.

// The methods the host may call through a postMessage / AsunaHost message.
// Anything not named here is ignored by parseHostMessage, so the page never
// dispatches to a method that merely happens to exist on window.AsunaAvatar.
// "emote" is additive: an older host that never sends it behaves exactly as
// before, and the web UI can ask for a nod/laugh/wave without a clip.
export const HOST_METHODS = Object.freeze(["setToken", "setState", "play", "stop", "emote"]);

// Lip-sync smoothing factors, as a fraction of the remaining gap per frame.
// The attack is fast so the mouth opens on the first voiced frame; the release
// is much slower so it does not chatter closed between syllables. The test
// asserts the RELATIONSHIP (release slower than attack), not these numbers.
const MOUTH_ATTACK = 0.6;
const MOUTH_RELEASE = 0.1;

// One step of the mouth expression from the audio RMS. Returns 0..1: the RMS
// is clamped (a loud recording can exceed 1 after a gain is applied), and prev
// is clamped too so a bad caller cannot push the expression out of range.
export function rmsToMouth(rms, prev = 0) {
  const level = Number.isFinite(rms) ? Math.min(1, Math.max(0, rms)) : 0;
  const base = Number.isFinite(prev) ? Math.min(1, Math.max(0, prev)) : 0;
  const factor = level > base ? MOUTH_ATTACK : MOUTH_RELEASE;
  return base + (level - base) * factor;
}

// Decides whether a window "message" event is really a host call, and returns
// {method, args} or null. It is the page's whole trust boundary: the avatar is
// embedded by the web UI's iframe and by the Android WebView, and both talk to
// it through messages, so origin, marker and method are all checked here
// rather than at each call site.
//
// `origin` is event.origin and `allowedOrigin` is location.origin - passed in
// rather than read from a global so the rule is testable in node.
export function parseHostMessage(data, origin, allowedOrigin) {
  if (origin !== allowedOrigin) return null;
  if (!data || typeof data !== "object" || Array.isArray(data)) return null;
  if (data.type !== "asuna-avatar") return null;
  if (typeof data.method !== "string" || !HOST_METHODS.includes(data.method)) return null;
  const args = Array.isArray(data.args) ? data.args : [];
  return { method: data.method, args };
}

// Blink timing: a random gap of 2-6 s between blinks, each blink ~120 ms
// (closed at the halfway point). `random` is injectable for the test.
const BLINK_MIN_MS = 2000;
const BLINK_MAX_MS = 6000;

// The arm-lowering rest pose, in the normalized humanoid rig's bone-local
// space (whose rest rotations are identity by construction).
//
// The signs depend on the VRM version, which is why this lives here where the
// test can see it: VRM 0.x faces -Z in bone-local space, so its left arm is on
// -X. VRM 1.0 is the same skeleton turned 180 degrees about Y, so its left arm
// is on +X. A 180-degree turn conjugates every rotation - an axis a becomes
// M*a - and M*Z = -Z while M*Y = Y: z rotations mirror between the versions,
// y rotations keep their sign. rotateVRM0() only turns the scene; it does not
// change bone-local space, so it cannot be relied on to fix this.
//
// No VRM 1.0 model is available locally: the 0.x pose is screenshot-verified,
// the 1.0 side is reasoned from the rig conventions (VRMHumanoidRig.
// _setupTransforms builds identity-rest normalized bones) and pinned by the
// mirror and elbow-direction tests.
export const ARM_DOWN = 1.3; // ~75 deg, inside the brief's 60-75
export const ELBOW_IN = 0.18;
export const ELBOW_FORWARD = 0.15;

export function restPose(metaVersion) {
  const mirror = metaVersion === "0" ? 1 : -1;
  return [
    ["leftUpperArm", "z", mirror * ARM_DOWN],
    ["rightUpperArm", "z", -mirror * ARM_DOWN],
    ["leftLowerArm", "z", mirror * ELBOW_IN],
    ["rightLowerArm", "z", -mirror * ELBOW_IN],
    // Not mirrored: the y axis survives the 180-degree turn.
    ["leftLowerArm", "y", -ELBOW_FORWARD],
    ["rightLowerArm", "y", ELBOW_FORWARD],
  ];
}

export function nextBlinkDelay(random = Math.random()) {
  const r = Number.isFinite(random) ? Math.min(1, Math.max(0, random)) : 0;
  return Math.round(BLINK_MIN_MS + r * (BLINK_MAX_MS - BLINK_MIN_MS));
}

// The eyelid weight for a blink at `progress` 0..1: fully closed at the
// halfway point, open at both ends.
export function blinkAmount(progress) {
  const p = Number.isFinite(progress) ? Math.min(1, Math.max(0, progress)) : 0;
  return p < 0.5 ? p * 2 : (1 - p) * 2;
}

// ---------------------------------------------------------------------------
// Life: expressions, idle motion, emotes, blinking, saccades.
//
// Everything below is a decision that a refactor breaks silently, so it lives
// here instead of in avatar.js: the face table, the cross-fade, the breathing
// curve, the emote keyframes and the blink scheduler. avatar.js only applies
// the returned numbers to three-vrm objects.
// ---------------------------------------------------------------------------

const clamp01 = (value) => (Number.isFinite(value) ? Math.min(1, Math.max(0, value)) : 0);

// --- faces -----------------------------------------------------------------

// The emotion shapes this model really has. VRM 0.x preset names are mapped
// by three-vrm: joy->happy, fun->relaxed, sorrow->sad, and the visemes
// a/i/u/e/o->aa/ih/ou/ee/oh. The model's "Surprised"/"Extra" groups are custom
// shapes (preset "unknown"), so they are deliberately not in this table.
export const EMOTION_SHAPES = Object.freeze(["neutral", "happy", "relaxed", "angry", "sad"]);

// What each call state should feel like. Weights are small on purpose: a VRM
// face at full weight looks like a mask, and these are moods, not caricatures.
// thinking leans on angry at a very low weight because this model has no
// brow-raise shape - at 0.1 it reads as concentration, not anger.
export const FACE_STATES = Object.freeze({
  idle: Object.freeze({}),
  listening: Object.freeze({ neutral: 0.2, happy: 0.15, relaxed: 0.1 }),
  thinking: Object.freeze({ angry: 0.1, relaxed: 0.04 }),
  speaking: Object.freeze({ happy: 0.4 }),
  error: Object.freeze({ sad: 0.65 }),
  callStart: Object.freeze({ happy: 0.55 }),
  callEnd: Object.freeze({ neutral: 0.5 }),
});

// The target weights for a state, clamped and copied (callers may mutate the
// result while cross-fading).
export function faceForState(state) {
  const face = FACE_STATES[state] || FACE_STATES.idle;
  const out = {};
  for (const [name, weight] of Object.entries(face)) out[name] = clamp01(weight);
  return out;
}

// A full shape map for the expression manager: every emotion shape gets a
// number, shapes we do not drive are absent. Unknown names in `weights` are
// dropped rather than forwarded to the model.
export function faceValues(weights = {}) {
  const out = {};
  for (const name of EMOTION_SHAPES) out[name] = clamp01(weights[name]);
  return out;
}

// One cross-fade step, moving every weight toward its target at a fixed
// units-per-ms rate (1 / durationMs). Unlike a proportional lerp this lands
// EXACTLY on the target once the elapsed time reaches the duration, no matter
// how the frames were sliced - a face never sits a few percent off forever.
export const EXPRESSION_FADE_MS = 250;

export function fadeWeights(current = {}, target = {}, dtMs, durationMs = EXPRESSION_FADE_MS) {
  const step = durationMs > 0 ? Math.min(1, Math.max(0, Number(dtMs) || 0) / durationMs) : 1;
  const names = new Set([...Object.keys(current || {}), ...Object.keys(target || {})]);
  const out = {};
  for (const name of names) {
    const from = clamp01(current[name]);
    const to = clamp01(target[name]);
    const delta = to - from;
    const next = Math.abs(delta) <= step ? to : from + Math.sign(delta) * step;
    // Keep the map sparse: a shape that faded out completely is dropped, so a
    // converged fade deep-equals the target table.
    if (next !== 0) out[name] = clamp01(next);
  }
  return out;
}

// --- breathing and sway ----------------------------------------------------

export const BREATH_PERIOD = 4; // seconds
export const BREATH_AMPLITUDE = 0.15; // rad, split across spine and chest

// The breathing cycle at time t (seconds). Spine and chest are out of phase so
// the ribcage opens after the lower back starts to move - one sine on both
// bones looks like a hinge.
export function breathOffsets(t) {
  const time = Number.isFinite(t) ? Math.max(0, t) : 0;
  const phase = (time / BREATH_PERIOD) * Math.PI * 2;
  return {
    spine: { x: Math.sin(phase) * BREATH_AMPLITUDE * 0.6 },
    chest: { x: Math.sin(phase - 0.7) * BREATH_AMPLITUDE * 0.5 },
  };
}

// The slow weight shift. Two incommensurate periods for the hip twist and the
// side lean, so the body never returns to the same pose on a short cycle.
export function swayOffsets(t) {
  const time = Number.isFinite(t) ? Math.max(0, t) : 0;
  return {
    hips: { y: Math.sin(time * 0.27) * 0.03, z: Math.sin(time * 0.19 + 1.3) * 0.02 },
    spine: { z: Math.sin(time * 0.23 + 0.4) * 0.025 },
  };
}

// The full idle layer at time t: breathing, sway, and a glance (from the
// scheduler below). Returned as bone-local euler offsets to ADD on top of the
// rest pose.
export function idleOffsets(t, glance = {}) {
  const time = Number.isFinite(t) ? Math.max(0, t) : 0;
  const breath = breathOffsets(time);
  const sway = swayOffsets(time);
  const yaw = Number.isFinite(glance.yaw) ? glance.yaw : 0;
  const tilt = Number.isFinite(glance.tilt) ? glance.tilt : 0;
  return {
    hips: { y: sway.hips.y, z: sway.hips.z },
    spine: { x: breath.spine.x, z: sway.spine.z },
    chest: { x: breath.chest.x },
    neck: { y: yaw * 0.35, z: tilt * 0.35 },
    head: { x: Math.sin(time * 0.7) * 0.02, y: yaw * 0.65, z: tilt * 0.65 },
  };
}

// --- glance ----------------------------------------------------------------

const GLANCE_MIN_MS = 6000;
const GLANCE_MAX_MS = 14000;
const GLANCE_DURATION_MS = 2400;
const GLANCE_YAW = 0.1;
const GLANCE_TILT = 0.06;

function glanceDelay(random) {
  const r = Number.isFinite(random) ? Math.min(1, Math.max(0, random)) : 0;
  return GLANCE_MIN_MS + r * (GLANCE_MAX_MS - GLANCE_MIN_MS);
}

// Every 6-14 s the head glances away for ~2.4 s, eased in and out with a sine
// envelope (so it never snaps). Stateful, but pure: the randomness is injected.
export function createGlanceScheduler(random = Math.random) {
  const roll = () => clamp01(Number(random()));
  let wait = glanceDelay(roll());
  let elapsed = -1; // -1: waiting, >= 0: inside a glance
  let yaw = 0;
  let tilt = 0;
  return {
    update(dtMs) {
      const dt = Math.max(0, Number(dtMs) || 0);
      if (elapsed < 0) {
        wait -= dt;
        if (wait <= 0) {
          elapsed = 0;
          yaw = (roll() * 2 - 1) * GLANCE_YAW;
          tilt = (roll() * 2 - 1) * GLANCE_TILT;
        }
      } else {
        elapsed += dt;
        if (elapsed >= GLANCE_DURATION_MS) {
          elapsed = -1;
          wait = glanceDelay(roll());
        }
      }
      const u = elapsed < 0 ? 0 : Math.min(1, elapsed / GLANCE_DURATION_MS);
      const envelope = Math.sin(Math.PI * u);
      return { yaw: yaw * envelope, tilt: tilt * envelope };
    },
  };
}

// --- emotes ----------------------------------------------------------------

// A VRM 0.x model faces -Z in bone-local space and a 1.0 model faces +Z (see
// restPose above). The keyframes are authored on the 0.x model; for 1.0 the X
// and Z axes conjugate to their negatives while Y keeps its sign.
export function mirrorAngle(metaVersion, axis, angle) {
  if (!Number.isFinite(angle)) return 0;
  if (metaVersion === "0") return angle;
  return axis === "y" ? angle : -angle;
}

// Procedural bone keyframes on the NORMALIZED humanoid bones, as offsets from
// the rest pose. Each channel is [timeMs, radians] and is sampled with
// smoothstep easing. Every emote starts and ends at zero so it always returns
// to rest; the table is the whole vocabulary the host can trigger.
export const EMOTES = Object.freeze({
  nod: {
    duration: 900,
    bones: {
      neck: { x: [[0, 0], [140, -0.07], [320, 0.02], [540, -0.05], [900, 0]] },
      head: { x: [[0, 0], [140, -0.12], [320, 0.03], [540, -0.09], [900, 0]] },
    },
  },
  shake: {
    duration: 1000,
    bones: {
      neck: { y: [[0, 0], [160, 0.1], [380, -0.1], [600, 0.08], [1000, 0]] },
      head: { y: [[0, 0], [160, 0.16], [380, -0.16], [600, 0.12], [1000, 0]] },
    },
  },
  bow: {
    duration: 1700,
    bones: {
      spine: { x: [[0, 0], [300, -0.22], [800, -0.28], [1200, -0.1], [1700, 0]] },
      chest: { x: [[0, 0], [300, -0.12], [800, -0.16], [1200, -0.05], [1700, 0]] },
      neck: { x: [[0, 0], [300, -0.08], [800, -0.1], [1200, -0.03], [1700, 0]] },
      head: { x: [[0, 0], [300, -0.06], [800, -0.08], [1200, -0.02], [1700, 0]] },
    },
  },
  wave: {
    duration: 1800,
    bones: {
      rightUpperArm: {
        z: [[0, 0], [250, 0.9], [1500, 0.9], [1800, 0]],
        x: [[0, 0], [250, -0.15], [1500, -0.15], [1800, 0]],
      },
      rightLowerArm: {
        z: [[0, 0], [250, 0.45], [400, 0.65], [550, 0.45], [700, 0.65], [850, 0.45],
          [1000, 0.65], [1150, 0.45], [1300, 0.65], [1500, 0.5], [1800, 0]],
      },
      rightHand: {
        z: [[0, 0], [250, 0.1], [550, -0.15], [850, 0.1], [1150, -0.15], [1500, 0], [1800, 0]],
      },
    },
  },
  shrug: {
    duration: 1300,
    bones: {
      leftShoulder: { z: [[0, 0], [200, -0.12], [900, -0.12], [1300, 0]] },
      rightShoulder: { z: [[0, 0], [200, 0.12], [900, 0.12], [1300, 0]] },
      leftUpperArm: { z: [[0, 0], [200, -0.15], [900, -0.15], [1300, 0]] },
      rightUpperArm: { z: [[0, 0], [200, 0.15], [900, 0.15], [1300, 0]] },
      leftLowerArm: { y: [[0, 0], [200, 0.2], [900, 0.2], [1300, 0]] },
      rightLowerArm: { y: [[0, 0], [200, -0.2], [900, -0.2], [1300, 0]] },
      head: {
        x: [[0, 0], [200, 0.04], [900, 0.04], [1300, 0]],
        z: [[0, 0], [200, 0.05], [900, 0.05], [1300, 0]],
      },
    },
  },
  laugh: {
    duration: 1200,
    bones: {
      head: {
        x: [[0, 0], [200, 0.14], [450, 0.08], [700, 0.13], [1200, 0]],
        z: [[0, 0], [200, 0.03], [450, -0.02], [700, 0.03], [1200, 0]],
      },
      neck: { x: [[0, 0], [200, 0.06], [1200, 0]] },
      chest: { x: [[0, 0], [200, 0.05], [400, 0.02], [600, 0.05], [1200, 0]] },
      spine: { x: [[0, 0], [200, 0.04], [1200, 0]] },
      leftShoulder: { z: [[0, 0], [200, -0.06], [400, 0], [600, -0.06], [1200, 0]] },
      rightShoulder: { z: [[0, 0], [200, 0.06], [400, 0], [600, 0.06], [1200, 0]] },
    },
  },
  thinking: {
    duration: 2000,
    bones: {
      rightUpperArm: {
        z: [[0, 0], [300, 0.75], [1500, 0.75], [2000, 0]],
        y: [[0, 0], [300, -0.25], [1500, -0.25], [2000, 0]],
      },
      rightLowerArm: {
        z: [[0, 0], [300, 0.9], [1500, 0.9], [2000, 0]],
        y: [[0, 0], [300, 0.35], [1500, 0.35], [2000, 0]],
      },
      rightHand: { z: [[0, 0], [300, 0.2], [1500, 0.2], [2000, 0]] },
      head: {
        z: [[0, 0], [300, 0.08], [1500, 0.08], [2000, 0]],
        x: [[0, 0], [300, -0.03], [1500, -0.03], [2000, 0]],
      },
      neck: { z: [[0, 0], [300, 0.04], [1500, 0.04], [2000, 0]] },
    },
  },
  shy: {
    duration: 1700,
    bones: {
      head: {
        y: [[0, 0], [350, 0.22], [1200, 0.22], [1700, 0]],
        z: [[0, 0], [350, 0.08], [1200, 0.08], [1700, 0]],
        x: [[0, 0], [350, -0.08], [1200, -0.08], [1700, 0]],
      },
      neck: { y: [[0, 0], [350, 0.1], [1200, 0.1], [1700, 0]] },
      chest: { z: [[0, 0], [350, 0.03], [1200, 0.03], [1700, 0]] },
    },
  },
  wink: {
    duration: 600,
    bones: {
      head: { z: [[0, 0], [150, 0.07], [400, 0.05], [600, 0]] },
    },
  },
});

export const EMOTE_NAMES = Object.freeze(Object.keys(EMOTES));

export function emoteDuration(name) {
  const emote = EMOTES[name];
  return emote ? emote.duration : 0;
}

// One channel at time t: linear time between keys, smoothstep on the value so
// the motion eases at both ends of every segment.
function sampleChannel(keys, tMs) {
  if (!keys || keys.length === 0) return 0;
  if (tMs <= keys[0][0]) return keys[0][1];
  for (let i = 1; i < keys.length; i++) {
    const [t1, v1] = keys[i];
    if (tMs <= t1) {
      const [t0, v0] = keys[i - 1];
      const u = t1 === t0 ? 1 : (tMs - t0) / (t1 - t0);
      const eased = u * u * (3 - 2 * u);
      return v0 + (v1 - v0) * eased;
    }
  }
  return keys[keys.length - 1][1];
}

// The emote's bone offsets at time t, as { bone: {x,y,z} }. Past the duration
// the result is empty - literally the rest pose - so a late frame can never
// leave the avatar frozen mid-gesture.
export function sampleEmote(name, tMs, metaVersion = "0") {
  const emote = EMOTES[name];
  const out = {};
  if (!emote) return out;
  const t = Number.isFinite(tMs) ? Math.max(0, tMs) : 0;
  if (t >= emote.duration) return out;
  for (const [bone, axes] of Object.entries(emote.bones)) {
    for (const [axis, keys] of Object.entries(axes)) {
      const angle = mirrorAngle(metaVersion, axis, sampleChannel(keys, t));
      if (angle !== 0) (out[bone] ||= {})[axis] = angle;
    }
  }
  return out;
}

// A one-slot emote queue: a new emote interrupts the old one, and two emotes
// can never be summed into the same bone.
export function createEmotePlayer() {
  let active = null;
  return {
    play(name) {
      if (!EMOTES[name]) return false;
      active = { name, t: 0 };
      return true;
    },
    update(dtMs, metaVersion = "0") {
      if (!active) return {};
      active.t += Math.max(0, Number(dtMs) || 0);
      const pose = sampleEmote(active.name, active.t, metaVersion);
      if (active.t >= emoteDuration(active.name)) active = null;
      return pose;
    },
    current() {
      return active ? active.name : null;
    },
    stop() {
      active = null;
    },
  };
}

// --- wink ------------------------------------------------------------------

export const WINK_MS = 260;

// The eyelid overlay for a wink: one eye closes and reopens on the same
// envelope as a blink, the other stays open. `side` is "left" or "right".
export function winkWeights(progress, side = "left") {
  const p = Number.isFinite(progress) ? Math.min(1, Math.max(0, progress)) : 0;
  const amount = blinkAmount(p);
  return {
    blink: 0,
    blinkLeft: side === "right" ? 0 : amount,
    blinkRight: side === "right" ? amount : 0,
  };
}

// --- blink scheduler -------------------------------------------------------

export const BLINK_MS = 120;
export const DOUBLE_BLINK_GAP_MS = 90;
export const DOUBLE_BLINK_CHANCE = 0.25;

// A blink state machine: mostly single blinks, sometimes a double, with the
// wait shortened by `rate` (the thinking state raises it). Injected random so
// the test can force a single and a double deterministically.
export function createBlinkScheduler(random = Math.random) {
  const roll = () => clamp01(Number(random()));
  let wait = nextBlinkDelay(roll());
  let mode = "wait"; // wait | blink | gap
  let remaining = 0;
  let started = 0;
  let doubleNext = false;
  let rate = 1;

  return {
    setRate(value) {
      rate = Number.isFinite(value) ? Math.min(3, Math.max(0.25, value)) : 1;
    },
    update(dtMs) {
      let dt = Math.max(0, Number(dtMs) || 0);
      if (mode === "wait") {
        wait -= dt * rate;
        if (wait > 0) return 0;
        dt = -wait / rate; // only the time past the wait is spent blinking
        mode = "blink";
        started = 0;
        remaining = BLINK_MS;
        doubleNext = roll() < DOUBLE_BLINK_CHANCE;
      }
      while (dt > 0 && mode !== "wait") {
        const spend = Math.min(dt, remaining);
        remaining -= spend;
        dt -= spend;
        if (mode === "blink") started += spend;
        if (remaining <= 0) {
          if (mode === "blink") {
            started = BLINK_MS;
            if (doubleNext) {
              doubleNext = false;
              mode = "gap";
              remaining = DOUBLE_BLINK_GAP_MS;
            } else {
              mode = "wait";
              wait = nextBlinkDelay(roll());
            }
          } else {
            mode = "blink";
            started = 0;
            remaining = BLINK_MS;
          }
        }
      }
      return mode === "blink" ? blinkAmount(started / BLINK_MS) : 0;
    },
  };
}

// --- saccades --------------------------------------------------------------

// World units at the camera distance (~1.5 m): about one degree. Small enough
// that the eyes still read as looking at the viewer.
export const SACCADE_MAX = 0.025;

export function saccadeOffset(random = Math.random) {
  const roll = () => clamp01(Number(random()));
  return { x: (roll() * 2 - 1) * SACCADE_MAX, y: (roll() * 2 - 1) * SACCADE_MAX };
}

export function nextSaccadeDelay(random = Math.random()) {
  const r = clamp01(random);
  return 1000 + r * 2000; // 1-3 s
}

// --- visemes ---------------------------------------------------------------

// The mouth shapes for one frame. The open vowel carries the RMS; ih/ou trade
// a little weight on a fast oscillator so the mouth is not one rigid hole.
// The weights always sum to the level, so they can never overdrive the face.
export function visemeWeights(level, t) {
  const v = clamp01(level);
  const wobble = Math.sin((Number.isFinite(t) ? t : 0) * 6.5) * 0.5 + 0.5;
  return {
    aa: v * 0.8,
    ih: v * 0.1 * wobble,
    ou: v * 0.1 * (1 - wobble),
    ee: 0,
    oh: 0,
  };
}

// --- pose merging ----------------------------------------------------------

// Adds bone/axis offsets from several layers (rest + idle + emote) into one
// pose. Later layers win nothing: they add, so an emote plays on top of the
// idle motion instead of replacing it.
export function mergeOffsets(...poses) {
  const out = {};
  for (const pose of poses) {
    if (!pose) continue;
    for (const [bone, axes] of Object.entries(pose)) {
      const target = (out[bone] ||= {});
      for (const [axis, angle] of Object.entries(axes)) {
        if (!Number.isFinite(angle)) continue;
        target[axis] = (target[axis] || 0) + angle;
      }
    }
  }
  return out;
}
