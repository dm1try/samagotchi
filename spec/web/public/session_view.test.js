import "./dom_shim.js";
import test from "node:test";
import assert from "node:assert/strict";
import { createSessionView } from "../../../lib/samagotchi/web/public/session_view.js";
import { createSessionStore } from "../../../lib/samagotchi/web/public/session_store.js";
import { emptySessionState } from "../../../lib/samagotchi/web/public/session_state.js";
import { createGapClock } from "../../../lib/samagotchi/web/public/time_gaps.js";
import { drawnHistory } from "./drawn_history.js";
import { historyShape } from "../../../lib/samagotchi/web/public/history_shape.js";
import { sessionFieldsFrom } from "../../../lib/samagotchi/web/public/session_payload.js";
import { chipTemplate, createSettingsControl } from "../../../lib/samagotchi/web/public/settings_chip.js";
import { render } from "../../../lib/samagotchi/web/public/vendor/lit-html.js";

const settle = () => new Promise((resolve) => setImmediate(resolve));

function deferred() {
  let resolve;
  const promise = new Promise((res) => { resolve = res; });
  return { promise, resolve };
}

// The page around the view, every hook recording its name and arguments
// (+calls+); +read(id, opts)+ answers getSession.
function fakePage({ read = async () => ({}) } = {}) {
  const calls = [];
  const rec = (name, ret) => (...args) => {
    calls.push([name, ...args]);
    return typeof ret === "function" ? ret(...args) : ret;
  };
  const proxy = (prefix, returns = {}) => new Proxy({}, {
    get: (_, name) => rec(`${prefix}.${String(name)}`, returns[name]),
  });
  const store = createSessionStore({ initial: emptySessionState() });
  const historyEl = document.createElement("div");
  // The stage (turnDom.root): where a finished turn's bubbles sit until they slide into the history.
  const stageEl = document.createElement("div");
  const page = { calls, read, pending: null, capabilities: {}, names: () => calls.map((c) => c[0]) };
  const liveTurn = {
    running: false,
    serverGen: null,
    timing: {
      ended: 0, turnId: null,
      start: rec("timing.start"), finish: rec("timing.finish"),
      capture: () => ({ turnId: "t1" }), finishLine: rec("timing.finishLine"),
    },
  };
  // A prompt bubble, as bubbles.js makes one: at the history's end.
  const makeUserBubble = (text, opts) => {
    calls.push(["makeUserBubble", text, opts]);
    const el = document.createElement("div");
    el.className = "bubble user";
    el.textContent = text;
    historyEl.appendChild(el);
    return el;
  };
  const deps = {
    store, historyEl,
    getSession: (...args) => {
      calls.push(["getSession", ...args]);
      return page.read(...args);
    },
    liveTurn,
    turnDom: new Proxy(proxy("turnDom", { turnEnded: () => [] }), { get: (t, name) => (name === "root" ? stageEl : t[name]) }),
    questionCards: {
      ...proxy("questionCards"),
      pendingQuestion: () => page.pending,
      resolveQuestion: rec("questionCards.resolveQuestion"),
      renderQuestion: rec("questionCards.renderQuestion"),
      markRelayed: rec("questionCards.markRelayed"),
      renderContinue: rec("questionCards.renderContinue"),
    },
    shownTexts: { seed: rec("shownTexts.seed") },
    objectives: { reset: rec("objectives.reset"), seed: rec("objectives.seed") },
    featureGates: { prime: rec("featureGates.prime") },
    markdownTip: { show: rec("markdownTip.show") },
    workingSet: null,
    wsPreview: { reset: rec("wsPreview.reset") },
    pictures: { close: rec("pictures.close") },
    gapClock: createGapClock(),
    bubbles: {
      makeUserBubble, addEndBubble: rec("addEndBubble"), showGuardrailWarning: rec("showGuardrailWarning"),
      showRecap: rec("showRecap"),
    },
    cards: { placeSnapshotCards: rec("placeSnapshotCards"), upsertCard: rec("upsertCard") },
    markdown: { linkTextRefs: rec("linkTextRefs"), applyFinalMarkdown: rec("applyFinalMarkdown") },
    capabilities: () => page.capabilities,
    page: {
      setReviseAnchor: rec("setReviseAnchor"), renderInitRow: rec("renderInitRow"),
      setMarkdownWarning: rec("setMarkdownWarning"), setCapabilities: rec("setCapabilities"),
      findInTurnRoots: () => [...historyEl.querySelectorAll(".bubble")],
      appendToHistory: (el) => { historyEl.appendChild(el); },
      setTurnRunning: rec("setTurnRunning", (running) => { liveTurn.running = running; }),
      mergeTurnTiming: rec("mergeTurnTiming", async () => true),
      applySessionPayload: rec("applySessionPayload", (...args) => page.applySessionPayload?.(...args)), turnEndStatus: rec("turnEndStatus"),
      replaceSelectedCard: rec("replaceSelectedCard"),
    },
    later: {
      handlers: () => ({ turn_started: rec("handlers.turn_started") }),
      composer: () => ({ newVisit: rec("composer.newVisit"), applyPrefs: rec("composer.applyPrefs") }),
      drafts: () => ({ show: rec("drafts.show"), commandsRead: rec("drafts.commandsRead") }),
      followContinuedDrafts: rec("followContinuedDrafts"),
      ownerVerify: () => ({ clear: rec("ownerVerify.clear"), renderSaved: rec("ownerVerify.renderSaved") }),
      commandList: () => ({ close: rec("commandList.close") }),
      initTasks: () => new Map(),
      resetTurnView: rec("resetTurnView"),
    },
  };
  return { page, store, historyEl, stageEl, liveTurn, view: createSessionView(deps) };
}

