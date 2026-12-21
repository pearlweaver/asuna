// jsdom-free effect harness for the sidebar shell's OVERLAY STACK.
//
// WHAT THIS FILE IS, AND WHY IT IS SEPARATE FROM nav_dom_test.js.
// nav_dom_test.js answers questions you can answer by READING the sources: does
// the element exist, what attributes does it carry, what does the cascade
// resolve to. This file answers questions you can only answer by RUNNING the
// code: where did focus end up, which `hidden` flags flipped, did `onClose` fire,
// does a second pop drain the stack.
//
// The separation is not tidiness. It is the difference between the two classes of
// defect the review found in Task 6, and both of them lived in the reading half:
//
//   - focus() landing on a `display:none` control. jsdom sets `activeElement`
//     regardless of visibility, so a jsdom smoke test reported "focus moved into
//     the sheet" green while the shipped code was focusing a hidden button. Every
//     source-reading assertion agreed with it.
//   - the four capabilities that decide whether a phone can open the sheet, focus
//     it, close it and get its sidebar back. Deleting any one of them left all
//     four suites green, because `popOverlay();` appears in three places and a
//     name matching itself proves nothing about what it does.
//
// So the functions are EXTRACTED FROM THE SHIPPED SOURCE AND CALLED. `compileFn`
// below is the whole mechanism, and it is the same technique code_copy_dom_test.js
// uses on a real function. The DOM they run against is the parser from
// nav_dom_test.js - required rather than duplicated, so the two halves cannot
// disagree about what a `[hidden]` subtree is.
//
// WHAT THE DOM HERE IS NOT. It is a fake, and it is browser-faithful about
// exactly TWO things: `focus()` on an element inside a `[hidden]` subtree is a
// no-op, and `blur()` moves focus to the document. Those two are what make the
// focus assertions meaningful, and they are documented on the methods themselves
// in nav_dom_test.js. Nothing else in the stub
// decides an assertion's outcome - the parser only turns text into nodes, and the
// functions under test are the shipped ones.
//
// jsdom is NOT a dependency of this repo, deliberately (see nav_dom_test.js's
// header). This file inherits that constraint: it requires nothing but its
// sibling and node's own modules.

const fs = require("fs");
const path = require("path");

const HERE = __dirname;
const SRC = path.join(HERE, "..");

const htmlSrc = fs.readFileSync(path.join(SRC, "ui", "perla-companion.html"), "utf8");
const jsSrc = fs.readFileSync(path.join(SRC, "ui", "perla-companion.js"), "utf8");

// The parser and its browser-faithful focus() live in the sibling, so there is
// one definition of both. Required here rather than copied: two parsers would be
// two definitions of `[hidden]`, and a disagreement between them would be
// invisible in exactly the assertions that matter most.
const dom = require("./nav_dom_test.js");
const { parseHTML, query, queryAll, contains, focusSinks } = dom;

let pass = 0;
let fail = 0;
const ok = (n) => { console.log("  PASS  " + n); pass++; };
const bad = (n, d) => { console.log("  FAIL  " + n); console.log("        " + d); fail++; };

// SCAN FLOOR. Same reasoning as the sibling's, and it matters more here: this
// file asserts nothing about the document's shape, so a parse that returned three
// nodes would make every "focus went nowhere" below look like a real verdict.
//
// Parsed ONCE and reused. The first draft called parseHTML twice in the same
// condition - once to prove it returns something, once to query it - directly
// under a comment arguing that a bad parse has to be visible, which is the worst
// place to parse the document twice: two parses means two chances to disagree,
// and the cost is paid for a result the first one already holds.
const scanDoc = parseHTML(htmlSrc);
if (scanDoc && query(scanDoc, "#sidebarSheet")) {
  ok("the sheet parsed and is reachable, so the effect assertions below have something to act on");
} else {
  bad("the sheet parsed and is reachable",
    "the parser could not find #sidebarSheet - every result below would be untrustworthy");
}

// ---------------------------------------------------------------------------
// Extract a shipped function and make it callable.
// ---------------------------------------------------------------------------

// The body of `function name(...) { ... }` at this file's indentation, which ends
// at a line holding exactly four spaces then `}`. That is this script's
// convention for a top-level function inside the spliced <script>, and it is what
// makes the extraction stop at the END of the function rather than running on to
// the next one. KNOWN LIMIT: a nested closure indented deeper would not confuse
// it (it needs exactly four spaces), but a top-level function CLOSING at a
// different indent would. Verified by the assertions below, which go red rather
// than silently passing a truncated body if either function is reformatted.
function fnBody(name) {
  const m = new RegExp("function " + name + "\\([^)]*\\) \\{([\\s\\S]*?)\\n {4}\\}").exec(jsSrc);
  return m ? m[1] : null;
}

// Compile that body into a callable, with the free names its source expects
// supplied as parameters. Every name in `params` is a PARAMETER of the compiled
// function, which is why a function's own arguments belong in the list: they are
// part of its signature, not something it closes over.
function compileFn(name, params) {
  const body = fnBody(name);
  if (body === null) return null;
  try {
    // No eslint-disable comment here, unlike what an earlier draft of this file
    // carried: there is no eslint config in this repo and no lint step in
    // run.sh, so the pragma suppressed nothing and only implied a rule that is
    // not enforced anywhere. code_copy_dom_test.js and selection_dom_test.js
    // both build code from source with no such comment.
    return new Function(...params, body);
  } catch (e) {
    return null;
  }
}

const pushOverlayFn = compileFn("pushOverlay", ["document", "overlayStack", "el", "onClose"]);
const popOverlayFn = compileFn("popOverlay", ["overlayStack"]);
// The OPEN half of the sequence, compiled and called for the same reason as the
// other two: syncSidebarSheetState is what actually sets `collapse.hidden`, and
// staging that flag by hand asserts a state the shipped code never produces.
// `sidebarTrigger`, `sidebarOverlay` and `document` are the free names its body
// reads, so they are supplied; `document` is a one-method stub because
// `getElementById` is the whole of what it uses. Its OWN parameter `open` is
// declared too, which compileFn needs - see above.
const syncSheetStateFn = compileFn("syncSidebarSheetState",
  ["open", "sidebarTrigger", "sidebarOverlay", "document"]);

