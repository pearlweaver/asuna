// The VRM model: loading, VRM 0.x compatibility, and the per-frame life
// (breathing, sway, glances, blinks, saccades, expressions, emotes).
//
// Loading goes through fetch rather than loader.load() because the daemon
// serves the VRM behind bearer auth - the loader would have no way to send the
// Authorization header - so the bytes are fetched here and handed to
// loader.parse().
//
// The decisions worth testing (face tables, cross-fade, keyframes, blink
// scheduling) live in pure.js; this file only reads their output and writes
// rotations/weights onto three-vrm objects.
import { Vector3 } from "three";
import { GLTFLoader } from "three/addons/loaders/GLTFLoader.js";
import { VRMLoaderPlugin, VRMUtils } from "@pixiv/three-vrm";
import {
  EMOTION_SHAPES,
  WINK_MS,
  createBlinkScheduler,
  createEmotePlayer,
  createGlanceScheduler,
  faceForState,
  faceValues,
  fadeWeights,
  idleOffsets,
  mergeOffsets,
  nextSaccadeDelay,
  restPose,
  saccadeOffset,
  visemeWeights,
  winkWeights,
} from "./pure.js";

// How fast the eyes blink in each state. Thinking is the one the brief calls
// out: a fast blink reads as active thought, not drowsiness.
const BLINK_RATE = { idle: 1, listening: 1, thinking: 1.8, speaking: 1.15, error: 1 };
const VISEME_SHAPES = ["aa", "ih", "ou", "ee", "oh"];

// Every bone any layer may touch. The full list is applied each frame even
// when a layer is quiet, so a finished emote is reset to rest instead of
// freezing mid-gesture.
const POSED_BONES = [
  "hips", "spine", "chest", "upperChest", "neck", "head",
  "leftShoulder", "rightShoulder",
  "leftUpperArm", "rightUpperArm", "leftLowerArm", "rightLowerArm",
  "leftHand", "rightHand",
];