const count = (page, name) => page.names().filter((n) => n === name).length;
const session = { id: "s1", status: "idle", model_name: "qwen", working_directory: "/w" };

test("renderSessionView draws the history, the kept command bubbles after their turn, then a failed turn's prompt", () => {
  const { page, store, historyEl, view } = fakePage();
  store.update({ selected: "s1" });
  const { items, drawings } = drawnHistory([
    { role: "user", content: "first", turn_id: "t1" },
    { role: "assistant", content: "one", turn_id: "t1" },
  ]);
  const kept = document.createElement("div");
  kept.className = "bubble command";
  kept.textContent = "/help";
  view.renderSessionView(
    { session, messages: items, turn_drawings: drawings, failed_turn: { prompt: "again", error: "boom" } },
    { kept: [{ el: kept, anchor: { users: 1, shells: 0 } }] },
  );
  const bubbles = [...historyEl.querySelectorAll(".bubble.user, .bubble.command")];
  assert.deepEqual(bubbles.map((b) => b.textContent.trim().split("\n")[0]), ["first", "/help", "again"]);
  assert.equal(bubbles[2].dataset.failedTurn, "1");
  assert.equal(count(page, "addEndBubble"), 1);
  assert.equal(count(page, "ownerVerify.renderSaved"), 1);
  assert.equal(store.current.model, "qwen");
});

test("renderSessionView has the saved drafts checked by the session's commands", () => {
  const { page, view } = fakePage();
  view.renderSessionView({ session: { id: "s1", status: "idle" }, messages: [], commands: [{ name: "/secret", private: true }] });
  assert.equal(page.names().filter((name) => name === "drafts.commandsRead").length, 1);
});

test("renderSessionView replays a running turn through the handlers, marked replayed", () => {
  const { page, store, view } = fakePage();
  store.update({ selected: "s1" });
  view.renderSessionView({
    session: { ...session, status: "running" }, messages: [],
    replay: [{ type: "turn_started", turn_id: "t2" }, { type: "no_such_event" }],
    current_turn: { turn_id: "t2" },
  });
  assert.deepEqual(page.calls.find((c) => c[0] === "handlers.turn_started"), ["handlers.turn_started", { type: "turn_started", turn_id: "t2", replayed: true }]);
});

test("renderSessionView of an empty session says so; a pending question and a continue offer come back", () => {
  const { page, store, historyEl, view } = fakePage();
  store.update({ selected: "s1" });
  view.renderSessionView({
    session, messages: [],
    pending_question: { id: "q1", status: "pending", relayed_to: "parent" },
    continue_offer: { id: "c1" },
  });
  assert.ok(historyEl.textContent.includes("No output yet"));
  assert.deepEqual(page.calls.find((c) => c[0] === "questionCards.markRelayed"), ["questionCards.markRelayed", "q1", "parent"]);
  assert.equal(count(page, "questionCards.renderContinue"), 1);
});

