#!/usr/bin/env node
// Pure-core tests for hands-free call mode (web UI).
//
// The call is mostly wiring - mic, fetch, avatar messages - but three pieces
// are decisions, and each is the kind a refactor breaks silently:
//
//   1. createTurnDetector - when a voice turn starts, ends, is thrown away or
//      is cut off at the cap. Calibration is the subtle one: the threshold has
//      to come from the ROOM, not from a constant, or a quiet room never
//      triggers and a loud one triggers on everything.
//   2. createCallMachine - the call's legal moves. Tier pinning, speaking
//      blocking listening, 403 pausing instead of switching tier, 401 ending
//      and re-locking, hang-up interrupting only a running turn.
//   3. classifyCallPayload - a prompt is never mistaken for a spoken reply.
//
// The functions are extracted from the shipped ui/asuna-companion.js between
// the [call-pure-begin]/[call-pure-end] markers and eval'd with a stub
// `window`, so this cannot drift from the implementation. No DOM, no network.
const fs = require("fs");
const path = require("path");

const JS_FILE = process.argv[2] || path.join(__dirname, "..", "ui", "asuna-companion.js");
const source = fs.readFileSync(JS_FILE, "utf8");
const BEGIN = "// [call-pure-begin]";
const END = "// [call-pure-end]";
const start = source.indexOf(BEGIN);
const end = source.indexOf(END);
if (start === -1 || end === -1 || end < start) {
  process.stdout.write("FAIL\tthe call pure core is marked for extraction\n");
  process.exit(1);
}

// A function body, not a bare eval: the extracted block declares functions
// with the same names this file destructures, and a sloppy-mode eval would try
// to hoist them into this module's scope and collide.
const windowStub = {};
new Function("window", source.slice(start + BEGIN.length, end))(windowStub);
const {
  createTurnDetector,
  createCallMachine,
  classifyCallPayload,
  callTierLabel,
  callStateLabel,
  callButtonHome,
  callElevationLostEvent,
  callClipTarget,
  callEventClip,
  playCallEvent,
  avatarPlaybackEvent,
  renderCallReply,
} = windowStub;

const results = [];
// Async checks (playback failures are promises) are collected and awaited
// before the report; everything else stays synchronous.
const pending = [];
function t(name, actual, expected) {
  const a = JSON.stringify(actual);
  const e = JSON.stringify(expected);
  results.push({ name, ok: a === e, got: a, want: e });
}
function run(name, fn) {
  try {
    const result = fn();
    if (result && typeof result.then === "function") {
      pending.push(result.catch((err) => {
        results.push({ name, ok: false, got: "rejected: " + (err && err.message), want: "no rejection" });
      }));
    }
  } catch (err) {
    results.push({ name, ok: false, got: "threw: " + (err && err.message), want: "no throw" });
  }
}
const near = (a, b, eps) => typeof a === "number" && Math.abs(a - b) <= (eps || 1e-9);
const types = (events) => events.map((e) => e.type);

// Feeds the detector one sample every 50 ms, like the real sampler.
function feed(detector, fromMs, toMs, rms, stepMs) {
  const step = stepMs || 50;
  const events = [];
  for (let time = fromMs; time <= toMs; time += step) {
    const event = detector.push({ t: time, rms });
    if (event) events.push(event);
  }
  return events;
}
function calibrate(rms) {
  const detector = createTurnDetector();
  const events = feed(detector, 0, 800, rms === undefined ? 0.004 : rms);
  return { detector, calibrated: events.find((e) => e.type === "calibrated") };
}

// --- 1. the turn detector --------------------------------------------------
run("threshold from noise", () => {
  const quiet = calibrate(0.004).calibrated;
  t("a quiet room floors the threshold at 0.015", quiet && near(quiet.threshold, 0.015), true);

  const loud = calibrate(0.02).calibrated;
  t("a louder room raises the threshold to noise x 2.5", loud && near(loud.threshold, 0.05), true);

  const { detector } = calibrate(0.02);
  const events = feed(detector, 850, 1900, 0.02);
  t("ambient noise at the calibrated level never starts a turn",
    events.filter((e) => e.type === "speech-start").length, 0);
});

run("short blip", () => {
  const { detector } = calibrate();
  const events = [
    ...feed(detector, 850, 1000, 0.2), // 200 ms of voice
    ...feed(detector, 1050, 2300, 0),
  ];
  t("a 200 ms blip is discarded instead of sent", types(events), ["speech-start", "discard"]);
  t("the discarded segment keeps its measured length", events[1] && events[1].durationMs, 200);
});