// ---------------------------------------------------------------------------
// Everything below proves the overlay stack WORKS. The plumbing being spelled is
// asserted in nav_dom_test.js; naming a function proves nothing about what it
// does, and `popOverlay();` appears in closeSidebarSheet, in closeTopOverlay
// and in the Escape dispatcher.
// ---------------------------------------------------------------------------

if (!pushOverlayFn || !popOverlayFn || !syncSheetStateFn) {
  bad("pushOverlay, popOverlay and syncSidebarSheetState compile out of the shipped source",
    "pushOverlay: " + (pushOverlayFn ? "ok" : "missing/uncompilable") +
    ", popOverlay: " + (popOverlayFn ? "ok" : "missing/uncompilable") +
    ", syncSidebarSheetState: " + (syncSheetStateFn ? "ok" : "missing/uncompilable"));
} else {
  // The exact state openSidebarSheet hands to pushOverlay: the sidebar's nodes
  // moved into the sheet, and #sidebarCollapse - the FIRST focusable among them -
  // already hidden.
  //
  // The hidden flag is produced by the SHIPPED syncSidebarSheetState(true), not
  // assigned here. Round 1 of this review staged `collapse.hidden = true` by
  // hand, which meant the focus assertions below proved only that pushOverlay
  // copes with a hand-built state - not that the shipped open path produces it.
  // Swapping the two calls in openSidebarSheet (push before sync) or deleting
  // `if (collapse) collapse.hidden = open;` outright both reproduce the original
  // focus bug, and with a hand-staged flag neither was visible here. Calling the
  // real function makes the state the shipped code reaches it, so those two
  // defects now show up as a red assertion below rather than as a green suite.
  function stageSheet() {
    const d = parseHTML(htmlSrc);
    // #app ships `hidden` and the gate hides it on load, so the real state at
    // push time is an UNLOCKED app. Left hidden, every focus() below would be
    // refused by the browser-faithful rule and the harness would be testing
    // nothing. This one IS staged by hand, and deliberately: it is app-level
    // state the gate owns, not something the sheet's open path sets.
    query(d, "#app").hidden = false;
    const side = query(d, "#sidebar");
    const sh = query(d, "#sidebarSheet");
    const trigger = query(d, "#sidebarTrigger");
    const overlay = query(d, "#sidebarOverlay");
    const collapse = query(d, "#sidebarCollapse");
    while (side.firstChild) sh.appendChild(side.firstChild);
    sh.hidden = true;
    focusSinks.activeElement = trigger;
    // The shipped call, in the shipped order relative to the node move (which
    // openSidebarSheet does first, and which is why getElementById can still
    // find #sidebarCollapse inside the sheet - the ORDER of those three calls is
    // asserted in nav_dom_test.js, and run end to end here).
    // `open` is the function's own parameter, passed first, as the signature says.
    syncSheetStateFn(true, trigger, overlay, { getElementById: (id) => query(d, "#" + id) });
    return { d, sh, trigger, collapse, overlay };
  }

  // --- stage, then push ----------------------------------------------------
  const P = stageSheet();
  const stack = [];
  let onCloseRan = 0;
  pushOverlayFn({ activeElement: P.trigger }, stack, P.sh, () => { onCloseRan++; });
  if (P.sh.hidden === false) {
    ok("pushOverlay reveals the overlay it is given");
  } else {
    bad("pushOverlay reveals the overlay it is given",
      "el.hidden is still true - the mobile sheet would never appear on screen");
  }
  // The state that focus assertion depends on must be the SHIPPED one, or it is
  // asserting a state the app never reaches. Checked here so the dependency is
  // visible rather than assumed: syncSidebarSheetState(true) is what hides
  // #sidebarCollapse, and if it did not, everything below would be testing a
  // focus() the real open path never performs.
  if (P.collapse.hidden === true) {
    ok("the open path really does hide #sidebarCollapse (the shipped syncSidebarSheetState, called not hand-staged)");
  } else {
    bad("the open path really does hide #sidebarCollapse",
      "syncSidebarSheetState(true) left it visible - the focus assertions below are measuring a state the app does not produce");
  }

  // The OTHER two things syncSidebarSheetState owns, and the only ones nothing
  // else looks at. The structure half asserts the scrim STARTS hidden and the
  // trigger STARTS aria-expanded=false, which are statements about the MARKUP and
  // say nothing about the open path. A function that hid the collapse control but
  // never revealed the scrim would leave a permanently un-dismissible drawer: no
  // visible target to tap, and Escape the only way out. So the open path is run
  // and all three are looked at.
  if (P.overlay.hidden === false) {
    ok("the open path reveals #sidebarOverlay (the scrim that dismisses the sheet)");
  } else {
    bad("the open path reveals #sidebarOverlay",
      "syncSidebarSheetState(true) left the scrim hidden - a phone would have a visible drawer with nothing to tap to close it");
  }
  if (P.trigger.getAttribute("aria-expanded") === "true") {
    ok("the open path sets aria-expanded=true on the trigger");
  } else {
    bad("the open path sets aria-expanded=true on the trigger",
      'got "' + P.trigger.getAttribute("aria-expanded") + '" - the control that opened the dialog does not say it is open');
  }
  const landed = focusSinks.activeElement;
  if (landed && contains(P.sh, landed)) {
    ok("pushOverlay moves focus INTO the overlay");
  } else {
    bad("pushOverlay moves focus into the overlay",
      "focus is still on " + ((landed && landed.attrs.id) || "nothing") +
      " - a dialog carrying aria-modal=true that never receives focus tells a screen reader the page is inert while the caret is still on it");
  }
  // The shipped bug this whole file exists for: the FIRST focusable in the moved
  // nodes is #sidebarCollapse, which syncSidebarSheetState has just hidden. A
  // browser refuses focus() there.
  if (landed && landed !== P.collapse && !landed.closest("[hidden]")) {
    ok("the focused control is VISIBLE - #sidebarCollapse is hidden before the push, so a plain first-match would target a display:none button");
  } else {
    bad("the focused control is visible",
      landed
        ? "focus landed on " + (landed.attrs.id || landed.tagName) +
          ", which is inside a [hidden] subtree - focus() on a display:none element is a no-op in a real browser, so focus stays OUTSIDE the aria-modal dialog"
        : "nothing took focus at all");
  }
  if (landed && landed.classes && landed.classes.has("sidebar-menu-button")) {
    ok("focus lands on a nav row (#" + (landed.attrs.id || "unnamed") + "), the first visible control in the sheet");
  } else {
    bad("focus lands on a nav row",
      landed ? "got <" + landed.tagName + "> " + JSON.stringify(landed.attrs.id || "") : "nothing took focus");
  }

  // --- pop -----------------------------------------------------------------
  const popped = popOverlayFn(stack);
  if (popped === true && P.sh.hidden === true) {
    ok("popOverlay closes the overlay and reports that it did");
  } else {
    bad("popOverlay closes the overlay and reports that it did",
      "returned " + JSON.stringify(popped) + ", el.hidden=" + P.sh.hidden +
      " - closeSidebarSheet routes entirely through popOverlay, so with this broken the sheet can never be dismissed at all");
  }
  if (onCloseRan === 1) {
    ok("popOverlay runs the layer's onClose (parkSidebarRows)");
  } else {
    bad("popOverlay runs the layer's onClose",
      "fired " + onCloseRan + " time(s) - the sidebar's nodes are never moved back, so the desktop sidebar stays empty after one phone sheet close");
  }
  if (focusSinks.activeElement === P.trigger) {
    ok("popOverlay hands focus back to where it came from");
  } else {
    bad("popOverlay hands focus back to where it came from",
      "focus is on " + ((focusSinks.activeElement && focusSinks.activeElement.attrs.id) || "nothing") +
      " - a modal that opens without remembering its origin strands the caret on the document");
  }

  // --- pop on an empty stack ----------------------------------------------
  const emptyStack = [];
  const emptyResult = popOverlayFn(emptyStack);
  const afterEmpty = { hidden: P.sh.hidden, focus: focusSinks.activeElement };
  if (emptyResult === false && afterEmpty.hidden === true && afterEmpty.focus === P.trigger) {
    ok("popOverlay on an empty stack is a no-op that reports false (so Escape falls through)");
  } else {
    bad("popOverlay on an empty stack is a no-op",
      "returned " + JSON.stringify(emptyResult) + ", hidden=" + afterEmpty.hidden +
      " - a truthy return here would make Escape swallow the keystroke with nothing to close");
  }

  // --- stacking order is top-down, by EFFECT -------------------------------
  const A = stageSheet();
  const B = parseHTML(htmlSrc);
  query(B, "#app").hidden = false;
  const bSheet = query(B, "#sidebarSheet");
  bSheet.hidden = true;
  const twoStack = [];
  const closeOrder = [];
  pushOverlayFn({ activeElement: A.trigger }, twoStack, A.sh, () => closeOrder.push("A"));
  pushOverlayFn({ activeElement: A.trigger }, twoStack, bSheet, () => closeOrder.push("B"));
  popOverlayFn(twoStack);
  const midState = A.sh.hidden;
  popOverlayFn(twoStack);
  // After the FIRST pop the bottom layer is still OPEN: that is what "one press
  // closes exactly one layer" means, and it is the assertion that would fail if
  // a single pop unwound the whole stack.
  if (closeOrder.join(",") === "B,A" && midState === false && bSheet.hidden === true &&
      A.sh.hidden === true) {
    ok("two stacked overlays unwind newest-first, one layer per pop");
  } else {
    bad("two stacked overlays unwind newest-first",
      "close order was [" + closeOrder.join(",") + "], after the first pop A.hidden=" + midState +
      ", at the end A.hidden=" + A.sh.hidden + " B.hidden=" + bSheet.hidden +
      " - closing the bottom layer first is the original Escape bug with the stack on top of it");
  }
  const drained = popOverlayFn(twoStack);
  if (drained === false) {
    ok("a third pop on a drained stack reports false");
  } else {
    bad("a third pop on a drained stack reports false", "returned " + JSON.stringify(drained));
  }
}

