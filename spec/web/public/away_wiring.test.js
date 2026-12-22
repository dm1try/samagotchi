import "./dom_shim.js";
import test from "node:test";
import assert from "node:assert/strict";
import { awayPlace } from "../../../lib/samagotchi/web/public/away_place.js";
import { EVENT_ASK_MS, wireAway } from "../../../lib/samagotchi/web/public/away_wiring.js";

const settle = () => new Promise((resolve) => setImmediate(resolve));
const box = (top, bottom, extra = {}) => ({ clientTop: 1, clientHeight: bottom - top, offsetHeight: bottom - top, hidden: false,
  getBoundingClientRect: () => ({ top, bottom }), ...extra });

test("the room in a session: what is over the message box and what floats over it, less 160 px of conversation", () => {
  const tall = (height) => ({ getBoundingClientRect: () => ({ height }) });
  const history = (reserve, height) => ({ ...tall(height), clientHeight: Math.round(height), style: { getPropertyValue: () => reserve } });
  const place = (reserve, away, height = 600) => awayPlace({ el: { ...tall(away), offsetHeight: Math.round(away) }, centerEl: box(0, 700), historyEl: history(reserve, height), dockEl: box(600, 684), inSession: true });
  assert.deepEqual(place("84px", 0), { free: 324, most: 440, line: 404 });
  assert.deepEqual(place("84px", 100), { free: 424, most: 540, line: 504 }, "what the list takes now is its own");
  assert.deepEqual(place("384px", 0), { free: 24, most: 184, line: 104 }, "an open question: the one line leaves 80 px");
  assert.deepEqual(place("468px", 0), { free: -60, most: 100, line: 20 }, "a tall approval");
  assert.deepEqual(place("361px", 267, 553.609375), place("361px", 267.390625, 553.21875), "by exact heights: rounded ones would make another list each frame");
});

test("the room on the start page: from the box's top to 12 px over the message box, or over a notice", () => {
  const place = (notice) => awayPlace({ el: {}, centerEl: box(100, 700), dockEl: box(500, 700), noticeEl: notice, inSession: false });
  assert.deepEqual(place(box(0, 0, { hidden: true })), { free: 387, most: 387, line: 387 });
  assert.deepEqual(place(box(460, 480)), { free: 347, most: 347, line: 347 });
  assert.equal(awayPlace({ centerEl: box(0, 0), inSession: false }), null, "All sessions covers it");
});

const row = (id, group = "finished", over = {}) => ({ id, group, name: id, state: "finished", text: null, age_s: 60, dir: "/shop", project: "shop", url: `/x#/s/${id}`, ...over });
const list = (...rows) => ({ since_s: 7200, fixed: true, opened: 0, more: 0, rows,
  counts: { need: rows.filter((r) => r.group === "need").length, finished: rows.filter((r) => r.group === "finished").length } });

// The page's parts and a chi web that answers with +web.list+.
async function wired({ web = { list: null }, scope = {}, sessions = [], atEnd = () => true, following = null } = {}) {
  document.body.innerHTML = `<section id="center"><div id="stage"><div id="away" hidden></div><div id="history"></div><div id="notice" hidden></div></div>
    <div id="dock"><textarea id="prompt"></textarea></div></section>`;
  const $ = (selector) => document.querySelector(selector);
  for (const [id, height] of [["#center", 800], ["#history", 700]]) Object.defineProperty($(id), "clientHeight", { value: height, configurable: true });
  $("#history").getBoundingClientRect = () => ({ top: 0, bottom: 700, height: 700 });
  document.body.classList.add("has-session");
  if (following !== null) $("#history").dataset.following = following;
  const listeners = {};
  const doc = { body: document.body, visibilityState: "visible", hasFocus: () => true, addEventListener: (type, fn) => { listeners[type] = fn; } };
  const beacons = [];
  const win = { navigator: { sendBeacon: (path, blob) => { beacons.push([path, blob]); return true; } }, addEventListener: () => {}, location: { assign: (url) => log.push(["assign", url]) }, ResizeObserver: class { observe() {} } };
  const log = [];
  const timers = [];
  const store = { selected: "open", sessions };
  const answer = (method, path, body) => { log.push([path, body]); return Promise.resolve("list" in web ? { away: web.list } : {}); };
  const drafts = new Map();
  const select = async (id) => { log.push(["select", id]); store.selected = id; await web.drawn; };
  const away = wireAway({ $, store, scope, doc, win, select, api: answer, drafts: { text: (id) => drafts.get(id) || "", has: (id) => drafts.has(id) }, draftKey: () => store.selected ?? "",
    atEnd, every: (fn) => timers.push({ fn, tick: true }), later: (fn, ms) => timers.push({ fn, ms }) });
  await settle();
  const hide = () => { doc.visibilityState = "hidden"; listeners.visibilitychange(); };
  return { hide, beacons, away, log, web, store, drafts, timers, $, press: () => listeners.pointerdown({ pointerType: "touch" }), rows: () => [...document.querySelectorAll(".aw-row")].map((r) => r.dataset.id) };
}

