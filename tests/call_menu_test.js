#!/usr/bin/env node
// Tests for the call's Emotes / Reactions menus (web UI).
//
// The menus list "everything currently available": the avatar page's own
// emote list and the daemon's reaction tags. The interesting parts are pure
// and live in the shipped source between the [call-pure-begin]/[call-pure-end]
// markers:
//
//   1. callMenuModel - what each menu shows, filters non-strings, and its
//      empty-state reason when the avatar is not ready or the tags could not
//      be fetched.
//   2. callMenuAction - what a pick forces: an `emote` command for the avatar
//      page, or the reaction clip URL for the companion's player. A tag that
//      could not be a URL segment is refused.
//
// Extracted exactly like tests/call_chat_test.js (no DOM, no network).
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

const windowStub = {};
new Function("window", source.slice(start + BEGIN.length, end))(windowStub);
const { callMenuModel, callMenuAction } = windowStub;

let passed = 0;
let failed = 0;
function check(label, cond, detail = "") {
  if (cond) {
    passed++;
    process.stdout.write(`PASS\t${label}\n`);
  } else {
    failed++;
    process.stdout.write(`FAIL\t${label}\t${detail}\n`);
  }
}

// --- contents ---------------------------------------------------------------
let model = callMenuModel("emotes", ["wave", "nod", 7], ["greeting"]);
check("the emotes menu is titled Emotes", model.title === "Emotes", model.title);
check("it lists the avatar's own emotes, strings only",
  JSON.stringify(model.items) === JSON.stringify(["wave", "nod"]),
  JSON.stringify(model.items));
check("its empty reason names the avatar",
  model.empty.includes("avatar"), model.empty);

model = callMenuModel("reactions", ["wave"], ["greeting", "bye"]);
check("the reactions menu is titled Reactions", model.title === "Reactions");
check("it lists the daemon's tags, not the emotes",
  JSON.stringify(model.items) === JSON.stringify(["greeting", "bye"]),
  JSON.stringify(model.items));
check("its empty reason is about reactions",
  callMenuModel("reactions", [], []).empty.includes("reaction"));

check("a missing list is empty, not a crash",
  callMenuModel("emotes", undefined, undefined).items.length === 0);

// --- forced actions ---------------------------------------------------------
let action = callMenuAction("emotes", "wave");
check("an emote is sent to the avatar page",
  action && action.type === "emote" && action.method === "emote"
    && JSON.stringify(action.args) === JSON.stringify(["wave"]),
  JSON.stringify(action));

action = callMenuAction("reactions", "greeting");
check("a reaction is the tag's clip for the player",
  action && action.type === "reaction"
    && action.clip === "/api/clip/tag/greeting",
  JSON.stringify(action));

for (const bad of ["", "A B", "../up", "x", "tag/../up", 7, null]) {
  check(`rejects ${JSON.stringify(bad)} as a reaction`,
    callMenuAction("reactions", bad) === null);
  check(`rejects ${JSON.stringify(bad)} as an emote`,
    callMenuAction("emotes", bad) === null);
}

process.stdout.write(`\n${passed} passed, ${failed} failed\n`);
process.exit(failed ? 1 : 0);