// The mechanism, named. The effect test above is the load-bearing one; this
// says WHY it passes, so that a future rewrite which fixes the same thing a
// different way is not read as a regression of the filter.
const pushBody = fnBody("pushOverlay");
if (pushBody && /closest\("\[hidden\]"\)/.test(pushBody)) {
  ok("pushOverlay's focusable lookup excludes [hidden] subtrees");
} else {
  bad("pushOverlay's focusable lookup excludes [hidden] subtrees",
    "no closest(\"[hidden]\") filter - querySelector matches hidden descendants happily, and a browser will not focus one");
}

// ---------------------------------------------------------------------------
// THE NAV ROUTER, RUN. Four shipped functions in ONE closure, so the state they
// share is shared for real.
//
// Why the Chat route is a question only RUNNING can answer. setDestination used
// to move aria-current and stop, so the Chat row - which, unlike the four
// overlay rows, has no feature site and no handler of its own to do anything -
// did nothing when pressed. Making it work means routing it to switchTier, and
// "route" and "which tier" are both invisible to a regex: the whole defect is
// that a name appears where no call does, and a shape check passes on a comment.
//
// Why `with`. switchTier assigns activeTier and closeHistoryPanel assigns
// activeOverlay, and both have to PERSIST across the calls below - a second
// switchTier has to see what the first committed, because that is the whole
// question ("is it the last tier USED, or a constant?"). A primitive parameter
// cannot carry a mutation out of a `new Function`, so the usual answer is to
// rewrite the source to `state.activeTier`, and THAT is the trap: a rewrite that
// missed a name would silently change the behaviour under test, and the
// assertions would be measuring the harness. `with (state) { ... }` leaves every
// shipped byte untouched - a name the block does not declare resolves through
// the object, a name it does declare (lastActiveTier, and the four functions)
// shadows it - so the code that runs is the code that ships.
//
// The one thing spliced in from outside is the `let lastActiveTier = ...;`
// DECLARATION, read out of the shipped source by regex rather than written here.
// It has to be spliced because it is not inside any of the four bodies, and it
// must be the shipped line rather than a copy: the effect of seeding it wrong is
// exactly what the assertions below look for, so a harness that seeded it
// correctly itself would be asserting against its own fixture.
// Mutation: `let lastActiveTier = 1;` -> red on the initialisation assertion.
// Mutation: delete the `lastActiveTier = tier;` line from switchTier -> red on
//            the recorded-tier assertion.
// Mutation: `switchTier(1)` in setDestination -> red on the last-used assertion.
const lastDeclM = /^[ \t]*let lastActiveTier = [^;]+;[ \t]*$/m.exec(jsSrc);
// The overlay->destination map is spliced for the same reason as the declaration
// above: updateTierButtonHighlight reads it, and a copy written here would be a
// fixture the assertions then agree with by construction.
const destMapM = /^ {4}const DESTINATION_FOR_OVERLAY = \{[\s\S]*?\n {4}\};[ \t]*$/m.exec(jsSrc);
const navBodies = {
  switchTier: fnBody("switchTier"),
  setDestination: fnBody("setDestination"),
  updateTierButtonHighlight: fnBody("updateTierButtonHighlight"),
  closeHistoryPanel: fnBody("closeHistoryPanel"),
  closeDrivePanel: fnBody("closeDrivePanel"),
};
const navParts = [lastDeclM, destMapM].concat(
  Object.entries(navBodies).map(([k, v]) => (v ? true : null)));