test("a load asks, untouched, and the list is drawn; the message box's first key folds it", async () => {
  const p = await wired({ web: { list: list(row("a")) } });
  const [path, body] = p.log[0];
  assert.deepEqual([path, body.look, body.touched_ms, body.session, body.draft], ["/api/push/presence", true, null, "open", false]);
  assert.deepEqual(p.rows(), ["a"]);
  p.$("#prompt").dispatchEvent(new window.Event("input"));
  assert.equal(p.$("#away").className, "aw-line");
});

test("a list that comes while a loaded conversation still eases to its end is a list; scrolled up it is one line", async () => {
  const p = await wired({ web: { list: list(row("a")) }, atEnd: () => false, following: "" });
  assert.equal(p.$("#away").className, "away");
  const up = await wired({ web: { list: list(row("a")) }, atEnd: () => false });
  assert.equal(up.$("#away").className, "aw-line");
});

test("a page that is hidden or closed says so by a beacon, which outlives it", async () => {
  const p = await wired();
  p.log.length = 0;
  p.hide();
  assert.deepEqual([p.log, p.beacons.length, p.beacons[0]?.[0]], [[], 1, "/api/push/presence"]);
  const body = JSON.parse(await p.beacons[0][1].text());
  assert.deepEqual([body.front, body.look], [false, false]);
});

test("nobody touches the page: it asks on while a list shows, and once there is none no more", async (t) => {
  t.mock.timers.enable({ apis: ["Date"], now: 1_000_000_000_000 });
  const p = await wired({ web: { list: list(row("a")) } });
  const tick = async () => { p.timers.filter((one) => one.tick).forEach((one) => one.fn()); await settle(); };
  t.mock.timers.setTime(1_000_000_000_000 + 3 * 60_000);
  await tick(); // says it is no longer at the page
  p.log.length = 0;
  p.web.list = null;
  await tick();
  assert.deepEqual(p.log.map(([path, body]) => [path, body.front, body.look]), [["/api/push/presence", false, true]]);
  await tick(); // null after a list is asked about once more
  p.log.length = 0;
  await tick();
  assert.deepEqual(p.log, []);
});

test("Close by the keyboard gives the focus to the message box", async () => {
  const p = await wired({ web: { list: list(row("a")) } });
  p.$("#away .aw-x").focus();
  p.$("#away .aw-x").click();
  assert.equal(document.activeElement.id, "prompt");
});

test("an older chi web: no list, no ask to open one, no more asks", async () => {
  const p = await wired({ web: {} });
  p.away.select("a");
  p.away.snapshot();
  assert.equal(p.log.length, 1);
  assert.equal(p.$("#away").hidden, true);
});

test("a card's tap is an open, the one on view is none; a line sent is one, and says at once its text is gone", async () => {
  const p = await wired({ web: { list: list(row("a")) } });
  p.log.length = 0;
  p.away.select("open");
  assert.deepEqual(p.log, []);
  p.away.select("a");
  assert.deepEqual(p.log, [["/api/away", { open: "a" }]]);
  await settle();
  p.log.length = 0;
  p.away.sent("open");
  assert.deepEqual(p.log.map(([path, body]) => [path, body.open ?? body.draft, body.touched_ms]), [["/api/away", "open", undefined], ["/api/push/presence", false, 0]]);
});

test("a listed session's event asks a second later, when it stands otherwise; others ask nothing", async () => {
  const p = await wired({ web: { list: list(row("n", "need")) } });
  p.log.length = 0;
  p.away.session({ id: "z", status: "idle" });
  assert.equal(p.timers.filter((t) => !t.tick).length, 0);
  p.away.session({ id: "n", status: "idle", pending_question: null });
  p.away.session({ id: "n", status: "running" });
  const asks = p.timers.filter((t) => !t.tick);
  assert.deepEqual(asks.map((t) => t.ms), [EVENT_ASK_MS]);
  asks[0].fn();
  assert.equal(p.log.length, 1);
  p.away.session({ id: "n", status: "running", title: "renamed" });
  assert.equal(p.timers.filter((t) => !t.tick).length, 1);
});

