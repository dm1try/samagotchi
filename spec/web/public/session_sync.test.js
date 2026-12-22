import "./dom_shim.js";
import test from "node:test";
import assert from "node:assert/strict";
import { createSessionSync, RESYNC_RETRIES, STREAM_RETRY_MS } from "../../../lib/samagotchi/web/public/session_sync.js";
import { createSessionStore } from "../../../lib/samagotchi/web/public/session_store.js";
import { emptySessionState } from "../../../lib/samagotchi/web/public/session_state.js";

// The microtasks a resolved read runs through (the awaits in resync).
const settle = () => new Promise((resolve) => setImmediate(resolve));

// A read the spec answers by hand: getSession returns it, resolve/reject settle it.
function deferred() {
  let resolve, reject;
  const promise = new Promise((res, rej) => { resolve = res; reject = rej; });
  return { promise, resolve, reject };
}

// The page around the sync, every hook recording its name and arguments
// (+calls+); +read(id)+ answers getSession.
function fakePage({ read = async () => ({ messages: [] }), viewerKind = "owner", now = () => Date.now() } = {}) {
  // viewerKind: the page's viewer, which no longer decides a reconnect.
  const calls = [];
  const rec = (name, ret) => (...args) => {
    calls.push([name, ...args]);
    return typeof ret === "function" ? ret(...args) : ret;
  };
  const store = createSessionStore({ initial: emptySessionState() });
  const historyEl = document.createElement("div");
  const emptyEl = document.createElement("div");
  const page = { calls, stopping: null, streams: [], read, place: null, names: () => calls.map((c) => c[0]) };
  const proxy = (prefix) => new Proxy({}, { get: (_, name) => rec(`${prefix}.${String(name)}`) });
  const liveTurn = { running: false, forget: rec("liveTurn.forget") };
  const deps = {
    store, historyEl, emptyEl,
    getSession: (...args) => {
      calls.push(["getSession", ...args]);
      return page.read(...args);
    },
    openStream: (id, fromSeq, handlers, opts) => {
      calls.push(["openStream", id, fromSeq]);
      // A handle as data.js makes one: +opened+ once it opened, the last
      // handled event's id (+lastEventId+), +eventReceived+.
      const control = { live: false, opened: false, eventReceived: false, lastEventId: null, close: rec("stream.close"), opts };
      page.streams.push(control);
      return control;
    },
    liveTurn, now,
    viewer: viewerKind === null ? undefined : { kind: () => viewerKind },
    turnDom: proxy("turnDom"),
    questionCards: proxy("questionCards"),
    contextChips: { load: rec("contextChips.load"), refresh: rec("contextChips.refresh") },
    participantsControl: { load: rec("participantsControl.load") },
    view: {
      forgetSession: rec("forgetSession"),
      leaveSession: () => page.calls.push(["leaveSession", store.selected]),
      renderSessionView: rec("renderSessionView"),
      endTurnView: rec("endTurnView"),
      // The reader's place (session_view.js capturePlace): +page.place+.
      capturePlace: () => { calls.push(["capturePlace"]); return page.place; },
    },
    page: {
      clearNotice: rec("clearNotice"), setSessionHash: rec("setSessionHash"), setTurnRunning: rec("setTurnRunning"),
      setLiveStatus: rec("setLiveStatus"), replaceCard: rec("replaceCard"), addEndBubble: rec("addEndBubble"),
      showDamaged: rec("showDamaged"), keepSessionHash: rec("keepSessionHash"),
    },
    later: {
      handlers: () => ({}),
      composer: () => ({ decideVisit: rec("composer.decideVisit") }),
      focusPrompt: rec("focusPrompt"),
      sessionActions: () => ({ leaveGoneSession: rec("leaveGoneSession"), stoppingId: () => page.stopping }),
      ownerClaim: () => ({ showPending: rec("ownerClaim.showPending") }),
    },
  };
  return { page, store, historyEl, emptyEl, liveTurn, sync: createSessionSync(deps) };
}

const count = (page, name) => page.names().filter((n) => n === name).length;