const navBuild = navParts.every(Boolean)
  ? new Function("state", `
      with (state) {
        ${lastDeclM[0].trim()}
        ${destMapM[0].trim()}
        function switchTier(tier) {
${navBodies.switchTier}
        }
        function setDestination(name) {
${navBodies.setDestination}
        }
        function updateTierButtonHighlight() {
${navBodies.updateTierButtonHighlight}
        }
        function closeHistoryPanel() {
${navBodies.closeHistoryPanel}
        }
        function closeDrivePanel() {
${navBodies.closeDrivePanel}
        }
        return {
          switchTier, setDestination, updateTierButtonHighlight,
          closeHistoryPanel, closeDrivePanel,
          getLast: () => lastActiveTier,
          getActive: () => activeTier,
          getOverlay: () => activeOverlay,
        };
      }
    `)
  : null;

if (navBuild) {
  // A stub that performed the behaviour under test would make these assertions
  // pass with the real code deleted, so every one of them is a RECORD of
  // something the shipped function did: sessionStorage writes are how switchTier
  // commits a tier, and output.innerHTML is what it paints. closeHistoryPanel is
  // the SHIPPED one, compiled in above - stubbing it would have made the
  // re-entrant path (overlay closes -> updateTierButtonHighlight ->
  // setDestination("chat") -> switchTier) unreachable, and that path is the
  // whole risk in this change.
  function stageNav(activeTier, activeOverlay) {
    const d = parseHTML(htmlSrc);
    const navDoc = {
      // Only turns text into nodes: the same selector engine the rest of this
      // suite uses, so "[data-destination]" means what it means everywhere else.
      querySelectorAll: (sel) => queryAll(d, sel),
    };
    const commits = [];
    const closed = [];
    // Transcript reads. See the getChatLog stub below for why this exists rather
    // than `output.innerHTML`.
    const repaints = [];
    const state = {
      document: navDoc,
      activeTier: activeTier,
      activeOverlay: activeOverlay,
      liveOutputHTML: null,
      // switchTier's commit, observed where the app actually records it.
      sessionStorage: { setItem: (k, v) => commits.push(k + "=" + v) },
      output: { innerHTML: "initial", scrollIntoView: () => {} },
      // A distinct transcript per tier, so "which tier's chat got painted" is
      // readable rather than inferred.
      //
      // The CALL is also counted, and that count is the only thing that can
      // actually observe a repaint. `output.innerHTML` cannot: switchTier assigns
      // `output.innerHTML = getChatLog(tier)` and the stub returns the same string
      // whichever tier it is asked for at the same point in the flow, so the
      // assignment looks identical whether it happened once or twice. The first
      // draft of the "commits AND repaints" assertion relied on that value and its
      // second half was therefore vacuous - it passed under a mutation that
      // repainted twice. `repaints` counts the reads of the transcript, which is
      // one per switchTier that gets past the early return, so one-per-tap is a
      // real measurement and a double repaint is visible.
      getChatLog: (tier) => { repaints.push(tier); return "log-of-tier-" + tier; },
      setChatLog: () => {},
      saveCurrentTierDraft: () => {},
      restoreTierDraft: () => {},
      restoreFailedSendState: () => {},
      showWelcome: () => {},
      clearTierUnread: () => {},
      updateTier2UnreadBadge: () => {},
      updateComposerMode: () => {},
      closeRemindersPanel: () => closed.push("reminders"),
      closeQuickActionsPanel: () => closed.push("quick-actions"),
      // closeDrivePanel is the SHIPPED one, compiled in above. A stub that merely
      // RECORDED the call went green while re-entering forever: switchTier sees
      // activeOverlay === "drive", calls this, and if it does not clear
      // activeOverlay the derived setDestination routes straight back into
      // switchTier - unbounded recursion, and the assertion below never got to
      // print. That was a defect in the harness, not a finding: the real
      // closeDrivePanel sets activeOverlay = null, which is the one line the
      // re-entrancy depends on, so the shipped function is what runs here.
      closeHistoryDayMenu: () => {},
      closeDriveItemMenu: () => {},
      closeFileViewerModal: () => {},
      driveBtn: { classList: { add: () => {}, remove: () => {} } },
      drivePanel: { hidden: false },
      contentWrap: { hidden: false },
      // NO tierBadge, and its absence is the point. This stage's state is built
      // from what the shipped functions actually reference, so a stub for an
      // element nothing reads is a stub that would hide a writer coming back - or
      // a removal that stopped happening. Nothing in this harness needs it: the
      // tier pill and the Full Mode countdown were both removed at ux-fix-5 and
      // the functions below (toggleSidebar, applySidebarCollapsed,
      // releaseSidebarFocus) never touched them.
      tier1Btn: { classList: { toggle: () => {} } },
      tier2Btn: { classList: { toggle: () => {} } },
      historyBtn: { classList: { add: () => {}, remove: () => {} } },
      historyPanel: { hidden: false },
      historyTierFilter: { querySelectorAll: () => [] },
      historyDayBtnLabel: { textContent: "" },
      historyStatus: { textContent: "" },
      historySelectedDate: "",
      historyEntriesCache: [],
      historyTierMode: "all",
    };
    const nav = navBuild(state);
    return {
      nav: nav, state: state, commits: commits, closed: closed,
      repaints: repaints, doc: d,
    };
  }
  const tierCommits = (s) => s.commits.filter((c) => c === "perla_active_tier=1" ||
    c === "perla_active_tier=2");

  // --- 1. initialisation must NOT commit anything --------------------------
  // The shipped call order that makes this reachable: initAppState() calls
  // updateTierButtonHighlight() -> setDestination("chat"), so the Chat route
  // runs on a plain page load with nothing to go back from. With lastActiveTier
  // equal to activeTier - which is what seeding it from activeTier buys -
  // switchTier takes its `wasSameTier && !hadOverlay` early return and touches
  // nothing. Seeded with a literal instead, this same call would see a
  // disagreement and commit the wrong tier over the restored one, which is the
  // clobber the seeding exists to prevent.
  const init = stageNav(2, null);
  if (init.nav.getLast() === 2) {
    ok("lastActiveTier starts out equal to activeTier, so the Chat route is a no-op on load");
  } else {
    bad("lastActiveTier starts out equal to activeTier",
      "seeded as " + init.nav.getLast() + " while activeTier is 2 - a reload on Tier 2 would be dragged to Tier 1 by the Chat row's own route");
  }
  init.nav.setDestination("chat");
  if (tierCommits(init).length === 0 && init.state.output.innerHTML === "initial") {
    ok("setDestination(\"chat\") during initialisation commits no tier and repaints nothing");
  } else {
    bad("setDestination(\"chat\") during initialisation is a no-op",
      "commits=" + JSON.stringify(tierCommits(init)) + " output=" + init.state.output.innerHTML +
      " - initAppState() calls updateTierButtonHighlight(), so this runs on every load and would overwrite the restored tier");
  }

  // --- 2. Chat returns to the LAST USED tier, not a constant ---------------
  // On Tier 2 with History open. A hardcoded switchTier(1) here commits 1 and
  // paints tier 1's transcript, which is the bug in its most expensive form: the
  // user reads History, presses Chat, and lands in the other conversation.
  const used = stageNav(2, "history");
  used.nav.setDestination("chat");
  const usedCommits = tierCommits(used);
  if (usedCommits.length === 1 && usedCommits[0] === "perla_active_tier=2") {
    ok("Chat returns to the LAST USED tier (2), not a constant - and commits it exactly once");
  } else {
    bad("Chat returns to the last used tier",
      "committed " + JSON.stringify(usedCommits) +
      " - a literal tier, or a re-entrant second commit, would show up as one of these");
  }
  if (used.closed.length === 0 && used.nav.getOverlay() === null &&
      used.state.output.innerHTML === "log-of-tier-2") {
    ok("Chat closed the open overlay and painted the LAST USED tier's transcript");
  } else {
    bad("Chat closed the overlay and painted the last tier's transcript",
      "overlay=" + used.nav.getOverlay() + " output=" + used.state.output.innerHTML +
      " - the overlay's read-only chrome is still up, or the wrong conversation was restored");
  }

  // --- 3. the recorded tier FOLLOWS a real switch --------------------------
  // switchTier(2) on a page sitting at Tier 1, then the same scenario. This is
  // what makes the previous assertion "last USED" rather than "tier 2": the value
  // has to move when the user switches, and move back again.
  const moved = stageNav(1, null);
  moved.nav.switchTier(2);
  const movedRecorded = moved.nav.getLast();
  moved.nav.setDestination("quick-actions"); // a different destination: must not touch the tier
  moved.state.activeOverlay = "history";
  moved.nav.setDestination("chat");
  const movedCommits = tierCommits(moved);
  if (movedRecorded === 2 && movedCommits.length === 2 &&
      movedCommits[0] === "perla_active_tier=2" && movedCommits[1] === "perla_active_tier=2") {
    ok("the recorded tier follows switchTier in both directions, so it is the last USED and not a frozen value");
  } else {
    bad("the recorded tier follows switchTier",
      "recorded=" + movedRecorded + " commits=" + JSON.stringify(movedCommits) +
      " - switchTier(2) must record 2, and the Chat route must then return to 2");
  }

  // --- 3b. the tier BUTTONS, pressed over an open overlay ------------------
  // This is the path the PLACEMENT of `lastActiveTier = tier` inside switchTier
  // actually decides, and it is the one a user takes most: Tier 1, History open,
  // press T2. switchTier closes History, closing it calls
  // updateTierButtonHighlight, and that reaches setDestination("chat") ->
  // switchTier(lastActiveTier) while activeTier is still the OLD tier. So what
  // the nested call does depends entirely on which value lastActiveTier holds at
  // that instant: recorded AFTER the closes, it still holds the old tier, the
  // nested call matches `wasSameTier && !hadOverlay` and returns having done
  // nothing. Recorded BEFORE them, it already holds the new tier, the nested call
  // misses that exit, and one tap on T2 commits and repaints the whole tier
  // twice.
  //
  // An earlier draft of this file asserted only the Chat route, which reaches the
  // same nested call with lastActiveTier and activeTier already EQUAL - so it
  // could not tell the two placements apart, and the mutation that moved the
  // assignment above the closes stayed green. Hence this scenario, which is the
  // only one where the placements differ. It is therefore a SINGLE POINT OF
  // FAILURE for that placement, which is why both halves below are measured.
  //
  // BOTH halves, and they are measured DIFFERENTLY on purpose. `repaints` counts
  // the transcript reads `switchTier` performs; `output.innerHTML` cannot, because
  // the stub returns the same string on both passes and the assignment looks
  // identical whether it ran once or twice. The first draft checked
  // `output.innerHTML === "log-of-tier-2"` and called that a repaint check - it
  // was vacuous, and the repaint half of the name was measuring the commit half a
  // second time. `repaints.length === 1` is a genuine second measurement: the
  // misplaced assignment runs the repaint twice and this catches it on its own.
  const btn = stageNav(1, "history");
  btn.nav.switchTier(2);
  const btnCommits = tierCommits(btn);
  if (btnCommits.length === 1 && btnCommits[0] === "perla_active_tier=2" &&
      btn.repaints.length === 1 && btn.repaints[0] === 2 &&
      btn.nav.getLast() === 2 && btn.nav.getActive() === 2 &&
      btn.closed.length === 0 && btn.state.output.innerHTML === "log-of-tier-2") {
    ok("pressing a tier button over an open overlay commits once and repaints once - the re-entrant Chat call returns without acting");
  } else {
    bad("pressing a tier button over an open overlay commits once and repaints once",
      "commits=" + JSON.stringify(btnCommits) + " repaints=" + JSON.stringify(btn.repaints) +
      " lastActiveTier=" + btn.nav.getLast() +
      " activeTier=" + btn.nav.getActive() + " output=" + btn.state.output.innerHTML +
      " - a second commit or repaint means the nested setDestination(\"chat\") missed switchTier's early return, which is what decides where lastActiveTier is assigned");
  }

  // --- 4. the other four destinations keep their behaviour -----------------
  // Two shapes, because one is not enough. With nothing open, switchTier would
  // hit its early return anyway, so a setDestination that switched tiers for
  // EVERY destination would go unnoticed - which is exactly the mutation this
  // pair of checks exists to catch: dropping the `name === "chat"` guard leaves
  // the no-overlay case identical and only misbehaves once something is open.
  //
  // The second shape is the shipped OPEN path, not a synthetic one: opening Drive
  // sets activeOverlay and then calls updateTierButtonHighlight(), which derives
  // the destination. With the guard gone that same call switches tier, which
  // closes the Drive panel that was being opened.
  const other = stageNav(2, null);
  other.nav.setDestination("drive");
  if (tierCommits(other).length === 0 && other.state.output.innerHTML === "initial") {
    ok("a non-chat destination with nothing open only moves aria-current");
  } else {
    bad("a non-chat destination with nothing open only moves aria-current",
      "commits=" + JSON.stringify(tierCommits(other)) + " output=" + other.state.output.innerHTML);
  }
  const opening = stageNav(2, "drive");
  opening.nav.updateTierButtonHighlight();
  if (tierCommits(opening).length === 0 && opening.closed.length === 0 &&
      opening.nav.getOverlay() === "drive") {
    ok("deriving a destination for an OPEN overlay - the shipped Drive-open path - does not switch tiers, or close the panel being opened");
  } else {
    bad("deriving a destination for an open overlay does not switch tiers",
      "commits=" + JSON.stringify(tierCommits(opening)) + " panelsClosed=" + JSON.stringify(opening.closed) +
      " overlay=" + opening.nav.getOverlay() +
      " - setDestination's tier route is guarded on name === \"chat\"; unguarded it closes the overlay the open path just raised");
  }
  // --- 5. aria-current survives the new call ------------------------------
  // setDestination grew a second statement, and the loop above it is the ONE
  // writer of the attribute - so what matters is that the ADDITION did not
  // swallow it.
  //
  // Reached the way the app reaches it rather than by calling setDestination
  // directly: the overlay is up, updateTierButtonHighlight() derives "history is
  // the current page", then the SHIPPED closeHistoryPanel() runs. That is the
  // transition that has to move the claim off History and onto Chat, and it is
  // the only shape in which the REMOVAL half is exercised at all.
  //
  // An earlier draft started from the markup's own state and pressed Chat, which
  // passed with the harness's removeAttribute stubbed to do NOTHING - Chat already
  // claimed aria-current there, so the four removals were removing an attribute
  // none of the rows had, and the assertion could not fail. Both halves are in
  // the condition: the precondition names who claims it BEFORE, because a
  // precondition that silently did not hold would leave the assertion green for
  // the wrong reason.
  // Mutation: stub removeAttribute as a no-op -> red.
  const aria = stageNav(2, "history");
  const ariaClaims = () => queryAll(aria.doc, "[data-destination]")
    .filter((el) => el.getAttribute("aria-current") === "page")
    .map((el) => el.getAttribute("data-destination"))
    .sort();
  aria.nav.updateTierButtonHighlight();
  const whileOverlayUp = ariaClaims();
  aria.nav.closeHistoryPanel();
  const claims = ariaClaims();
  if (whileOverlayUp.join(",") === "history" && claims.join(",") === "chat") {
    ok("closing the overlay moves aria-current off it and onto Chat, and exactly one row claims it throughout");
  } else {
    bad("closing the overlay moves aria-current onto Chat",
      "with the overlay up: [" + whileOverlayUp.join(", ") + "], after closing: [" + claims.join(", ") + "]" +
      " - two rows claiming it is a screen reader announcing \"current page\" twice, and a row that never lost it is the attribute set without being removed");
  }
} else {
  bad("the six nav functions and lastActiveTier's declaration compile out of the shipped source",
    "declaration: " + (lastDeclM ? "ok" : "missing") +
    ", DESTINATION_FOR_OVERLAY: " + (destMapM ? "ok" : "missing") +
    ", " + Object.keys(navBodies).map((k) => k + ": " + (navBodies[k] ? "ok" : "missing")).join(", ") +
    " - every result below would be untrustworthy");
}

