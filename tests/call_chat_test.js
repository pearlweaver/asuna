#!/usr/bin/env node
// Tests for the call's chat entry (web UI).
//
// A call is one conversation, but the chat used to get one voice bubble and
// one reply bubble per turn, so a five-minute call buried the rest of the
// transcript under a dozen entries. A call now owns exactly ONE chat entry:
// a collapsed <details> keyed by the call id, whose summary is the call's
// duration and start time and whose body is a plain-text transcript.
//
// The interesting decisions are pure and live in the shipped source between
// the [call-pure-begin]/[call-pure-end] markers:
//
//   1. formatCallDuration - how a millisecond span is said ("42 s",
//      "4 min", "1 h 2 min").
//   2. createCallTranscript - the entry is created once, what each turn
//      appends, that a blank reply appends NOTHING, that an interrupted
//      reply keeps its partial line and gains a marker, and that hang-up
//      removes an entry that never got a line.
//
// The functions are eval'd from the shipped ui/asuna-companion.js with a
// stub `window` (the same extraction tests/call_turn_test.js uses) and a DOM
// stub small enough to audit - no jsdom dependency, no network.
const fs = require("fs");
const path = require("path");

const JS_FILE = process.argv[2] || path.join(__dirname, "..", "ui", "asuna-companion.js");
const source = fs.readFileSync(JS_FILE, "utf8");

// --- extract the pure core (same contract as tests/call_turn_test.js) ------
const BEGIN = "// [call-pure-begin]";
const END = "// [call-pure-end]";
const start = source.indexOf(BEGIN);
const end = source.indexOf(END);
if (start === -1 || end === -1 || end < start) {
  process.stdout.write("FAIL\tthe call pure core is marked for extraction\n");
  process.exit(1);
}

// A function body, not a bare eval: the extracted block declares functions
// with the same names this file destructures, and a sloppy-mode eval would
// try to hoist them into this module's scope and collide.
const windowStub = {};
new Function("window", source.slice(start + BEGIN.length, end))(windowStub);
const {
  formatCallDuration,
  createCallTranscript,
  createCallMachine,
} = windowStub;

// --- a DOM stub small enough to audit (same idea as selection_dom_test) ---
function makeEl(tag) {
  const el = {
    tagName: String(tag).toUpperCase(),
    children: [],
    parentNode: null,
    className: "",
    dataset: {},
    _text: "",
    appendChild(child) {
      child.parentNode = this;
      this.children.push(child);
      return child;
    },
    append(...nodes) { nodes.forEach((node) => this.appendChild(node)); },
    remove() {
      if (!this.parentNode) return;
      const i = this.parentNode.children.indexOf(this);
      if (i !== -1) this.parentNode.children.splice(i, 1);
      this.parentNode = null;
    },
    set textContent(v) { this._text = String(v); this.children = []; },
    get textContent() { return this._text; },
  };
  // `open` is tracked rather than a plain field: a <details> that forgot to
  // stay collapsed only shows up as a WRITE of true, and asserting the stub's
  // default would pass no matter what the implementation did.
  let open = false;
  const openWrites = [];
  Object.defineProperty(el, "open", {
    get: () => open,
    set: (value) => { openWrites.push(value); open = value; },
  });
  el.openWrites = openWrites;
  return el;
}
const doc = { createElement: makeEl };

// --- harness --------------------------------------------------------------
const results = [];
function t(name, actual, expected) {
  const a = JSON.stringify(actual);
  const e = JSON.stringify(expected);
  results.push({ name, ok: a === e, got: a, want: e });
}
function run(name, fn) {
  try {
    fn();
  } catch (err) {
    results.push({ name, ok: false, got: "threw: " + (err && err.message), want: "no throw" });
  }
}

// A transcript wired to a stub chat, so tests can read both the delivered
// entries and the transcript's own lines the way the browser would see them.
function makeCall(overrides) {
  const chat = makeEl("div");
  const delivered = [];
  let persisted = 0;
  const call = createCallTranscript(Object.assign({
    doc,
    callId: "call-test-0001",
    startedAt: 0,
    clock: () => "12:34",
    deliver: (entry) => { delivered.push(entry); chat.appendChild(entry); return true; },
    persist: () => { persisted += 1; },
  }, overrides || {}));
  return { call, chat, delivered, persisted: () => persisted };
}
const detailsOf = (entry) => entry.children[0];
const summaryOf = (entry) => detailsOf(entry).children[0].textContent;
const linesOf = (entry) => detailsOf(entry).children[1].children.map((line) => line.textContent);

// --- 1. durations ---------------------------------------------------------
run("duration labels", () => {
  t("under a minute is said in seconds", formatCallDuration(42 * 1000), "42 s");
  t("minutes drop the seconds", formatCallDuration(4 * 60 * 1000), "4 min");
  t("an hour keeps its minutes", formatCallDuration((60 + 2) * 60 * 1000), "1 h 2 min");
  t("a whole hour has no trailing minutes", formatCallDuration(60 * 60 * 1000), "1 h");
});

