// Entry point: the scene, the render-loop gating, and the page's public API
// (window.AsunaAvatar).
//
// The page is embedded by the web UI's call view (iframe) and by the Android
// WebView. Its API is intentionally small and every method is safe to call
// before the model has loaded - the call must keep working when the avatar
// does not.
import * as THREE from "three";
import { createAvatar } from "./avatar.js";
import { createBridge } from "./bridge.js";
import * as audio from "./audio.js";
import { EMOTE_NAMES, rmsToMouth } from "./pure.js";

// Speech RMS is small (a quiet syllable is ~0.02); this maps it onto the 0..1
// mouth expression. The smoothing in rmsToMouth does the rest.
const MOUTH_GAIN = 4;
const STATES = ["listening", "thinking", "speaking", "idle", "error"];
const VRM_PATH = "/api/avatar/vrm";
const FALLBACK_PATH = "/api/avatar";

const canvas = document.getElementById("avatarCanvas");
const fallback = document.getElementById("avatarFallback");
const bridge = createBridge();

let token = "";
let mouth = 0;
let renderer = null;
let scene = null;
let camera = null;
let avatar = null;
let active = true;      // the host wants frames (stop() clears it)
let running = false;    // frames are actually scheduled right now
let frameId = 0;
let lastTime = 0;
let modelState = "idle"; // idle | loading | loaded | failed
let callState = null;    // the last state the host sent, null before any
let disposed = false;

function post(message) {
  bridge.post(message);
}

function start() {
  if (!renderer || running || !active) return;
  running = true;
  lastTime = performance.now();
  frameId = requestAnimationFrame(frame);
}

function halt() {
  running = false;
  cancelAnimationFrame(frameId);
}

function frame(now) {
  if (!running) return;
  const dt = Math.min(0.1, Math.max(0, (now - lastTime) / 1000));
  lastTime = now;
  if (avatar) {
    mouth = rmsToMouth(audio.rms() * MOUTH_GAIN, mouth);
    avatar.setMouth(mouth);
    avatar.update(dt);
  }
  renderer.render(scene, camera);
  frameId = requestAnimationFrame(frame);
}

function resize() {
  if (!renderer) return;
  const width = window.innerWidth || 1;
  const height = window.innerHeight || 1;
  renderer.setSize(width, height, false);
  camera.aspect = width / height;
  camera.updateProjectionMatrix();
}

// Frame head and torso: the camera sits at chest height, a little back, and
// the visible span is a bit over half the model's height. The box is measured
// against the real model rather than assumed, so a different VRM still frames.
function frameModel(vrm) {
  const box = new THREE.Box3().setFromObject(vrm.scene);
  if (box.isEmpty()) {
    camera.position.set(0, 1.35, 1.5);
    camera.lookAt(0, 1.3, 0);
    return;
  }
  const size = box.getSize(new THREE.Vector3());
  const height = size.y;
  // Head and torso: the visible span is centred a bit above the model's
  // midpoint, so the top of the head sits inside the frame with a little air.
  const focusY = box.min.y + height * 0.72;
  const span = height * 0.6;
  const distance = (span / 2) / Math.tan((camera.fov * Math.PI) / 360);
  camera.position.set(0, focusY + height * 0.02, distance);
  camera.lookAt(0, focusY, 0);
  camera.updateProjectionMatrix();
}

function showFallback(error) {
  if (fallback) {
    fallback.src = FALLBACK_PATH;
    fallback.hidden = false;
  }
  if (canvas) canvas.hidden = true;
  post({ type: "model-error", error: String((error && error.message) || error) });
}

function initScene() {
  try {
    renderer = new THREE.WebGLRenderer({ canvas, antialias: true, alpha: true });
  } catch (_) {
    renderer = null;
    return false;
  }
  renderer.setPixelRatio(Math.min(window.devicePixelRatio || 1, 2));
  renderer.setClearColor(0x000000, 0);
  renderer.outputColorSpace = THREE.SRGBColorSpace;

  scene = new THREE.Scene();
  camera = new THREE.PerspectiveCamera(30, 1, 0.05, 50);
  camera.position.set(0, 1.35, 1.5);
  camera.lookAt(0, 1.3, 0);

  // The VRM's materials are unlit-ish (MToon), so the lights are gentle: they
  // keep any non-MToon material from rendering black.
  scene.add(new THREE.AmbientLight(0xffffff, 1.1));
  const key = new THREE.DirectionalLight(0xffffff, 1.4);
  key.position.set(0.6, 2.2, 1.8);
  scene.add(key);

  avatar = createAvatar({ scene, camera });
  resize();
  window.addEventListener("resize", resize);
  return true;
}