export function createAvatar({ scene, camera }) {
  let vrm = null;
  let disposed = false;
  let time = 0;
  let mouth = 0;

  const blinkScheduler = createBlinkScheduler();
  const glanceScheduler = createGlanceScheduler();
  const emotePlayer = createEmotePlayer();
  const gaze = new Vector3();

  let rest = {}; // the rest pose as { bone: {axis: angle} }
  let metaVersion;
  let state = "idle";
  let face = {};
  let faceTarget = faceForState("idle");
  let faceHold = 0; // ms left before the face returns to the state's target

  let winkT = -1;
  let winks = 0;
  let winkSide = "left";

  let saccade = { x: 0, y: 0 };
  let saccadeWait = nextSaccadeDelay();

  const loader = new GLTFLoader();
  loader.register((parser) => new VRMLoaderPlugin(parser));

  function loadRest(version) {
    rest = {};
    for (const [bone, axis, angle] of restPose(version)) {
      (rest[bone] ||= {})[axis] = angle;
    }
  }

  function applyPose(humanoid, pose) {
    for (const name of POSED_BONES) {
      const bone = humanoid.getNormalizedBoneNode(name);
      if (!bone) continue;
      const axes = pose[name] || {};
      // Normalized bones have identity rest rotations, so these are absolute
      // values: the merged layers already contain the rest pose.
      bone.rotation.set(axes.x || 0, axes.y || 0, axes.z || 0);
    }
  }

  async function load(url, token) {
    const response = await fetch(url, {
      headers: token ? { Authorization: `Bearer ${token}` } : {},
    });
    if (!response.ok) throw new Error(`VRM request failed: HTTP ${response.status}`);
    const bytes = await response.arrayBuffer();
    if (disposed) return null;
    const gltf = await new Promise((resolve, reject) => loader.parse(bytes, "", resolve, reject));
    if (disposed) return null;
    const v = gltf.userData.vrm;
    if (!v) throw new Error("the file is not a VRM");

    // VRM 0.x faces away from the camera compared to 1.0; this turns it
    // around (it sets scene.rotation.y = PI). 1.0 models are untouched.
    if (v.meta?.metaVersion === "0") VRMUtils.rotateVRM0(v);
    // Skinned meshes keep their bind-pose bounds, so a blink or a head turn
    // can cull them at the screen edge. Cheap scene, always draw it.
    v.scene.traverse((object) => { object.frustumCulled = false; });
    metaVersion = v.meta?.metaVersion;
    loadRest(metaVersion);
    if (v.humanoid) applyPose(v.humanoid, rest);

    if (v.lookAt) {
      // The gaze stays on the camera; autoUpdate is off only so the tiny
      // saccade offset can be added to the camera point before each update.
      v.lookAt.target = camera;
      v.lookAt.autoUpdate = false;
    }
    scene.add(v.scene);
    vrm = v;
    return v;
  }

  function setMouth(value) {
    mouth = Math.min(1, Math.max(0, value));
  }

  // --- face ---------------------------------------------------------------

  // A momentary face (call start/end, error) that holds for a while and then
  // falls back to whatever the call state wants.
  function express(name, holdMs = 0) {
    faceTarget = faceForState(name);
    faceHold = Math.max(0, Number(holdMs) || 0);
  }

  function setState(next) {
    state = next;
    if (faceHold <= 0) faceTarget = faceForState(next);
  }

  function updateFace(dt) {
    const expressions = vrm.expressionManager;
    if (!expressions) return;
    const dtMs = dt * 1000;

    if (faceHold > 0) {
      faceHold -= dtMs;
      if (faceHold <= 0) faceTarget = faceForState(state);
    }
    face = fadeWeights(face, faceTarget, dtMs);
    const values = faceValues(face);
    for (const name of EMOTION_SHAPES) expressions.setValue(name, values[name]);

    blinkScheduler.setRate(BLINK_RATE[state] || 1);
    const eyelids = {
      blink: blinkScheduler.update(dtMs),
      blinkLeft: 0,
      blinkRight: 0,
    };
    if (winkT >= 0) {
      winkT += dtMs;
      // A wink overrides the regular blink for its short lifetime.
      Object.assign(eyelids, winkWeights(winkT / WINK_MS, winkSide));
      if (winkT >= WINK_MS) winkT = -1;
    }
    for (const [name, value] of Object.entries(eyelids)) expressions.setValue(name, value);

    const visemes = visemeWeights(mouth, time);
    for (const name of VISEME_SHAPES) expressions.setValue(name, visemes[name] || 0);
  }

  // --- emotes -------------------------------------------------------------

  // Plays a named gesture. Returns false for an unknown name. A new emote
  // interrupts the old one (one at a time, never summed).
  function emote(name) {
    const started = emotePlayer.play(name);
    if (started && name === "wink") {
      winkT = 0;
      // Alternate eyes so repeated winks do not look mechanical.
      winkSide = winks % 2 === 0 ? "left" : "right";
      winks += 1;
    }
    return started;
  }

  // --- saccades -----------------------------------------------------------

  function updateSaccade(dt) {
    saccadeWait -= dt * 1000;
    if (saccadeWait <= 0) {
      saccade = saccadeOffset();
      saccadeWait = nextSaccadeDelay();
    }
    if (!vrm.lookAt) return;
    camera.getWorldPosition(gaze);
    gaze.x += saccade.x;
    gaze.y += saccade.y;
    vrm.lookAt.lookAt(gaze);
  }

  // --- frame --------------------------------------------------------------

  function update(dt) {
    if (!vrm) return;
    const delta = Math.max(0, Number(dt) || 0);
    time += delta;

    if (vrm.humanoid) {
      const glance = glanceScheduler.update(delta * 1000);
      const emotePose = emotePlayer.update(delta * 1000, metaVersion);
      applyPose(vrm.humanoid, mergeOffsets(rest, idleOffsets(time, glance), emotePose));
    }

    updateFace(delta);
    updateSaccade(delta);
    vrm.update(delta);
  }

  function dispose() {
    disposed = true;
    if (vrm) {
      scene.remove(vrm.scene);
      VRMUtils.deepDispose(vrm.scene);
      vrm = null;
    }
  }

  return { load, update, setMouth, setState, express, emote, dispose };
}