// ---------------------------------------------------------------------------
// THE COLLAPSE TOGGLE AND THE RAIL TOOLTIP, RUN. `applySidebarCollapsed`,
// `toggleSidebar`, `showRailTip` and `hideRailTip` are compiled out of the
// shipped source and called, for the reason the rest of this file gives: whether
// the flag reaches BOTH elements, whether the choice is committed, and whether
// the tooltip appears only in the rail are facts about what the code DOES.
//
// What changed with the redesign, and what this section therefore no longer
// checks: the rail used to open on :hover and :focus-within, so the toggle had to
// push focus off the sidebar and arm a hover lock. The rail is now a plain
// column width, so the opposite is asserted - pressing the toggle leaves focus
// exactly where it was, on the toggle - and there is no lock to arm.
//
// `with (state)` for the same reason as the router harness above: toggleSidebar
// ASSIGNS sidebarCollapsed and sidebarChosen, and a parameter list would flip a
// local copy.
// ---------------------------------------------------------------------------
const applyBody = fnBody("applySidebarCollapsed");
const toggleBody = fnBody("toggleSidebar");
const showTipBody = fnBody("showRailTip");
const hideTipBody = fnBody("hideRailTip");
const compileWith = (b) => (b === null ? null : new Function("state", `with (state) {\n${b}\n}`));
const applyFn = compileWith(applyBody);
const toggleFn = compileWith(toggleBody);
// showRailTip(row) takes the row as its one parameter.
const showTipFn = showTipBody === null ? null : new Function("state", "row", `with (state) {\n${showTipBody}\n}`);
const hideTipFn = compileWith(hideTipBody);

