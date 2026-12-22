// Pure helpers for the avatar page. No DOM, no three.js, no imports - this
// file is imported by main.js and extracted by tests/test_avatar_page.sh so the
// decisions that a refactor breaks silently (the lip-sync curve, the host trust
// boundary, the blink timer) are node-testable without a browser.

// The methods the host may call through a postMessage / AsunaHost message.
// Anything not named here is ignored by parseHostMessage, so the page never
// dispatches to a method that merely happens to exist on window.AsunaAvatar.
export const HOST_METHODS = Object.freeze(["setToken", "setState", "play", "stop"]);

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