// --- 2. one entry per call ------------------------------------------------
run("one entry per call", () => {
  const { call, delivered } = makeCall();
  t("the call entry is delivered when the call starts", delivered.length, 1);
  const entry = delivered[0];
  t("the entry is an entry-call", entry.className, "entry entry-call");
  const details = detailsOf(entry);
  t("the details is a details", details.tagName, "DETAILS");
  t("the details carries the call id", details.dataset.callId, "call-test-0001");
  t("the details starts collapsed", details.open, false);
  t("nothing ever forces it open", details.openWrites.includes(true), false);
  t("a live call shows in progress and its start time",
    summaryOf(entry), "Voice call · in progress · 12:34");

  call.heard("hello");
  call.reply({ text: "hi there" });
  call.heard("second");
  call.reply({ text: "second reply" });
  t("several turns stay in the one entry", delivered.length, 1);
  t("the body is one plain line per side per turn", linesOf(entry),
    ["You: hello", "Asuna: hi there", "You: second", "Asuna: second reply"]);

  call.finish(4 * 60 * 1000);
  t("hang-up finalizes the duration", summaryOf(entry), "Voice call · 4 min · 12:34");
});

// --- 3. blank replies ----------------------------------------------------
run("blank replies", () => {
  const { call, delivered } = makeCall();
  const entry = delivered[0];
  call.heard("something");
  const before = linesOf(entry).length;
  t("an empty transcript appends nothing", call.heard(""), null);
  t("... and the line count is unchanged", linesOf(entry).length, before);
  t("a blank reply appends no line", call.reply({ blank: true, transcript: "", text: null }), null);
  t("... so the transcript is unchanged", linesOf(entry).length, before);

  const machine = createCallMachine();
  machine.reduce({ type: "start", tier: 1, elevated: true });
  machine.reduce({ type: "speech-start" });
  machine.reduce({ type: "utterance" });
  const blank = machine.reduce({ type: "reply", payload: { blank: true, transcript: "", text: null } });
  t("a blank reply goes back to listening without speaking",
    [blank.state, blank.effects.map((effect) => effect.type)], ["listening", ["arm-mic"]]);
});

// --- 3b. the clip path never leaks into the transcript -------------------
run("clips stay out of the transcript", () => {
  const { call, delivered } = makeCall();
  call.heard("say something");
  call.reply({ text: "spoken", clip: "/api/clip/3" });
  t("the transcript records the reply text, not the clip path",
    linesOf(delivered[0]), ["You: say something", "Asuna: spoken"]);
});

// --- 4. interrupted replies ----------------------------------------------
run("interrupted replies", () => {
  const { call, delivered } = makeCall();
  const entry = delivered[0];
  call.heard("tell me a story");
  call.reply({ text: "Once upon a time" });
  call.interrupt();
  t("the partial line is kept and marked",
    linesOf(entry).slice(-1), ["Asuna: Once upon a time [interrupted]"]);
  call.interrupt();
  t("the marker does not stack",
    linesOf(entry).filter((line) => line.endsWith("[interrupted]")).length, 1);

  const second = makeCall({ callId: "call-test-0002" });
  second.call.heard("are you there");
  second.call.interrupt();
  t("a turn cut off before any reply still records the marker",
    linesOf(second.delivered[0]), ["You: are you there", "Asuna: [interrupted]"]);
});

// --- 5. an empty call leaves nothing behind -------------------------------
run("empty call", () => {
  const { call, chat, delivered } = makeCall();
  t("the entry exists while the call is live", chat.children.length, 1);
  t("finishing with no lines removes it", call.finish(42 * 1000), null);
  t("... from the chat", chat.children.length, 0);
  t("the delivered entry is detached", delivered[0].parentNode, null);
});

// --- wiring checks -------------------------------------------------------
// The decisions above are pure; the wiring that feeds them is DOM-bound and
// cannot run here, so it is checked at the source level the way
// tests/call_turn_test.js checks its review fixes: slice the shipped function
// and assert on what it must (not) contain.
function blockOf(src, signature) {
  const lines = src.split("\n");
  const first = lines.findIndex((line) => line.trim().startsWith(signature));
  if (first === -1) return null;
  const indent = lines[first].length - lines[first].trimStart().length;
  let last = first;
  for (let i = first + 1; i < lines.length; i++) {
    const line = lines[i];
    if (!line.trim()) continue;
    if (line.length - line.trimStart().length <= indent) { last = i; break; }
    last = i;
  }
  return lines.slice(first, last + 1).join("\n");
}

run("wiring", () => {
  const controllerSrc = blockOf(source, "function createCallController(") || "";
  t("the call's /api/voice request carries the call id",
    /form\.append\("call_id",\s*callId\)/.test(controllerSrc), true);
  t("one UUID is generated for the call",
    /const callId = crypto\.randomUUID\(\)/.test(controllerSrc), true);
  t("call turns no longer use the per-turn voice bubble",
    /addVoiceUserMessageEntry\s*\(/.test(controllerSrc), false);
  t("call replies no longer use the normal reply renderer",
    /renderReplyResult\s*\(/.test(controllerSrc), false);

  // The composer's own voice path gets the same blank-turn rule as calls:
  // the daemon's `blank: true` answer is discarded before any bubble or
  // speech can be rendered for it.
  const voiceSrc = blockOf(source, "async function sendVoiceDraft(") || "";
  t("the composer voice path discards a blank turn",
    /if \(data\.blank === true\) return;/.test(voiceSrc), true);
});

// --- report --------------------------------------------------------------
let failed = 0;
for (const r of results) {
  process.stdout.write((r.ok ? "PASS" : "FAIL") + "\t" + r.name +
    (r.ok ? "" : "\n\tgot  " + r.got + "\n\twant " + r.want) + "\n");
  if (!r.ok) failed++;
}
process.stdout.write("TOTAL\t" + results.length + "\t" + failed + "\n");
process.exit(failed ? 1 : 0);