if (applyFn && toggleFn && showTipFn && hideTipFn) {
  ok("applySidebarCollapsed, toggleSidebar, showRailTip and hideRailTip compile out of the shipped source");
} else {
  bad("the four rail functions compile out of the shipped source",
    "apply:" + !!applyFn + " toggle:" + !!toggleFn + " showRailTip:" + !!showTipFn + " hideRailTip:" + !!hideTipFn +
    " - every result below would be untrustworthy");
}

function stageRail(collapsed, opts) {
  opts = opts || {};
  const d = parseHTML(htmlSrc);
  const sidebar = query(d, "#sidebar");
  const app = query(d, "#app");
  const btn = query(d, "#sidebarCollapse");
  app.hidden = false;
  const commits = [];
  let hides = 0;
  const fakeDoc = {
    getElementById: (id) => (id === "sidebarCollapse" ? btn : id === "app" ? app : null),
  };
  const state = {
    sidebar: sidebar, sidebarCollapsed: collapsed, sidebarChosen: false, document: fakeDoc,
    SIDEBAR_KEY: "perla_sidebar_collapsed",
    localStorage: {
      setItem: (k, v) => { if (opts.storageThrows) throw new Error("blocked"); commits.push(k + "=" + v); },
    },
  };
  state.hideRailTip = () => { hides++; };
  state.applySidebarCollapsed = () => applyFn(state);
  return {
    sidebar: sidebar, app: app, btn: btn, commits: commits, state: state,
    get hides() { return hides; },
    apply: (c) => { state.sidebarCollapsed = c; state.applySidebarCollapsed(); },
    toggle: () => toggleFn(state),
  };
}