test("select shows Loading… and forgets the last session before its read lands; the same session keeps Verify", async () => {
  const pending = deferred();
  const { page, sync, store, historyEl, emptyEl } = fakePage({ read: () => pending.promise });
  const opened = sync.select("s1");
  assert.equal(store.selected, "s1");
  assert.equal(historyEl.textContent, "Loading…");
  assert.ok(emptyEl.classList.contains("hidden"));
  assert.deepEqual(page.calls.find((c) => c[0] === "forgetSession"), ["forgetSession", { keepVerify: false }]);
  assert.deepEqual(page.calls.find((c) => c[0] === "setSessionHash"), ["setSessionHash", "s1"]);
  pending.resolve({ messages: [], last_event_seq: 4 });
  await opened;
  assert.deepEqual(page.calls.find((c) => c[0] === "openStream"), ["openStream", "s1", 4]);
  assert.equal(count(page, "contextChips.load"), 1);
  assert.equal(count(page, "contextChips.refresh"), 0);
  assert.deepEqual(page.calls.at(-1), ["focusPrompt", { open: false }]);

  page.read = async () => ({ messages: [] });
  await sync.select("s1");
  assert.deepEqual(page.calls.filter((c) => c[0] === "forgetSession").at(-1), ["forgetSession", { keepVerify: true }]);
});

// What the user opened of the running turn is kept (session_view.js
// leaveSession) while the session left is still the open one, before the reset.
test("select keeps the view of the session it leaves first, then forgets it", async () => {
  const { page, sync } = fakePage({ read: async () => ({ messages: [] }) });
  await sync.select("s1");
  await sync.select("s2");
  const names = page.calls.map((c) => c[0]);
  const second = names.lastIndexOf("leaveSession");
  assert.deepEqual(page.calls[second], ["leaveSession", "s1"], "the one it leaves");
  assert.ok(second < names.lastIndexOf("forgetSession"), "before the reset");
});

// The fold of the asking card is this tab's (stage_waiting.js): it follows the
// session, and the one of a session the page leaves has no page to come back to.
test("opening another session drops the fold kept for the one left; a reselect of the same keeps it", async () => {
  const map = new Map([["chi_asking_fold:s1", JSON.stringify({ key: "q:1", with: 1 })]]);
  const session = {
    getItem: (k) => map.get(k) ?? null,
    setItem: (k, v) => map.set(k, String(v)),
    removeItem: (k) => map.delete(k),
  };
  const before = Object.getOwnPropertyDescriptor(globalThis, "sessionStorage");
  Object.defineProperty(globalThis, "sessionStorage", { value: session, configurable: true, writable: true });
  try {
    const { sync } = fakePage({ read: async () => ({ messages: [] }) });
    await sync.select("s1");
    assert.ok(map.get("chi_asking_fold:s1"), "the same session again: the fold stays");
    await sync.select("s2");
    assert.ok(map.get("chi_asking_fold:s1") === undefined, "the session left: its fold goes");
    assert.ok(map.get("chi_asking_fold:s2") === undefined, "and the new one has none yet");
  } finally {
    if (before) Object.defineProperty(globalThis, "sessionStorage", before);
    else delete globalThis.sessionStorage;
  }
});

test("the first select (no session open before) removes no fold: no \"null\" key", async () => {
  const removed = [];
  const map = new Map([["null", "kept"]]);
  const session = {
    getItem: (k) => map.get(k) ?? null,
    setItem: (k, v) => map.set(k, String(v)),
    removeItem: (k) => { removed.push(k); map.delete(String(k)); },
  };
  const before = Object.getOwnPropertyDescriptor(globalThis, "sessionStorage");
  Object.defineProperty(globalThis, "sessionStorage", { value: session, configurable: true, writable: true });
  try {
    const { sync } = fakePage({ read: async () => ({ messages: [] }) });
    await sync.select("s1");
    assert.deepEqual(removed, [], "nothing removed on the first select");
    assert.equal(map.get("null"), "kept");
  } finally {
    if (before) Object.defineProperty(globalThis, "sessionStorage", before);
    else delete globalThis.sessionStorage;
  }
});

test("select gives the session a fresh re-read budget", async (t) => {
  t.mock.timers.enable({ apis: ["setTimeout"] });
  const { page, sync } = fakePage({ read: async () => { throw Object.assign(new Error("offline"), { status: 0 }); } });
  await sync.select("s1");
  for (let i = 1; i <= RESYNC_RETRIES; i += 1) {
    t.mock.timers.tick(i * STREAM_RETRY_MS);
    await settle();
  }
  assert.equal(count(page, "getSession"), RESYNC_RETRIES + 1);
  await sync.select("s1");
  assert.equal(sync.retryResync("s1"), true, "a new budget: the select's own retry is scheduled");
});