test("the stream back after a drop asks again while a list shows", async () => {
  const p = await wired({ web: { list: list(row("a")) } });
  p.away.snapshot();
  assert.equal(p.log.length, 2);
});

test("on a project's page another project's session, unknown to the page, says its folder and is loaded in its own", async () => {
  const p = await wired({ scope: { projectDir: "/shop" }, sessions: [{ id: "known" }],
    web: { list: list(row("x", "finished", { dir: "/labels", project: "labels" }), row("a"), row("known", "finished", { dir: "/labels" })) } });
  assert.deepEqual([...document.querySelectorAll(".aw-row .tx")].map((t) => t.textContent.trim().split(" · ").length), [2, 1, 1]);
  document.querySelector('[data-id="x"]').click();
  assert.deepEqual(p.log.at(-1), ["assign", "/x#/s/x"]);
});

// The history's drawing: two answers, the last one's top at +top+ px on the screen.
// +after+: what follows them.
function answers(historyEl, top, after = "") {
  historyEl.innerHTML = `<div data-answer-turn="t1">Old.</div><div data-answer-turn="t2">New.</div><div data-answer-turn="t2">More.</div>${after}`;
  Object.defineProperty(historyEl, "scrollHeight", { value: 5000, configurable: true });
  let scrolled = 0;
  const rect = (y) => ({ top: y - scrolled, bottom: y - scrolled + 50 });
  Object.defineProperty(historyEl, "scrollTop", { get: () => scrolled, set: (v) => { scrolled = v; }, configurable: true });
    [...historyEl.children].forEach((el, i) => { el.getBoundingClientRect = () => rect([0, top, top + 50, top + 100][i]); el.getClientRects = () => [rect(0)]; });
  return () => scrolled;
}

test("a finished one opens at the start of its last answer; on view already, without a load; any other at the end", async () => {
  const p = await wired({ web: { list: list(row("a"), row("open"), row("n", "need")) } });
  const scrolled = answers(p.$("#history"), 900);
  p.log.length = 0;
  document.querySelector('[data-id="open"]').click();
  await settle();
  assert.deepEqual([scrolled(), p.log.filter(([name]) => name === "select")], [892, []]);
  document.dispatchEvent(new window.Event("pointerdown")); // the next tap lets go of the place kept
  p.$("#history").scrollTop = 0;
  p.$("#away .op").click();
  document.querySelector('[data-id="n"]').click();
  await settle();
  assert.equal(scrolled(), 0);
  p.$("#away .op").click();
  document.querySelector('[data-id="a"]').click();
  await settle();
  assert.deepEqual([scrolled(), p.log.filter(([name]) => name === "select").map(([, id]) => id)], [892, ["n", "a"]]);
});

test("a failed or stopped one opens at the end, where it says so; so does an answer that a later turn follows", async () => {
  const p = await wired({ web: { list: list(row("f", "finished", { state: "failed" }), row("open", "finished", { state: "failed" }), row("a")) } });
  for (const [id, after] of [["f", ""], ["open", ""], ["a", '<div class="bubble user" data-turn-id="t3">Next.</div>']]) {
    if (id === "open") p.store.selected = "open";
    const scrolled = answers(p.$("#history"), 900, after);
    p.$("#away .op")?.click();
    document.querySelector(`[data-id="${id}"]`).click();
    await settle();
    assert.equal(scrolled(), 5000, id);
    // A fold row or a copy button that lands a moment later: still the end.
    Object.defineProperty(p.$("#history"), "scrollHeight", { value: 6000, configurable: true });
    await new Promise((resolve) => requestAnimationFrame(resolve));
    assert.equal(scrolled(), 6000, id);
    document.dispatchEvent(new window.Event("pointerdown"));
  }
});

test("the answer is looked for once the session is drawn, and only while it is the one on view", async () => {
  const p = await wired({ web: { list: list(row("a")) } });
  let draw;
  p.web.drawn = new Promise((resolve) => { draw = resolve; });
  const scrolled = answers(p.$("#history"), 900);
  document.querySelector('[data-id="a"]').click();
  await settle();
  assert.equal(scrolled(), 0, "still the conversation before");
  p.store.selected = "b";
  draw();
  await settle();
  assert.equal(scrolled(), 0, "another one was opened meanwhile");
});