run("silence ends", () => {
  const { detector } = calibrate();
  const early = [
    ...feed(detector, 850, 1350, 0.2), // 500 ms of speech
    ...feed(detector, 1400, 2550, 0),  // 1150 ms of silence
  ];
  t("nothing ends before 1200 ms of silence",
    early.filter((e) => e.type === "utterance").length, 0);
  const late = feed(detector, 2600, 2600, 0);
  t("1200 ms of silence ends the turn", types(late), ["utterance"]);
  t("the turn excludes the trailing silence", late[0] && late[0].durationMs, 550);
});

run("utterance cap", () => {
  const { detector } = calibrate();
  const events = feed(detector, 850, 62000, 0.2);
  const utterances = events.filter((e) => e.type === "utterance");
  t("a continuous utterance auto-sends at 60 s", utterances.length, 1);
  t("the auto-sent utterance is capped at 60000 ms",
    utterances[0] && [utterances[0].reason, utterances[0].durationMs], ["cap", 60000]);
});

run("cap after a dip", () => {
  const { detector } = calibrate();
  const events = [
    ...feed(detector, 850, 60800, 0.2), // speech up to just before the cap
    ...feed(detector, 60850, 60850, 0),  // the sample that hits the cap is silent
  ];
  const utterances = events.filter((e) => e.type === "utterance");
  t("a cap firing after a silent sample is still one utterance", utterances.length, 1);
  t("... and is labelled cap, not silence",
    utterances[0] && [utterances[0].reason, utterances[0].durationMs], ["cap", 60000]);
});

run("continuity", () => {
  const { detector } = calibrate();
  const events = [
    ...feed(detector, 850, 1150, 0.2),  // 300 ms of speech
    ...feed(detector, 1200, 2150, 0),   // a 1000 ms dip, under the 1200 ms end
    ...feed(detector, 2200, 2500, 0.2), // speech again
    ...feed(detector, 2550, 3800, 0),
  ];
  const utterances = events.filter((e) => e.type === "utterance");
  t("a short dip does not split the utterance", utterances.length, 1);
  t("the utterance spans the whole speech", utterances[0] && utterances[0].durationMs, 2550 - 850);
});

// --- 2. the call state machine --------------------------------------------
run("tier pinning", () => {
  const m = createCallMachine();
  const started = m.reduce({ type: "start", tier: 2, elevated: true });
  t("a call starts listening on the tier it was opened from",
    [started.state, m.tier], ["listening", 2]);
  const paused = m.reduce({ type: "upload-failed", status: 403 });
  t("a 403 pauses for elevation instead of switching tier",
    [paused.state, m.tier], ["paused-elevation", 2]);
  m.reduce({ type: "active-tier-changed", tier: 1 });
  t("no event can change the tier mid-call", m.tier, 2);
});

run("pre-call elevation", () => {
  const m = createCallMachine();
  const started = m.reduce({ type: "start", tier: 2, elevated: false });
  t("a Tier 2 call without elevation starts paused",
    [started.state, types(started.effects)], ["paused-elevation", ["reaction", "request-elevation"]]);
  t("the paused call still greets",
    started.effects.find((e) => e.type === "reaction"), { type: "reaction", event: "start" });
  const resumed = m.reduce({ type: "elevated" });
  t("elevation resumes the call", [resumed.state, types(resumed.effects)], ["listening", ["arm-mic"]]);
  const cancelled = createCallMachine();
  cancelled.reduce({ type: "start", tier: 2, elevated: false });
  t("cancelling the elevation row ends the call",
    cancelled.reduce({ type: "cancel" }).state, "ended");
});

function toSpeaking() {
  const m = createCallMachine();
  m.reduce({ type: "start", tier: 1, elevated: true });
  m.reduce({ type: "speech-start" });
  m.reduce({ type: "utterance" });
  m.reduce({ type: "reply", payload: { text: "hi", clip: "/api/clip/7" } });
  return m;
}

run("speaking blocks listening", () => {
  const m = toSpeaking();
  t("a reply puts the call in speaking", m.state, "speaking");
  const blocked = m.reduce({ type: "begin-listen" });
  t("listening is blocked while speaking",
    [blocked.state, types(blocked.effects)], ["speaking", []]);
  const tapped = m.reduce({ type: "tap" });
  t("tapping the avatar stops the reply and listens again",
    [tapped.state, types(tapped.effects)], ["listening", ["avatar-stop", "stop-clip", "arm-mic"]]);
});