test("a bridge_up while a resync is in flight runs one tail resync, not one per event", async () => {
  const first = deferred();
  const { page, sync, store } = fakePage({ read: () => first.promise });
  store.update({ selected: "s1" });
  const running = sync.resync();
  sync.followSelectedSession({ id: "s1", status: "idle", bridge_up: true });
  sync.followSelectedSession({ id: "s1", status: "idle", bridge_up: true });
  assert.equal(count(page, "getSession"), 1);
  page.read = async () => ({ messages: [] });
  first.resolve({ messages: [] });
  await running;
  await settle();
  assert.equal(count(page, "getSession"), 2);
  assert.equal(count(page, "renderSessionView"), 2);
});

test("resync says whether it drew the session: true, or not when the read failed or another session opened", async () => {
  const { page, sync } = fakePage();
  await sync.select("s1");
  assert.equal(await sync.resync(), true);
  page.read = async () => { throw new Error("offline"); };
  assert.ok(!await sync.resync());
  const read = deferred();
  page.read = () => read.promise;
  const running = sync.resync();
  page.read = async () => ({ messages: [] });
  await sync.select("s2");
  read.resolve({ messages: [] });
  assert.ok(!await running);
});

test("a hub event with no bridge and nothing to re-read resyncs nothing", () => {
  const { page, sync, store } = fakePage();
  store.update({ selected: "s1" });
  sync.followSelectedSession({ id: "s1", status: "idle", bridge_up: false });
  assert.equal(count(page, "getSession"), 0);
  assert.equal(store.current.status, "idle");
});

// LOW2: a participant's read with no live view (no cursor, no stream) would
// be read again on every hub event while the worker is up: at most once per
// 10 s (session_sync.js UNLIVE_REREAD_MS), or at once when the hub's status or
// bridge changes.
const UNLIVE_REREAD_MS = 10_000;
test("a participant without a live view re-reads at most every 10 s, or when the status or the bridge changes", async () => {
  let clock = 1_000;
  const unlive = (liveRead, status = "idle") => async () => ({
    messages: [], live_read: liveRead, viewer: { kind: "participant", id: "p_0123abcd" }, session: { status, bridge_up: false },
  });
  const { page, sync, store } = fakePage({ read: unlive("no_audience"), now: () => clock });
  store.update({ selected: "s1" });
  await sync.resync();
  assert.equal(count(page, "getSession"), 1);
  // The worker is up (its bridge, which the read said it serves them no view of): one re-read.
  sync.followSelectedSession({ id: "s1", status: "idle", bridge_up: true });
  await settle();
  assert.equal(count(page, "getSession"), 2);
  for (let i = 0; i < 5; i += 1) sync.followSelectedSession({ id: "s1", status: "idle", bridge_up: true });
  await settle();
  assert.equal(count(page, "getSession"), 2, "the same hub state: no re-read within 10 s");
  clock += UNLIVE_REREAD_MS;
  sync.followSelectedSession({ id: "s1", status: "idle", bridge_up: true });
  await settle();
  assert.equal(count(page, "getSession"), 3, "10 s later: one");
  sync.followSelectedSession({ id: "s1", status: "running", bridge_up: true });
  await settle();
  assert.equal(count(page, "getSession"), 4, "the status changed: at once");
});

test("a participant whose session had no worker re-reads at once when one comes up, then as the owner does once live", async () => {
  let clock = 1_000;
  const { page, sync, store } = fakePage({
    read: async () => ({ messages: [], live_read: "none", viewer: { kind: "participant", id: "p_0123abcd" }, session: { status: "idle", bridge_up: false } }),
    now: () => clock,
  });
  store.update({ selected: "s1" });
  await sync.resync();
  sync.followSelectedSession({ id: "s1", status: "idle", bridge_up: true });
  await settle();
  assert.equal(count(page, "getSession"), 2, "the worker woke: at once");
  // Now live (an owner's read, or a participant's with their view): every bridge_up event re-reads as before.
  page.read = async () => ({ messages: [], live_read: "ok", viewer: { kind: "participant", id: "p_0123abcd" }, session: { status: "idle", bridge_up: true } });
  sync.followSelectedSession({ id: "s1", status: "idle", bridge_up: true });
  await settle();
  assert.equal(count(page, "getSession"), 2, "still the no-worker read's 10 s");
  clock += UNLIVE_REREAD_MS;
  sync.followSelectedSession({ id: "s1", status: "idle", bridge_up: true });
  await settle();
  assert.equal(count(page, "getSession"), 3);
  sync.followSelectedSession({ id: "s1", status: "idle", bridge_up: true });
  await settle();
  assert.equal(count(page, "getSession"), 4, "a live read: no throttle");
});