async function setToken(next) {
  if (typeof next !== "string" || !next) return;
  token = next;
  if (!avatar || modelState === "loading" || modelState === "loaded") return;
  modelState = "loading";
  try {
    const vrm = await avatar.load(VRM_PATH, token);
    if (!vrm) return; // disposed while loading
    modelState = "loaded";
    // A retry after a transient failure must become visible again: the
    // fallback image and the hidden canvas are left over from the failure.
    if (fallback) fallback.hidden = true;
    if (canvas) canvas.hidden = false;
    frameModel(vrm);
    post({ type: "model-loaded" });
  } catch (error) {
    modelState = "failed";
    showFallback(error);
  }
}

// The host's call view drives the face through these states. A call starts
// when the host first asks for "listening" from rest, so that is where the
// greeting bow goes - not on every turn (speaking -> listening must not bow).
function setState(state) {
  if (!STATES.includes(state)) return;
  const previous = callState;
  callState = state;
  active = true;
  if (avatar) {
    avatar.setState(state);
    if (state === "listening" && (previous === null || previous === "idle")) {
      avatar.emote("bow");
      avatar.express("callStart", 1600);
    } else if (state === "idle" && previous !== null && previous !== "idle") {
      // A call that ends without stop() (the host just parks the avatar)
      // still gets the goodbye wave and the neutral face.
      avatar.emote("wave");
      avatar.express("callEnd", 1200);
    }
  }
  start();
}

// A clip may carry a tag naming a gesture ("laugh", "agree", or any emote
// name). The tag is optional, so the old play(audioPath, id) call is unchanged.
function triggerTag(tag) {
  if (!avatar || typeof tag !== "string" || !tag) return;
  const name = tag === "agree" ? "nod" : tag;
  if (EMOTE_NAMES.includes(name)) avatar.emote(name);
}

async function play(audioPath, id, tag) {
  if (typeof audioPath !== "string" || !audioPath) return;
  active = true;
  start();
  triggerTag(tag);
  try {
    const result = await audio.play(audioPath, token);
    if (result.status === "ended") {
      post({ type: "playback-ended", id });
    } else if (result.status === "error") {
      if (avatar) avatar.express("error", 1200);
      post({ type: "playback-error", id, error: result.error });
    }
    // "stopped" is not reported: the host asked for it.
  } catch (error) {
    if (avatar) avatar.express("error", 1200);
    post({ type: "playback-error", id, error: String((error && error.message) || error) });
  }
}

function emote(name) {
  if (avatar && typeof name === "string") avatar.emote(name);
}

function stop() {
  audio.stop();
  mouth = 0;
  if (avatar) {
    avatar.setMouth(0);
    // A hang-up waves goodbye. The host restarts the loop right after with
    // setState("idle") in the call teardown, so the wave still gets frames.
    if (callState !== null && callState !== "idle") avatar.emote("wave");
    avatar.express("callEnd", 1200);
    avatar.setState("idle");
  }
  callState = "idle";
  // The design stops the loop on stop(); setState()/play() restart it when the
  // host wants the avatar back.
  active = false;
  halt();
}

function dispose() {
  if (disposed) return;
  disposed = true;
  halt();
  window.removeEventListener("resize", resize);
  audio.dispose();
  if (avatar) avatar.dispose();
  if (renderer) {
    renderer.dispose();
    renderer = null;
  }
}

const api = { setToken, setState, play, stop, emote, dispose };
window.AsunaAvatar = api;

bridge.listen((method, args) => {
  const fn = api[method];
  if (typeof fn === "function") fn(...args);
});

document.addEventListener("visibilitychange", () => {
  if (document.hidden) halt();
  else start();
});
window.addEventListener("pagehide", dispose);

// The emote names ride along with ready so the host's Emotes menu lists
// exactly the gestures this bundle can play - never a hard-coded copy.
post({ type: "ready", emotes: EMOTE_NAMES });
if (initScene()) start();
else showFallback(new Error("WebGL is unavailable"));