// --- clips are the only reply audio --------------------------------------
run("clips", () => {
  const m = createCallMachine();
  m.reduce({ type: "start", tier: 1, elevated: true });
  m.reduce({ type: "speech-start" });
  m.reduce({ type: "utterance" });
  const reply = m.reduce({ type: "reply", payload: { text: "hi", clip: "/api/clip/7" } });
  t("a reply with a clip stays speaking and plays the clip once",
    [reply.state, reply.effects.filter((e) => e.type === "speak").map((e) => e.clip)],
    ["speaking", ["/api/clip/7"]]);
  t("the reply text is shown even with a clip",
    reply.effects.filter((e) => e.type === "speak").map((e) => e.text), ["hi"]);
  const ended = m.reduce({ type: "playback-ended" });
  t("the clip ending re-arms the mic", [ended.state, types(ended.effects)], ["listening", ["arm-mic"]]);

  const silent = createCallMachine();
  silent.reduce({ type: "start", tier: 1, elevated: true });
  silent.reduce({ type: "speech-start" });
  silent.reduce({ type: "utterance" });
  const quiet = silent.reduce({ type: "reply", payload: { text: "no voice", clip: null } });
  t("a reply without a clip re-arms immediately",
    [quiet.state, types(quiet.effects)], ["listening", ["speak", "arm-mic"]]);

  const failing = toSpeaking();
  const failed = failing.reduce({ type: "playback-error" });
  t("a clip that cannot play does not trap the call in speaking",
    [failed.state, types(failed.effects)], ["listening", ["arm-mic"]]);
});