test("selecting a broken session reads nothing and shows its words, the page left as it was", async () => {
  const { page, sync, store } = fakePage();
  store.update({ selected: "s1", sessions: [{ id: "b1", damaged: "the words" }] });
  await sync.select("b1");
  assert.deepEqual(page.calls.find((c) => c[0] === "showDamaged"), ["showDamaged", "b1", "the words"]);
  assert.equal(store.selected, "s1");
  assert.equal(count(page, "getSession"), 0);
});

test("a broken session a hash change or back named: the URL goes back to the session still open (none: no hash)", async () => {
  const open = fakePage();
  open.store.update({ selected: "s1", sessions: [{ id: "b1", damaged: "the words" }] });
  await open.sync.select("b1");
  assert.deepEqual(open.page.names().filter((n) => n === "keepSessionHash" || n === "setSessionHash" || n === "showDamaged"),
    ["keepSessionHash", "showDamaged"]);
  assert.deepEqual(open.page.calls.find((c) => c[0] === "keepSessionHash"), ["keepSessionHash", "s1"]);

  const none = fakePage();
  none.store.update({ selected: null, sessions: [{ id: "b1", damaged: "the words" }] });
  await none.sync.select("b1");
  assert.deepEqual(none.page.calls.find((c) => c[0] === "setSessionHash"), ["setSessionHash", null]);
  assert.equal(none.store.selected, null);
});

test("a broken row a worker runs opens: the worker heals the file on its next save (a read's 404 still catches one that stays broken)", async () => {
  const { page, sync, store } = fakePage();
  store.update({ selected: "s1", sessions: [{ id: "b1", damaged: "the words", owner: "worker" }] });
  await sync.select("b1");
  assert.equal(count(page, "showDamaged"), 0);
  assert.equal(store.selected, "b1");
  assert.equal(count(page, "getSession"), 1);
});

test("a 404 for a session the list has as broken shows its words, not only \"not found\"", async () => {
  const { page, sync, store } = fakePage({ read: async () => { throw Object.assign(new Error("gone"), { status: 404 }); } });
  store.update({ selected: "b1", sessions: [{ id: "b1", damaged: "the words" }] });
  await sync.resync();
  assert.deepEqual(page.names().filter((n) => n === "leaveGoneSession" || n === "showDamaged"), ["leaveGoneSession", "showDamaged"]);
  assert.deepEqual(page.calls.find((c) => c[0] === "showDamaged"), ["showDamaged", "b1", "the words"]);
});

test("a 404 leaves the gone session", async () => {
  const { page, sync, store } = fakePage({ read: async () => { throw Object.assign(new Error("gone"), { status: 404 }); } });
  store.update({ selected: "s1" });
  await sync.resync();
  assert.deepEqual(page.calls.find((c) => c[0] === "leaveGoneSession"), ["leaveGoneSession", "s1", "not_found"]);
  assert.equal(count(page, "renderSessionView"), 0);
});

test("a failed re-read keeps the drawn history and retries, backing off, until the tries run out", async (t) => {
  t.mock.timers.enable({ apis: ["setTimeout"] });
  const { page, sync, store, historyEl } = fakePage();
  store.update({ selected: "s1" });
  await sync.resync();
  historyEl.textContent = "the conversation";
  page.read = async () => { throw Object.assign(new Error("offline"), { status: 0 }); };
  await sync.resync({ endText: "worker gone" });
  assert.equal(store.current.reach, "reconnecting");
  assert.equal(historyEl.textContent, "the conversation");
  for (let i = 1; i <= RESYNC_RETRIES; i += 1) {
    const before = count(page, "getSession");
    t.mock.timers.tick(i * STREAM_RETRY_MS - 1);
    await settle();
    assert.equal(count(page, "getSession"), before, `try ${i} waits ${i * STREAM_RETRY_MS} ms`);
    t.mock.timers.tick(1);
    await settle();
    assert.equal(count(page, "getSession"), before + 1);
  }
  assert.equal(store.current.reach, "offline");
  t.mock.timers.tick(60_000);
  await settle();
  assert.equal(count(page, "getSession"), RESYNC_RETRIES + 2);
  assert.equal(historyEl.textContent, "the conversation");
});