if (applyFn && toggleFn) {
  const e = stageRail(false);
  e.apply(false);
  if (e.sidebar.dataset.collapsed === "false" && e.app.dataset.collapsed === "false" &&
      e.btn.getAttribute("aria-expanded") === "true" &&
      e.btn.getAttribute("aria-label") === "Collapse navigation") {
    ok("expanded: #sidebar and #app both carry data-collapsed=false, aria-expanded is true, the control says Collapse");
  } else {
    bad("expanded state is written to both elements and the control",
      "sidebar=" + e.sidebar.dataset.collapsed + " app=" + e.app.dataset.collapsed +
      " aria-expanded=" + e.btn.getAttribute("aria-expanded") + " aria-label=" + e.btn.getAttribute("aria-label") +
      " - #app missing means the grid track never changes width");
  }

  const c = stageRail(true);
  c.apply(true);
  if (c.sidebar.dataset.collapsed === "true" && c.app.dataset.collapsed === "true" &&
      c.btn.getAttribute("aria-expanded") === "false" &&
      c.btn.getAttribute("aria-label") === "Expand navigation" &&
      c.btn.getAttribute("data-tooltip") === "Expand navigation") {
    ok("collapsed: both elements carry data-collapsed=true, aria-expanded is false, and the label and the rail tooltip say Expand");
  } else {
    bad("collapsed state is written to both elements and the control",
      "sidebar=" + c.sidebar.dataset.collapsed + " app=" + c.app.dataset.collapsed +
      " aria-expanded=" + c.btn.getAttribute("aria-expanded") + " aria-label=" + c.btn.getAttribute("aria-label") +
      " data-tooltip=" + c.btn.getAttribute("data-tooltip"));
  }

  const t = stageRail(false);
  t.toggle();
  if (t.sidebar.dataset.collapsed === "true" && t.app.dataset.collapsed === "true" &&
      t.state.sidebarChosen === true && t.commits.join(",") === "perla_sidebar_collapsed=1" && t.hides === 1) {
    ok("toggleSidebar() collapses both elements, records that the person chose, commits it for the next load, and drops any open tooltip");
  } else {
    bad("toggleSidebar() collapses, records the choice, commits and hides the tooltip",
      "sidebar=" + t.sidebar.dataset.collapsed + " app=" + t.app.dataset.collapsed +
      " chosen=" + t.state.sidebarChosen + " commits=[" + t.commits.join(", ") + "] tipHides=" + t.hides);
  }
  t.toggle();
  if (t.sidebar.dataset.collapsed === "false" && t.app.dataset.collapsed === "false" &&
      t.commits.join(",") === "perla_sidebar_collapsed=1,perla_sidebar_collapsed=0") {
    ok("a second toggle expands again and commits 0, so the two states round-trip");
  } else {
    bad("a second toggle expands again and commits 0",
      "sidebar=" + t.sidebar.dataset.collapsed + " commits=[" + t.commits.join(", ") + "]");
  }

  // Focus is NOT moved. The old rail needed releaseSidebarFocus because
  // :focus-within held it open; this one is a column width, and the person who
  // pressed the toggle with the keyboard is about to press it again.
  const f = stageRail(false);
  f.btn.hidden = false;
  f.btn.focus();
  f.toggle();
  if (focusSinks.activeElement === f.btn) {
    ok("pressing the toggle leaves focus on the toggle - nothing is moved off the sidebar, because nothing holds the rail open any more");
  } else {
    bad("pressing the toggle leaves focus where it was",
      "activeElement is no longer #sidebarCollapse: something moves focus on collapse, which is the workaround the old hover rail needed and this one does not");
  }

  // A blocked localStorage (private mode, a locked-down browser) must not stop
  // the toggle working for the rest of the page load.
  const s = stageRail(false, { storageThrows: true });
  let threw = false;
  try { s.toggle(); } catch (err) { threw = true; }
  if (!threw && s.sidebar.dataset.collapsed === "true") {
    ok("a localStorage that throws does not stop the toggle: the state still changes for this page load");
  } else {
    bad("a localStorage that throws does not stop the toggle",
      "threw=" + threw + " collapsed=" + s.sidebar.dataset.collapsed);
  }
}