test("forgetSession starts the page over; keepVerify (the same session again) keeps Verify, Revise, the reader and the picture viewer", () => {
  const { page, store, view } = fakePage();
  store.update({ current: { model: "qwen" } });
  view.forgetSession({ keepVerify: true });
  assert.equal(count(page, "ownerVerify.clear"), 0);
  assert.equal(count(page, "setReviseAnchor"), 0);
  assert.equal(store.current.model, emptySessionState().model);
  for (const name of ["commandList.close", "resetTurnView", "objectives.reset", "renderInitRow", "composer.newVisit"]) {
    assert.equal(count(page, name), 1, name);
  }
  assert.deepEqual(page.calls.find((c) => c[0] === "setCapabilities"), ["setCapabilities", null, null]);

  // The same session again keeps the reader; another one (or the start page) resets it.
  assert.equal(count(page, "wsPreview.reset"), 0);
  assert.equal(count(page, "pictures.close"), 0);
  view.forgetSession();
  assert.equal(count(page, "wsPreview.reset"), 1);
  assert.equal(count(page, "pictures.close"), 1, "another session closes the picture viewer");
  assert.equal(count(page, "ownerVerify.clear"), 1);
  assert.deepEqual(page.calls.find((c) => c[0] === "setReviseAnchor"), ["setReviseAnchor", null]);
});

test("endTurnView: an ended turn counts, a gone worker's doesn't; a cancel says so; the pending question goes", () => {
  const { page, liveTurn, view } = fakePage();
  liveTurn.running = true;
  view.endTurnView("completed");
  assert.equal(liveTurn.timing.ended, 1);
  assert.equal(liveTurn.running, false);
  view.endTurnView("gone", "the worker left", { stopped: true });
  assert.equal(liveTurn.timing.ended, 1);
  assert.deepEqual(page.calls.find((c) => c[0] === "addEndBubble"), ["addEndBubble", "the worker left", { stopped: true }]);
  page.pending = { id: "q1" };
  view.endTurnView("canceled", "canceled");
  assert.deepEqual(page.calls.filter((c) => c[0] === "timing.finish").map((c) => c[1]),
    [{ canceled: false }, { canceled: false }, { canceled: true }]);
  assert.deepEqual(page.calls.find((c) => c[0] === "questionCards.resolveQuestion"),
    ["questionCards.resolveQuestion", "q1", { cancelled: true, reason: "turn ended" }]);
});

test("endTurnView of an empty answer puts its notice in the history when the turn block didn't", () => {
  const { historyEl, view } = fakePage();
  view.endTurnView("completed", null, { emptyAnswer: { reason: "empty" } });
  assert.equal(historyEl.children.length, 1);
});

test("readTurnEnd reads the turn's end into the page; on another session by then it is a no-op", async () => {
  const thinking = { level: "high" };
  const { page, store, view } = fakePage({ read: async () => ({ session: { ...session, thinking }, timing: {}, messages: [] }) });
  await view.readTurnEnd();
  assert.equal(count(page, "getSession"), 0, "no session open: no read");

  store.update({ selected: "s1" });
  await view.readTurnEnd();
  assert.deepEqual(page.calls.find((c) => c[0] === "getSession"), ["getSession", "s1", { tail: true, recent: true, turnId: "t1" }]);
  assert.deepEqual(page.calls.find((c) => c[0] === "applySessionPayload")[2],
    { fields: ["usedMemories", "promptNotes", "promptParts", "thinking"] });
  assert.equal(count(page, "timing.finishLine"), 1);
  assert.equal(count(page, "applyFinalMarkdown"), 1);

  const pending = deferred();
  page.read = () => pending.promise;
  const reading = view.readTurnEnd();
  store.update({ selected: "s2" });
  pending.resolve({ session, timing: {}, messages: [] });
  await reading;
  await settle();
  assert.equal(count(page, "mergeTurnTiming"), 1);
  assert.equal(count(page, "applyFinalMarkdown"), 1);
});