test("a first load that fails shows the error in the history", async (t) => {
  t.mock.timers.enable({ apis: ["setTimeout"] });
  const { sync, historyEl } = fakePage({ read: async () => { throw Object.assign(new Error("boom"), { status: 500 }); } });
  await sync.select("s1");
  assert.ok(historyEl.textContent.includes("Error: boom"));
});

test("a read that lands after another session opened is dropped", async () => {
  const pending = deferred();
  const { page, sync, store } = fakePage({ read: () => pending.promise });
  store.update({ selected: "s1" });
  const running = sync.resync();
  store.update({ selected: "s2" });
  pending.resolve({ messages: [], last_event_seq: 1 });
  await running;
  assert.equal(count(page, "renderSessionView"), 0);
  assert.equal(count(page, "openStream"), 0);
});

test("a read without a live bridge streams nothing and shows the gone worker's end line again", async () => {
  const { page, sync, store } = fakePage({ read: async () => ({ messages: [] }) });
  store.update({ selected: "s1" });
  await sync.resync({ endText: "the worker left" });
  assert.equal(count(page, "openStream"), 0);
  assert.deepEqual(page.calls.find((c) => c[0] === "addEndBubble"), ["addEndBubble", "the worker left"]);
  assert.equal(sync.hasStream(), false);
});

test("hasStream is a stream object (also while it connects), streamLive its delivering", () => {
  const { page, sync, store } = fakePage();
  store.update({ selected: "s1" });
  sync.startStream("s1", 0);
  assert.equal(sync.hasStream(), true);
  assert.equal(sync.streamLive(), false);
  page.streams[0].live = true;
  page.streams[0].opened = true;
  assert.equal(sync.streamLive(), true);
});

test("followWokenWorker streams from the render's cursor once, from 0 as a guess without one", () => {
  const { page, sync, store } = fakePage();
  store.update({ selected: "s1" });
  sync.followWokenWorker();
  assert.deepEqual(page.calls.find((c) => c[0] === "openStream"), ["openStream", "s1", 0]);
  assert.equal(store.current.streamFromGuess, true);
  page.streams[0].live = true;
  sync.followWokenWorker();
  assert.equal(count(page, "openStream"), 1);
});

test("workerGone of a stream that had opened resyncs at once; one that never opened waits a moment", async (t) => {
  t.mock.timers.enable({ apis: ["setTimeout"] });
  const { page, sync, store } = fakePage();
  store.update({ selected: "s1" });
  sync.startStream("s1", 3);
  page.streams[0].eventReceived = true; // no cursor to retry from: the re-read
  page.streams[0].opts.onStreamClosed();
  assert.equal(sync.hasStream(), false);
  assert.equal(count(page, "getSession"), 1);
  await settle();
  assert.equal(count(page, "contextChips.refresh"), 1);

  sync.startStream("s1", 3);
  page.streams[1].opts.onStreamError();
  assert.equal(count(page, "getSession"), 1);
  assert.equal(count(page, "contextChips.refresh"), 1);
  t.mock.timers.tick(STREAM_RETRY_MS);
  assert.equal(count(page, "getSession"), 2);
  assert.equal(count(page, "contextChips.refresh"), 2);
  await settle();
});

test("a delayed reconnect does not refresh chips after switching sessions", async (t) => {
  t.mock.timers.enable({ apis: ["setTimeout"] });
  const { page, sync, store } = fakePage();
  store.update({ selected: "s1" });
  sync.startStream("s1", 3);
  page.streams[0].opts.onStreamError();
  store.update({ selected: "s2" });
  t.mock.timers.tick(STREAM_RETRY_MS);
  assert.equal(count(page, "contextChips.refresh"), 0);
  assert.equal(count(page, "getSession"), 0);
});