if (showTipFn && hideTipFn) {
  function stageTip(collapsed) {
    const classes = new Set();
    const railTip = {
      textContent: "", style: {},
      classList: {
        add: (c) => classes.add(c), remove: (c) => classes.delete(c),
        contains: (c) => classes.has(c),
      },
    };
    const sidebar = { getBoundingClientRect: () => ({ right: 64 }) };
    const row = {
      getAttribute: (n) => (n === "data-tooltip" ? "Drive" : null),
      getBoundingClientRect: () => ({ top: 100, height: 36 }),
    };
    const state = { railTip: railTip, sidebar: sidebar, sidebarCollapsed: collapsed, railTipRow: null, railTipTimer: null };
    return { railTip: railTip, row: row, state: state, classes: classes };
  }
  const r2 = stageTip(true);
  showTipFn(r2.state, r2.row);
  if (r2.railTip.textContent === "Drive" && r2.railTip.style.left === "72px" &&
      r2.railTip.style.top === "118px" && r2.classes.has("show")) {
    ok("in the rail, the tooltip shows the row's data-tooltip, 8px right of the sidebar edge and centred on the row's midline");
  } else {
    bad("in the rail the tooltip shows the row's label beside it",
      "text=" + r2.railTip.textContent + " left=" + r2.railTip.style.left + " top=" + r2.railTip.style.top +
      " shown=" + r2.classes.has("show"));
  }
  const r3 = stageTip(false);
  showTipFn(r3.state, r3.row);
  if (!r3.classes.has("show") && r3.railTip.textContent === "") {
    ok("expanded, the tooltip never appears - each row already shows its own label");
  } else {
    bad("expanded, the tooltip never appears", "shown=" + r3.classes.has("show") + " text=" + r3.railTip.textContent);
  }
  hideTipFn(r2.state);
  if (!r2.classes.has("show") && r2.state.railTipRow === null) {
    ok("hideRailTip removes the tooltip and forgets the row it was for");
  } else {
    bad("hideRailTip removes the tooltip and forgets the row", "shown=" + r2.classes.has("show") + " row=" + r2.state.railTipRow);
  }
}

// The sidebar is not on the overlay stack, and neither are any pointer or focus
// handlers. pushOverlay / popOverlay belong to the phone sheet: it is a thing the
// person opened and Escape can close, which a permanent column is not. Asserted
// by WHICH function each call sits in, found by counting braces.
{
  function fnSpan(name) {
    const i = jsSrc.indexOf("function " + name + "(");
    if (i === -1) return null;
    let depth = 0, started = false;
    for (let j = jsSrc.indexOf("{", i); j < jsSrc.length; j++) {
      if (jsSrc[j] === "{") { depth++; started = true; }
      else if (jsSrc[j] === "}") { depth--; if (started && depth === 0) return [i, j]; }
    }
    return null;
  }
  const owners = ["pushOverlay", "popOverlay", "closeTopOverlay", "openSidebarSheet",
    "closeSidebarSheet", "parkSidebarRows", "applySidebarCollapsed", "toggleSidebar",
    "showRailTip", "hideRailTip"];
  const spans = {};
  for (const n of owners) spans[n] = fnSpan(n);
  const ownerOf = (idx) => {
    for (const n of owners) { const sp = spans[n]; if (sp && idx > sp[0] && idx < sp[1]) return n; }
    return /addEventListener\("keydown"/.test(jsSrc.slice(Math.max(0, idx - 400), idx)) ? "the Escape dispatcher" : "<top level>";
  };
  const sites = (re) => { const out = []; const r = new RegExp(re, "g"); let m; while ((m = r.exec(jsSrc)) !== null) out.push(m.index); return out; };
  const isDef = (i) => /function\s*$/.test(jsSrc.slice(Math.max(0, i - 12), i));
  const pushOwners = sites("pushOverlay\\(").filter((i) => !isDef(i)).map(ownerOf);
  const popOwners = sites("(?:popOverlay|closeTopOverlay)\\(\\)").filter((i) => !isDef(i)).map(ownerOf);
  const railFns = ["toggleSidebar", "applySidebarCollapsed", "showRailTip", "hideRailTip"];
  const railTouchesStack = railFns.filter((n) => spans[n] && /pushOverlay|popOverlay|closeTopOverlay/.test(jsSrc.slice(spans[n][0], spans[n][1])));
  if (pushOwners.join(",") === "openSidebarSheet" &&
      popOwners.slice().sort().join(",") === "closeSidebarSheet,closeTopOverlay,the Escape dispatcher" &&
      railTouchesStack.length === 0) {
    ok("the overlay stack is touched only by the sheet's own path (push: " + pushOwners.join(", ") + "; pop: " + popOwners.join(", ") + ") and by none of the rail's functions");
  } else {
    bad("the overlay stack is touched only by the sheet",
      "push from [" + pushOwners.join(", ") + "]; pop from [" + popOwners.join(", ") + "]; rail functions naming the stack: [" + railTouchesStack.join(", ") + "]");
  }
}
// The DONE sentinel. Printed LAST, after every assertion, and it is the only
// thing the wrapper treats as proof this harness reached its end.
//
// A summary line is not that proof. `process.exit()` inside a REQUIRED module
// kills the requiring module too, so a harness that dies partway through - or one
// that is stubbed to print nothing - can leave the OTHER harness's assertions
// silently unrun while both processes still exit 0 and no FAIL line appears. The
// wrapper's at-least floor cannot see that either, because a crash after the last
// assertion has already printed every PASS line the floor counts. Only a line
// that cannot be reached without reaching the end can.
//
// The count travels WITH the sentinel so the wrapper never has to know how many
// assertions this file should have, and so "nav_focus_effect_test reported 74,
// expected 13" names the half that is wrong.
//
// THE COUNT IS ASSERTIONS RUN, not assertions PASSED - `pass + fail`. It used to
// print `pass`, which made the two questions the wrapper asks collapse into one
// and produced a misleading diagnosis: a single genuinely failing assertion
// dropped the count below the expected one, so the wrapper reported "a lost
// assertion, or a DOUBLE-RUN one" - naming two causes when the cause was neither.
// The real failure was already printed as its own FAIL line and counted as one;
// the count gate then re-reported it as a bookkeeping problem.
//
// `pass + fail` is what the gate is actually asking. How many assertions did this
// harness RUN? That is invariant under a legitimate failure and still catches both
// defects the gate exists for:
//   - a LOST assertion (deleted, or a harness that died before reaching it)
//   - a DOUBLE-RUN one (the split seam losing its `require.main` guard)
// so neither is given up to buy a cleaner diagnosis. The failure tally stays on
// its own line above, which is where a real failure is reported from.
console.log("");
console.log("  " + pass + " passed, " + fail + " failed");
console.log("DONE nav_focus_effect_test " + (pass + fail));
process.exit(fail === 0 ? 0 : 1);