test("a turn-end tail redraws the open settings panel with the worker's failed model-list mapping", async (t) => {
  const thinking = { level: "max", source: "session", own: "max", levels: ["off", "high"],
                     runs_at: { max: "high" }, why: "failed" };
  const { page, store, view } = fakePage({
    read: async () => ({ tail: true, session: { id: "s1", status: "idle", used_memory_names: [], prompt_notes: [], thinking },
                         timing: {}, messages: [] }),
  });
  const previous = { ...thinking, runs_at: { max: "xhigh" }, why: "not_offered" };
  store.update({ selected: "s1", current: { thinking: previous } });
  const el = document.createElement("div");
  document.body.append(el);
  render(chipTemplate({ thinking: previous }), el);
  const ctl = createSettingsControl({
    el, summaries: () => ({ thinking: store.current.thinking }), session: () => store.selected,
    run: () => {}, win: { innerWidth: 1000, innerHeight: 800 },
  });
  const pop = document.getElementById("settingsPopover");
  t.after(() => { ctl.close(); el.remove(); pop.remove(); });
  store.on("settingsPanel", () => ctl.refresh());
  page.applySessionPayload = (data, { fields }) => store.update({ current: sessionFieldsFrom(data, fields) });
  el.querySelector("[data-settings-chip]").click();
  assert.match(pop.textContent, /it runs at xhigh, the nearest/);

  await view.readTurnEnd();

  assert.equal(ctl.open, true);
  assert.match(pop.textContent, /The host's model list couldn't be read: max runs at high for now\./);
  assert.doesNotMatch(pop.textContent, /it runs at xhigh/);
});

// messages-edit P4b/P4c: the tail read's refs on the turn's live prompt and answer, which may still be on the stage
// (a session's first turn: they slide into the history later), so the pill names them with no reload.
test("readTurnEnd stamps the turn's refs on its bubbles, in the history or still on the stage", async () => {
  const refs = { opening: "#1:00d8", answer: "#6:9ffd" };
  const { store, historyEl, stageEl, view } = fakePage({ read: async () => ({ session, timing: {}, messages: [], refs }) });
  stageEl.innerHTML = '<div class="bubble user" data-turn-id="t1">p</div><div class="bubble output" data-answer-turn="t1">a</div>';
  historyEl.innerHTML = '<div class="bubble user" data-turn-id="t0">old</div>';
  store.update({ selected: "s1" });
  await view.readTurnEnd();
  assert.deepEqual([...stageEl.children].map((el) => el.dataset.ref), ["#1:00d8", "#6:9ffd"]);
  assert.equal(historyEl.firstElementChild.dataset.ref, undefined, "another turn's bubble untouched");
});

test("historyOpts reads the page's capabilities at the call", () => {
  const { page, view } = fakePage();
  page.capabilities = { editor: true };
  assert.deepEqual(view.historyOpts({ current_turn: { turn_id: "t9" } }).capabilities, { editor: true });
  assert.equal(view.historyOpts().runningTurnId, null);
  assert.equal(view.historyOpts({ current_turn: { turn_id: "t9" } }).runningTurnId, "t9");
});

test("reloadRender draws a read as a reload draws it: the same shape the page renders", () => {
  const { store, historyEl, view } = fakePage();
  store.update({ selected: "s1" });
  const { items, drawings } = drawnHistory([
    { role: "user", content: "first", turn_id: "t1" },
    { role: "assistant", content: "one", turn_id: "t1" },
    { role: "user", content: "second", turn_id: "t2" },
    { role: "assistant", content: "two", turn_id: "t2" },
  ]);
  const data = {
    session, messages: items, turn_drawings: drawings,
    timing: { started_at: "2026-11-14T10:00:00+01:00", turn_records: [{ turn_id: "t1", duration_ms: 1200 }, { turn_id: "t2", duration_ms: 800 }] },
  };
  view.renderSessionView(data);
  const holder = document.createElement("div");
  holder.append(view.reloadRender(data));
  assert.deepEqual(historyShape(holder), historyShape(historyEl));
  assert.ok(historyShape(historyEl).length > 0);
});