test("workerGone during a stopped turn ends it now; another session's is ignored", async () => {
  const { page, sync, store, liveTurn } = fakePage();
  store.update({ selected: "s1", current: { runningCommand: { command_id: "c1", line: "!make" } } });
  liveTurn.running = true;
  page.stopping = "s1";
  sync.workerGone("s1");
  const end = page.calls.find((c) => c[0] === "endTurnView");
  assert.equal(end[1], "gone");
  assert.deepEqual(end[3], { stopped: true });
  assert.equal(count(page, "setLiveStatus"), 0, "a stop's status is the stop's");
  assert.equal(store.current.bridgeUp, false);
  assert.equal(store.current.runningCommand, null, "a ! command goes with its worker");
  await settle();

  const before = page.calls.length;
  sync.workerGone("other");
  assert.equal(page.calls.length, before);
});

test("closeStream resets the stage and closes the stream once; again is a no-op but for the reset", () => {
  const { page, sync, store } = fakePage();
  store.update({ selected: "s1" });
  sync.startStream("s1", 0);
  sync.closeStream();
  sync.closeStream();
  assert.equal(count(page, "stream.close"), 1);
  assert.equal(count(page, "turnDom.reset"), 2);
  assert.equal(sync.hasStream(), false);
});

test("closeLive closes the stream but keeps the handle; restart drops it and resyncs", async () => {
  const { page, sync, store } = fakePage();
  store.update({ selected: "s1" });
  sync.startStream("s1", 0);
  sync.closeLive();
  assert.equal(count(page, "stream.close"), 1);
  assert.equal(sync.hasStream(), true);
  sync.restart();
  assert.equal(count(page, "stream.close"), 2);
  assert.equal(sync.hasStream(), false);
  assert.equal(count(page, "getSession"), 1);
  await settle();
});

test("a plain resync does not refresh the context chips", async () => {
  const { page, sync, store } = fakePage();
  store.update({ selected: "s1" });
  await sync.resync();
  assert.equal(count(page, "contextChips.refresh"), 0);
});

// The reader's place across a re-read (reader_place.js): taken as the read
// lands, before the reset, and handed to the render. A stream reset's resync is
// the same call.
test("a resync (a stream reset's) re-renders with the reader's place taken as its read lands", async () => {
  const { page, sync, store } = fakePage({ read: async () => ({ messages: [], last_event_seq: 2 }) });
  store.update({ selected: "s1" });
  page.place = { role: "answer", turnId: "t4", offset: -30 };
  await sync.resync();
  const names = page.names();
  assert.ok(names.indexOf("getSession") < names.indexOf("capturePlace"), "after the read");
  assert.ok(names.indexOf("capturePlace") < names.indexOf("liveTurn.forget"), "before the reset");
  assert.deepEqual(page.calls.find((c) => c[0] === "renderSessionView")[2], { kept: [], place: page.place });
  assert.equal(count(page, "getSession"), 1);
});

test("workerGone ending a turn takes the place before its end line scrolls, and its re-read keeps it", async () => {
  const { page, sync, store, liveTurn } = fakePage({ read: async () => ({ messages: [] }) });
  store.update({ selected: "s1" });
  liveTurn.running = true;
  page.stopping = "s1";
  const place = { role: "prompt", turnId: "t2", offset: 12 };
  page.place = place;
  sync.workerGone("s1");
  const names = page.names();
  assert.ok(names.indexOf("capturePlace") < names.indexOf("endTurnView"), "before the end line");
  // The end line scrolled: what the view would say now is the bottom.
  page.place = null;
  await settle();
  assert.ok(page.calls.find((c) => c[0] === "renderSessionView")[2].place === place);
});

test("a failed re-read's retry keeps the place it was handed", async (t) => {
  t.mock.timers.enable({ apis: ["setTimeout"] });
  const { page, sync, store } = fakePage({ read: async () => { throw Object.assign(new Error("offline"), { status: 0 }); } });
  store.update({ selected: "s1" });
  const place = { role: "drawn", turnId: "t1", offset: 0 };
  await sync.resync({ place });
  page.read = async () => ({ messages: [] });
  t.mock.timers.tick(STREAM_RETRY_MS);
  await settle();
  assert.ok(page.calls.find((c) => c[0] === "renderSessionView")[2].place === place);
});