// --- the call's own voice: greeting on start, farewell on end --------------
run("call event clips", async () => {
  const m = createCallMachine();
  const started = m.reduce({ type: "start", tier: 1, elevated: true });
  t("starting a call asks for the greeting",
    started.effects.find((e) => e.type === "reaction"), { type: "reaction", event: "start" });

  t("the greeting is the daemon's greeting tag",
    callEventClip("start"), "/api/clip/tag/greeting");
  t("the farewell is the daemon's bye tag",
    callEventClip("end"), "/api/clip/tag/bye");
  t("no other event has a clip", callEventClip("middle"), null);

  const sent = [];
  const local = [];
  await playCallEvent("end", "avatar",
    (method, args) => { sent.push([method, args]); return true; },
    (clip) => { local.push(clip); });
  t("a working avatar plays the farewell",
    [sent.map(([method]) => method), sent[0] && sent[0][1][0], local],
    [["play"], "/api/clip/tag/bye", []]);

  sent.length = 0;
  await playCallEvent("end", "avatar", () => false,
    (clip) => { local.push(clip); });
  t("an avatar that cannot play falls back locally",
    [sent, local], [[], ["/api/clip/tag/bye"]]);

  let threw = false;
  try {
    await playCallEvent("end", "local", () => false, () => { throw new Error("no audio"); });
  } catch (err) { threw = true; }
  t("a local player that throws does not fail the call", threw, false);

  let settled = null;
  await playCallEvent("end", "local", () => false,
    () => Promise.reject(new Error("no audio")))
    .then(() => { settled = "resolved"; }, () => { settled = "rejected"; });
  t("a rejected local playback is swallowed", settled, "resolved");

  const before = m.state;
  await playCallEvent("end", "local", () => false,
    () => Promise.reject(new Error("no audio")));
  t("a failed farewell leaves the call state alone", m.state, before);

  // The wiring: the reducer asks for the greeting and dispose asks for the
  // farewell (which covers hang-up, 401 and an explicit dispose).
  const machineSrc = source.slice(source.indexOf("// [call-pure-begin]"),
    source.indexOf("// [call-pure-end]"));
  t("the start transition carries the greeting",
    /\{ type: "reaction", event: "start" \}/.test(machineSrc), true);
  const effectSrc = blockOf(source, "function runEffect(") || "";
  t("the reaction effect plays the event clip",
    /case "reaction":[\s\S]*?playCallEvent\(effect\.event/.test(effectSrc), true);
  const disposeSrc = blockOf(source, "function dispose(") || "";
  t("dispose plays the farewell after stopping playback",
    disposeSrc.indexOf('playCallEvent("end"') > disposeSrc.indexOf("stopClip()"), true);
});

run("tap during clip playback", () => {
  const m = toSpeaking();
  const tapped = m.reduce({ type: "tap" });
  t("tap stops the clip and re-arms",
    [tapped.state, types(tapped.effects)], ["listening", ["avatar-stop", "stop-clip", "arm-mic"]]);
  const effectSrc = blockOf(source, "function runEffect(") || "";
  t("the stop-clip effect stops the clip player",
    /case "stop-clip":[\s\S]*?stopClip\(\)/.test(effectSrc), true);
});

// --- lip sync: the avatar plays the call's clip when it can ----------------
// Drives the shipped speak() with stubs for the surrounding controller, so
// the routing is executed rather than grepped.
function makeSpeak(avatarFailed) {
  const calls = [];
  const factory = new Function(
    "callReplyEl", "renderCallReply", "callClipTarget", "callAvatarReady", "callAvatarFailed",
    "callAvatarSend", "playClip", "dispatch",
    "let pendingSpeak = null; let speakSeq = 0;\n" +
    blockOf(source, "function speak(") + "\nreturn speak;"
  );
  const speak = factory(
    {}, () => {}, callClipTarget, true, avatarFailed,
    (method, args) => { calls.push({ method, args }); return true; },
    () => { calls.push({ method: "local" }); return Promise.resolve(); },
    () => {}
  );
  return { speak, calls };
}

run("avatar lip sync", () => {
  t("a working avatar gets the call's clip", callClipTarget(true, false), "avatar");
  t("a failed avatar falls back to the local clip player", callClipTarget(true, true), "local");
  t("an avatar that never handshook also falls back", callClipTarget(false, false), "local");

  const working = makeSpeak(false);
  working.speak("/api/clip/7", "hi");
  t("a working avatar is sent the clip and its playback id",
    working.calls, [{ method: "play", args: ["/api/clip/7", "call-1"] }]);

  const failed = makeSpeak(true);
  failed.speak("/api/clip/7", "hi");
  t("a failed avatar plays the clip through the local helper",
    failed.calls.map((c) => c.method), ["local"]);

  t("the avatar's playback-ended settles the clip it was given",
    avatarPlaybackEvent({ type: "playback-ended", id: "call-1" }, "call-1"), { type: "playback-ended" });
  t("the avatar's playback-error settles it too",
    avatarPlaybackEvent({ type: "playback-error", id: "call-1" }, "call-1"), { type: "playback-error" });
  t("a stale avatar message for an old clip is ignored",
    avatarPlaybackEvent({ type: "playback-ended", id: "call-0" }, "call-1"), null);

  const m = toSpeaking();
  const ended = m.reduce(avatarPlaybackEvent({ type: "playback-ended", id: "call-1" }, "call-1"));
  t("the machine re-arms when the avatar says the clip ended",
    [ended.state, types(ended.effects)], ["listening", ["arm-mic"]]);
});

run("401", () => {
  const m = createCallMachine();
  m.reduce({ type: "start", tier: 1, elevated: true });
  m.reduce({ type: "speech-start" });
  m.reduce({ type: "utterance" });
  const ended = m.reduce({ type: "upload-failed", status: 401 });
  t("a 401 ends the call and re-locks the session",
    [ended.state, types(ended.effects).includes("relock")], ["ended", true]);
});

run("hangup", () => {
  const idle = createCallMachine();
  idle.reduce({ type: "start", tier: 1, elevated: true });
  t("hanging up while listening sends no interrupt",
    types(idle.reduce({ type: "hangup" }).effects).includes("interrupt"), false);

  const busy = createCallMachine();
  busy.reduce({ type: "start", tier: 1, elevated: true });
  busy.reduce({ type: "speech-start" });
  busy.reduce({ type: "utterance" });
  t("hanging up while a turn runs interrupts it",
    types(busy.reduce({ type: "hangup" }).effects).includes("interrupt"), true);
});

// --- 3. payload routing ---------------------------------------------------
run("routing", () => {
  t("a question payload routes to the question card",
    classifyCallPayload({ question_required: true }).kind, "question");
  t("a permission payload routes to the permission card",
    classifyCallPayload({ permission_required: true }).kind, "permission");
  t("a confirm payload routes to the confirm card",
    classifyCallPayload({ confirm_required: true, action: "rm -rf /", text: "Sure?" }).kind, "confirm");
  t("a plain payload routes to the reply",
    classifyCallPayload({ text: "hi", clip: "/api/clip/7" }).kind, "reply");
  t("confirm carries the original action",
    classifyCallPayload({ confirm_required: true, action: "rm -rf /" }).action, "rm -rf /");

  const m = createCallMachine();
  m.reduce({ type: "start", tier: 1, elevated: true });
  m.reduce({ type: "speech-start" });
  m.reduce({ type: "utterance" });
  const q = m.reduce({ type: "reply", payload: { question_required: true, request_id: "q1", questions: [] } });
  t("a question holds the call in thinking with its card",
    [q.state, types(q.effects)], ["thinking", ["show-question"]]);
  const p = m.reduce({ type: "prompt-answered", payload: { permission_required: true, request_id: "p1" } });
  t("a permission from the prompt flow shows the permission card",
    [p.state, types(p.effects)], ["thinking", ["show-permission"]]);
  const c = m.reduce({ type: "prompt-answered", payload: { confirm_required: true, action: "x", text: "Sure?" } });
  t("a confirm from the prompt flow shows the confirm card",
    [c.state, types(c.effects)], ["thinking", ["show-confirm"]]);
  const r = m.reduce({ type: "prompt-answered", payload: { text: "done", clip: "/api/clip/8" } });
  t("the final reply speaks its clip", [r.state, types(r.effects)], ["speaking", ["speak"]]);
});

// --- labels ---------------------------------------------------------------
t("the tier badge says Full Mode for Tier 2", callTierLabel(2), "Tier 2 - Full Mode");
t("the tier badge says Tier 1 for Tier 1", callTierLabel(1), "Tier 1");
t("the state line names the call's state",
  [callStateLabel("listening"), callStateLabel("recording"), callStateLabel("speaking"),
    callStateLabel("paused-elevation"), callStateLabel("error"), callStateLabel("ended")],
  ["Listening", "Listening", "Speaking", "Paused", "Error", "Ended"]);

// --- the three review fixes ----------------------------------------------
// Slices one top-level function out of the full source, the same way the bash
// tests do it: from its signature to the first following line at the same or
// a shallower indent (which includes its closing brace). Used where the
// decision is pure but its wiring is DOM-bound and cannot run here.
function blockOf(src, signature) {
  const lines = src.split("\n");
  const start = lines.findIndex((line) => line.trim().startsWith(signature));
  if (start === -1) return null;
  const indent = lines[start].length - lines[start].trimStart().length;
  let end = start;
  for (let i = start + 1; i < lines.length; i++) {
    const line = lines[i];
    if (!line.trim()) continue;
    if (line.length - line.trimStart().length <= indent) { end = i; break; }
    end = i;
  }
  return lines.slice(start, end + 1).join("\n");
}

// --- reply audio: clips only, never the old #responseAudio -----------------
run("reply audio", () => {
  const replySrc = blockOf(source, "function renderReplyResult(") || "";
  t("renderReplyResult never touches #responseAudio",
    /responseAudio/.test(replySrc), false);
  t("renderReplyResult never adds a replay button",
    /addReplayButton|replay-btn/.test(replySrc), false);
  t("renderReplyResult has no data.audio branch",
    /data\.audio/.test(replySrc), false);
  t("renderReplyResult plays the authentic clip instead",
    /data\.clip/.test(replySrc) && /playClip\(/.test(replySrc), true);

  const clipSrc = blockOf(source, "function playClip(") || "";
  t("the clip is fetched with the bearer token",
    /Authorization: "Bearer " \+ authToken/.test(clipSrc), true);
  t("the clip fetch ignores failures silently",
    /catch\(done\)|\.catch\(/.test(clipSrc), true);

  const html = fs.readFileSync(path.join(__dirname, "..", "ui", "asuna-companion.html"), "utf8");
  t("the old reply-audio element is gone from the page",
    /responseAudio/.test(source) || /responseAudio/.test(html), false);
});

// --- the call reply popup -------------------------------------------------
run("reply popup", () => {
  const el = { textContent: "", hidden: true, innerHTML: "" };
  const said = renderCallReply(el, "<b>hi</b>");
  t("the popup gets the reply as plain text", [said, el.textContent], ["<b>hi</b>", "<b>hi</b>"]);
  t("the popup is shown", el.hidden, false);
  t("the popup is never written as markup", el.innerHTML, "");
  renderCallReply(el, "");
  t("an empty reply hides the popup", [el.textContent, el.hidden], ["", true]);

  const html = fs.readFileSync(path.join(__dirname, "..", "ui", "asuna-companion.html"), "utf8");
  const stageStart = html.indexOf('class="call-avatar-stage"');
  const stageEnd = html.indexOf('class="call-bottom"');
  const stage = stageStart === -1 || stageEnd === -1 ? "" : html.slice(stageStart, stageEnd);
  const popupTag = (stage.match(/<div[^>]*id="callReply"[^>]*>/) || [""])[0];
  t("the popup lives over the avatar stage", popupTag !== "", true);
  t("the popup carries the capping class", /class="[^"]*\bcall-reply\b/.test(popupTag), true);
  t("the popup is not in the bottom bar", /id="callReply"/.test(stage), true);

  const css = fs.readFileSync(path.join(__dirname, "..", "ui", "asuna-companion.css"), "utf8");
  const rule = blockOf(css, ".call-reply {") || "";
  t("the popup is anchored low and centred over the stage",
    [/position: absolute/.test(rule), /left: 50%/.test(rule), /bottom: 18%/.test(rule),
      /translateX\(-50%\)/.test(rule)], [true, true, true, true]);
  t("the popup is fitted to its text, not the screen",
    [/max-width: min\(560px, 86vw\)/.test(rule), /max-height: 30vh/.test(rule),
      /overflow-y: auto/.test(rule), /overflow-wrap: anywhere/.test(rule)],
    [true, true, true, true]);
});

run("fix 2: the Call button stays reachable while Tier 2 is locked", () => {
  t("Tier 2 locked puts the Call button in the elevation bar", callButtonHome(2, false, false), "elevate");
  t("elevated leaves it in the composer", callButtonHome(2, true, false), "composer");
  t("Tier 1 has no elevation bar to move to", callButtonHome(1, false, false), "composer");
  t("an open overlay keeps it with the composer", callButtonHome(2, false, true), "composer");

  const modeSrc = blockOf(source, "function updateComposerMode(");
  t("the composer mode actually moves the button", /placeCallButton\(callButtonHome\(/.test(modeSrc || ""), true);
});

run("fix 3: re-locking disposes an active call", () => {
  const lockSrc = blockOf(source, "function relockSession(");
  t("relockSession tears an active call down", /endActiveCall\(\)/.test(lockSrc || ""), true);

  const endSrc = blockOf(source, "function endActiveCall(") || "";
  const stub = { disposed: 0, dispose() { this.disposed += 1; } };
  const endActiveCall = new Function("call", endSrc + "\nreturn endActiveCall;")(stub);
  endActiveCall();
  t("the call end hook disposes the controller", stub.disposed, 1);

  const endWithNone = new Function("call", endSrc + "\nreturn endActiveCall;")(null);
  endWithNone();
  t("the call end hook is safe with no call", stub.disposed, 1);
});

run("fix 4: losing elevation pauses a Tier-2 call", () => {
  t("losing Full Mode mid-turn is a 403 for the call",
    callElevationLostEvent(2, "thinking"), { type: "upload-failed", status: 403 });
  t("losing Full Mode while she speaks leaves the call alone",
    callElevationLostEvent(2, "speaking"), null);
  t("losing Full Mode is not a call event on Tier 1",
    callElevationLostEvent(1, "thinking"), null);

  // The exact reported sequence: a confirm card is waiting, elevation expires,
  // the call must pause on the elevation row - never switch tier or stay
  // thinking.
  const m = createCallMachine();
  m.reduce({ type: "start", tier: 2, elevated: true });
  m.reduce({ type: "speech-start" });
  m.reduce({ type: "utterance" });
  m.reduce({ type: "reply", payload: { confirm_required: true, action: "rm -rf /", text: "Sure?" } });
  const paused = m.reduce(callElevationLostEvent(2, "thinking"));
  t("elevation loss while a confirm waits pauses for the token, tier unchanged",
    [paused.state, m.tier, types(paused.effects)], ["paused-elevation", 2, ["disarm-mic", "request-elevation"]]);

  const setSrc = blockOf(source, "function setElevated(") || "";
  t("setElevated notifies the active call when Full Mode is lost",
    /call\.elevationLost\(\)/.test(setSrc), true);
});

// --- report --------------------------------------------------------------
Promise.all(pending).then(() => {
  let failed = 0;
  for (const r of results) {
    process.stdout.write((r.ok ? "PASS" : "FAIL") + "\t" + r.name +
      (r.ok ? "" : "\n\tgot  " + r.got + "\n\twant " + r.want) + "\n");
    if (!r.ok) failed++;
  }
  process.stdout.write("TOTAL\t" + results.length + "\t" + failed + "\n");
  process.exit(failed ? 1 : 0);
});