test("forgetSession swaps the composer's draft to the session now open (\"\" the start page), before its visit and prefs", () => {
  const { page, store, view } = fakePage();
  store.update({ selected: "s2" });
  view.forgetSession();
  const names = page.names();
  assert.deepEqual(page.calls.filter((c) => c[0] === "drafts.show"), [["drafts.show", "s2"]]);
  assert.ok(names.indexOf("drafts.show") < names.indexOf("composer.newVisit"));
  assert.ok(names.indexOf("drafts.show") < names.indexOf("composer.applyPrefs"));
  store.update({ selected: null });
  view.forgetSession();
  assert.deepEqual(page.calls.filter((c) => c[0] === "drafts.show").at(-1), ["drafts.show", ""]);
});

test("forgetSession hands over the left session's draft when it was continued elsewhere, after the swap", () => {
  const { page, store, view } = fakePage();
  store.update({ selected: "s2" });
  view.forgetSession();
  const names = page.names();
  assert.equal(count(page, "followContinuedDrafts"), 1);
  assert.ok(names.indexOf("drafts.show") < names.indexOf("followContinuedDrafts"));
});

// The reader's place across a re-render (reader_place.js): the history drawn,
// no scroll to its end, the place's turn put back at its offset, and kept there
// once something follows to the end after it. A layout of the spec's own:
// every element 200 px under the history's top, less its scrollTop.
test("renderSessionView with the reader's place keeps it instead of scrolling to the end; without one, the end", () => {
  const proto = window.HTMLElement.prototype;
  const rects = proto.getBoundingClientRect;
  const clientRects = proto.getClientRects;
  const raf = globalThis.requestAnimationFrame;
  const frames = [];
  let history = null;
  proto.getBoundingClientRect = function () {
    if (this === history) return { top: 0, bottom: 500 };
    const top = 200 - (history?.scrollTop ?? 0);
    return { top, bottom: top + 60 };
  };
  proto.getClientRects = () => [{}];
  globalThis.requestAnimationFrame = (fn) => frames.push(fn);
  // Runs the frames asked for so far (a frame may ask for the next one).
  const nextFrame = () => frames.splice(0).forEach((fn) => fn());
  const draw = (place) => {
    const made = fakePage();
    history = made.historyEl;
    made.store.update({ selected: "s1" });
    let top = 0;
    made.height = 5000;
    made.writes = [];
    Object.defineProperties(made.historyEl, {
      scrollTop: { get: () => top, set: (v) => { made.writes.push(v); top = v; }, configurable: true },
      scrollHeight: { get: () => made.height, configurable: true },
      clientHeight: { get: () => 500, configurable: true },
    });
    const { items, drawings } = drawnHistory([
      { role: "user", content: "first", turn_id: "t1" },
      { role: "assistant", content: "one", turn_id: "t1" },
    ]);
    made.view.renderSessionView({ session, messages: items, turn_drawings: drawings }, { place });
    return made;
  };
  try {
    const opened = draw(null);
    assert.deepEqual(opened.writes, [5000], "no place: the end");
    // The fold rows and copy buttons that land after the draw: still the end.
    opened.height = 5600;
    nextFrame();
    assert.deepEqual(opened.writes, [5000, 5600]);

    const { historyEl, view, writes } = draw({ role: "prompt", turnId: "t1", offset: 50 });
    assert.ok(!writes.includes(5000), "no scroll to the end");
    assert.equal(historyEl.scrollTop, 150, "the turn's prompt 50 px under the top");
    // A follow to the end after the render: the next frame puts the place back.
    historyEl.scrollTop = 5000;
    nextFrame();
    assert.equal(historyEl.scrollTop, 150);
    // The place is the view's to take while its drawing is the open session's.
    assert.deepEqual(view.capturePlace(), { role: "prompt", turnId: "t1", offset: 50, index: 0, count: 2, at: 50 });
    view.forgetSession();
    assert.ok(view.capturePlace() === null, "after forgetSession: none");
    historyEl.scrollTop = 5000;
    nextFrame();
    assert.equal(historyEl.scrollTop, 5000, "forgetSession ended the settle window");
  } finally {
    proto.getBoundingClientRect = rects;
    proto.getClientRects = clientRects;
    globalThis.requestAnimationFrame = raf;
  }
});