// A stream that had opened and dropped (a network blip, a phone back from
// sleep) reconnects from the last event it handled: no re-read, the page as
// it is (P2). A cursor another worker can't replay gets a reset frame, whose
// handler re-reads (stream_handlers.js).
function dropped(page, { cursor = "9-e1", events = false } = {}) {
  const handle = page.streams.at(-1);
  Object.assign(handle, { opened: true, eventReceived: events, lastEventId: cursor });
  handle.opts.onStreamClosed();
  return handle;
}

test("an opened stream's drop reconnects from its last event id: no re-read, the worker kept", () => {
  const { page, sync, store } = fakePage();
  store.update({ selected: "s1", current: { bridgeUp: true, owner: "worker" } });
  sync.startStream("s1", "4-e1");
  dropped(page, { cursor: "9-e1", events: true });
  assert.deepEqual(page.calls.filter((c) => c[0] === "openStream").at(-1), ["openStream", "s1", "9-e1"]);
  assert.equal(count(page, "getSession"), 0);
  assert.equal(store.current.bridgeUp, true);
  assert.equal(store.current.owner, "worker");
  assert.equal(store.current.streamSeq, "9-e1");
  assert.equal(count(page, "liveTurn.forget"), 0, "the turn on view stays");
  assert.equal(count(page, "contextChips.refresh"), 0);
  // While it connects the stream isn't live: the stage says reconnecting.
  assert.equal(sync.hasStream(), true);
  assert.equal(sync.streamLive(), false);
  page.streams.at(-1).opened = true;
  assert.equal(sync.streamLive(), true);
});

test("a quiet stream that opened and dropped retries too (it used to wait STREAM_RETRY_MS)", () => {
  const { page, sync, store } = fakePage();
  store.update({ selected: "s1" });
  sync.startStream("s1", "4-e1");
  dropped(page, { cursor: "4-e1", events: false });
  assert.equal(count(page, "openStream"), 2);
  assert.equal(count(page, "getSession"), 0);
});

test("a retry refused before it opened (no worker, a stale secret, no network) re-reads at once", async () => {
  const { page, sync, store } = fakePage();
  store.update({ selected: "s1" });
  sync.startStream("s1", "4-e1");
  dropped(page, { events: true });
  page.streams.at(-1).opts.onStreamError();
  assert.equal(count(page, "getSession"), 1);
  assert.equal(store.current.bridgeUp, false);
  await settle();
});

test("a retry that drops again with nothing in between gives up: the re-read, after STREAM_RETRY_MS", async (t) => {
  t.mock.timers.enable({ apis: ["setTimeout"] });
  const { page, sync, store } = fakePage();
  store.update({ selected: "s1" });
  sync.startStream("s1", "4-e1");
  dropped(page, { events: true });
  dropped(page, { events: false });
  assert.equal(count(page, "openStream"), 2, "no second retry");
  assert.equal(count(page, "getSession"), 0);
  t.mock.timers.tick(STREAM_RETRY_MS);
  assert.equal(count(page, "getSession"), 1);
  await settle();
});

// session_sync.js STREAM_HELD_MS: 10 s.
test("a retry that handled an event, or stayed open 10 s, earns the next drop a retry", () => {
  let clock = 1_000;
  const { page, sync, store } = fakePage({ now: () => clock });
  store.update({ selected: "s1" });
  sync.startStream("s1", "4-e1");
  dropped(page, { events: true });
  dropped(page, { cursor: "12-e1", events: true });
  assert.deepEqual(page.calls.filter((c) => c[0] === "openStream").at(-1), ["openStream", "s1", "12-e1"]);
  clock += 10_000;
  dropped(page, { cursor: "12-e1", events: false });
  assert.equal(count(page, "openStream"), 4);
  assert.equal(count(page, "getSession"), 0);
});

test("a participant's dropped stream reconnects from their audience's cursor, as the owner's does", async () => {
  const { page, sync, store } = fakePage({ viewerKind: "participant" });
  store.update({ selected: "s1" });
  sync.startStream("s1", "4-e1");
  dropped(page, { cursor: "6-e1", events: true });
  assert.equal(count(page, "openStream"), 2);
  assert.deepEqual(page.calls.filter((c) => c[0] === "openStream").at(-1), ["openStream", "s1", "6-e1"]);
  assert.equal(count(page, "getSession"), 0);
  await settle();
});

test("a drop with no cursor (an older server's plain seq) re-reads as before", async () => {
  const { page, sync, store } = fakePage();
  store.update({ selected: "s1" });
  sync.startStream("s1", 4);
  dropped(page, { cursor: null, events: true });
  assert.equal(count(page, "openStream"), 1);
  assert.equal(count(page, "getSession"), 1);
  await settle();
});

test("a drop seen after another session opened does nothing", () => {
  const { page, sync, store } = fakePage();
  store.update({ selected: "s1" });
  sync.startStream("s1", "4-e1");
  store.update({ selected: "s2" });
  dropped(page, { events: true });
  assert.equal(count(page, "openStream"), 1);
  assert.equal(count(page, "getSession"), 0);
});

test("streamLive reads an older cached handle's live when it has no opened", () => {
  const { page, sync, store } = fakePage();
  store.update({ selected: "s1" });
  sync.startStream("s1", 0);
  delete page.streams[0].opened;
  page.streams[0].live = true;
  assert.equal(sync.streamLive(), true);
});

test("a retry's give-up during a running turn waits without ending the turn", async (t) => {
  t.mock.timers.enable({ apis: ["setTimeout"] });
  const { page, sync, store, liveTurn } = fakePage();
  store.update({ selected: "s1" });
  liveTurn.running = true;
  sync.startStream("s1", "4-e1");
  dropped(page, { events: true });
  dropped(page, { events: false });
  assert.equal(count(page, "endTurnView"), 0, "the turn still runs as far as the page knows");
  assert.equal(count(page, "setLiveStatus"), 0);
  t.mock.timers.tick(STREAM_RETRY_MS);
  assert.equal(count(page, "getSession"), 1);
  await settle();
});

test("a first connect is live before it opens: a slow one says no \"reconnecting…\"", () => {
  const { page, sync, store } = fakePage();
  store.update({ selected: "s1" });
  sync.startStream("s1", "4-e1");
  page.streams[0].live = true; // data.js: live from the start, opened once the response comes
  assert.equal(page.streams[0].opened, false);
  assert.equal(sync.streamLive(), true);
});

test("three retries in a row with no re-read: the fourth drop re-reads, and a re-read starts the count over", async () => {
  const { page, sync, store } = fakePage({ read: async () => ({ messages: [], last_event_id: "20-e1", last_event_seq: 20 }) });
  store.update({ selected: "s1" });
  sync.startStream("s1", "4-e1");
  for (let i = 0; i < 3; i += 1) dropped(page, { events: true });
  assert.equal(count(page, "openStream"), 4);
  assert.equal(count(page, "getSession"), 0);
  dropped(page, { events: true });
  assert.equal(count(page, "getSession"), 1);
  await settle();
  assert.equal(count(page, "openStream"), 5, "the re-read's stream");
  dropped(page, { events: true });
  assert.equal(count(page, "openStream"), 6, "a retry again");
  assert.equal(count(page, "getSession"), 1);
});

// C4: a view panel's row (its words, its rev) is read again when a worker comes or goes (the hub's bridge_up
// flips), and when the stream opens on a worker a turn or command just woke; not on every hub event.
test("…/context is read again when bridge_up flips and when a woken worker's stream opens, not on each hub event", async () => {
  const { page, sync, store } = fakePage();
  store.update({ selected: "s1" });
  sync.followSelectedSession({ id: "s1", status: "idle", bridge_up: false });
  sync.followSelectedSession({ id: "s1", status: "idle", bridge_up: false });
  assert.equal(count(page, "contextChips.refresh"), 0, "the first sight and a repeat: no read");
  sync.followSelectedSession({ id: "s1", status: "idle", bridge_up: true });
  assert.equal(count(page, "contextChips.refresh"), 1, "the worker came up");
  await settle();
  sync.followSelectedSession({ id: "s1", status: "running", bridge_up: true });
  assert.equal(count(page, "contextChips.refresh"), 1, "a status change alone: no read");
  sync.followSelectedSession({ id: "s1", status: "idle", bridge_up: false });
  assert.equal(count(page, "contextChips.refresh"), 2, "the worker went");
  await settle();

  sync.closeStream();
  const before = count(page, "contextChips.refresh");
  sync.followWokenWorker();
  assert.ok(count(page, "openStream") > 0);
  assert.equal(count(page, "contextChips.refresh"), before + 1);
});
