import "./dom_shim.js";
import test from "node:test";
import assert from "node:assert/strict";
import { createAwayView } from "../../../lib/samagotchi/web/public/away_view.js";

const MIN = 60;
const row = (id, group = "finished", over = {}) => ({ id, group, name: `Session ${id}`, parent: null, project: "shop", dir: "/shop", url: `/?dir=/shop#/s/${id}`,
  state: { need: "waiting", running: "running" }[group] || "finished", kind: null, text: `Text ${id}.`, age_s: 25 * MIN, draft: false, wrote: null, ...over });
const list = (rows, over = {}) => ({ since_s: 110 * MIN, fixed: false, opened: 0, more: 0, rows,
  counts: { need: rows.filter((r) => r.group === "need").length, finished: rows.filter((r) => r.group === "finished").length }, ...over });
const fixed = (rows, over = {}) => list(rows, { fixed: true, ...over });

// The view over a box whose heights the test sets: a row takes 30 px, the head 40.
function page({ room = { free: 400, most: 560 }, selected = "open", atEnd = true, drafts = {}, foreign = {} } = {}) {
  const el = document.createElement("div");
  el.hidden = true;
  document.body.append(el);
  const heights = () => (el.classList.contains("away") ? 40 + 30 * el.querySelectorAll(".aw-row").length : el.classList.contains("aw-line") ? 38 : 0);
  Object.defineProperty(el, "scrollHeight", { get: heights });
  Object.defineProperty(el, "offsetHeight", { get: heights });
  const state = { room, selected, atEnd, drafts, clock: 1_000_000_000_000, touched: 0, held: false };
  const log = [];
  let waiting = null;
  const view = createAwayView({
    el, historyEl: { scrollTop: 0, clientHeight: 0, dataset: {}, getBoundingClientRect: () => ({ top: 0 }) },
    press: { after: (fn) => { if (state.held) waiting = fn; else fn(); } },
    asks: { open: (id, { touch }) => log.push(touch ? `open ${id}` : `open ${id}, no touch`), close: () => log.push("close") },
    place: () => state.room, selected: () => state.selected, atEnd: () => state.atEnd,
    draft: (id) => ({ text: state.drafts[id] || "", here: id in state.drafts }),
    project: (r) => foreign[r.id] ?? null,
    go: (r, here) => log.push(`go ${r.id}${here ? ", here" : ""}`), leave: (r) => log.push(`leave ${r.url}`),
    toBox: () => log.push("to the box"), touchedAgo: () => state.touched, now: () => state.clock,
  });
  const button = (text) => [...el.querySelectorAll("button")].find((b) => b.textContent.trim().startsWith(text));
  return { el, view, state, log, button, tap: (text) => button(text).click(),
    release() { state.held = false; const fn = waiting; waiting = null; fn?.(); },
    // What the owner sees: "list: a, b" with the rows' ids, the line's words, or "".
    get shows() {
      if (el.hidden) return "";
      if (el.classList.contains("away")) return `list: ${[...el.querySelectorAll(".aw-row")].map((r) => r.dataset.id).join(", ")}`;
      return el.querySelector(".op").textContent.replace(/\s+/g, " ").trim();
    } };
}
const four = () => [row("n", "need"), row("m", "middle", { wrote: { text: "Skip it.", age_s: 109 * MIN } }), row("a"), row("r", "running")];

test("the list as in the mock-up: the head, the groups in order, a row's name, words and age", () => {
  const p = page();
  p.view.take(list(four()));
  assert.equal(p.shows, "list: n, m, a, r");
  assert.equal(p.el.querySelector(".aw-head").textContent.replace(/\s+/g, " "), "While you were away1 h 50 minClose");
  assert.deepEqual([...p.el.querySelectorAll(".aw-g")].map((g) => g.textContent), ["Needs you", "You were in the middle of", "Finished", "Still running"]);
  const middle = p.el.querySelector('[data-id="m"]');
  assert.deepEqual([".nm", ".tx", ".age", ".l2"].map((s) => middle.querySelector(s).textContent.trim()),
    ["Session m", "You wrote: Skip it.", "1h", "Finished: Text m."]);
});

test("one line at once: something opened already, working since the return, scrolled up, no room; else the list", () => {
  const line = "While you were away: 1 needs you·1 finished";
  const opened = page();
  opened.view.take(list(four(), { opened: 1 }));
  assert.equal(opened.shows, line);

  const typed = page();
  typed.view.worked();
  typed.state.clock += 1000;
  typed.view.take(list(four()));
  assert.equal(typed.shows, line);

  const before = page();
  before.view.worked();
  before.state.clock += 110 * MIN * 1000;
  before.view.take(list(four()));
  assert.equal(before.shows, "list: n, m, a, r", "typed before the break");

  const up = page({ atEnd: false });
  up.view.take(list(four()));
  assert.equal(up.shows, line);

  const short = page({ room: { free: 120, most: 280 } });
  short.view.take(list(four()));
  assert.equal(short.shows, line);
  short.tap("While you were away");
  assert.equal(short.shows, "list: n, m, a, r", "a tap opens it whatever the reason was");
});

test("two rows need less room than three", () => {
  const p = page({ room: { free: 120, most: 280 } });
  p.view.take(list([row("a"), row("b")]));
  assert.equal(p.shows, "list: a, b");
});

test("typing folds it, and it stays folded; the line opens it again", () => {
  const p = page();
  p.view.take(fixed(four()));
  p.view.worked();
  assert.equal(p.shows, "While you were away: 1 needs you·1 finished");
  p.view.take(fixed(four()));
  assert.equal(p.el.classList.contains("aw-line"), true);
  p.tap("While you were away");
  assert.equal(p.shows, "list: n, m, a, r");
});

test("a line that would leave the conversation too little is hidden until there is room", () => {
  const p = page({ room: { free: -60, most: 100, line: 20 } });
  p.view.take(list(four()));
  assert.equal(p.shows, "");
  p.state.room = { free: -20, most: 140, line: 60 };
  p.view.redraw();
  assert.equal(p.shows, "While you were away: 1 needs you·1 finished", "it needs less room than the list");
  p.state.room = { free: 400, most: 560, line: 480 };
  p.view.redraw();
  assert.equal(p.shows, "While you were away: 1 needs you·1 finished", "the line, not the list under a keyboard just gone");
});

test("an open list that loses its room (a running answer grows) is the line, or nothing, until the room is back; then as it was", () => {
  const p = page();
  p.view.take(fixed(four()));
  p.state.room = { free: -300, most: -140, line: -220 };
  p.view.redraw();
  assert.equal(p.shows, "");
  p.view.take(fixed([row("late"), ...four()]));
  p.state.room = { free: 60, most: 220, line: 140 };
  p.view.redraw();
  assert.equal(p.shows, "While you were away: 1 needs you·2 finished");
  p.state.room = { free: 400, most: 560, line: 480 };
  p.view.redraw();
  assert.equal(p.shows, "list: n, m, a, r");
  p.state.room = { free: 60, most: 220, line: 140 };
  p.view.redraw();
  p.view.worked();
  p.state.room = { free: 400, most: 560, line: 480 };
  p.view.redraw();
  assert.equal(p.shows, "While you were away: 1 needs you·2 finished", "typing folds it meanwhile too");
});

test("under All sessions or a page it waits, and is decided when it can be seen", () => {
  const p = page({ room: null });
  p.view.take(list(four()));
  assert.equal(p.shows, "");
  p.state.room = { free: 400, most: 560 };
  p.view.redraw();
  assert.equal(p.shows, "list: n, m, a, r");
});

test("nothing is drawn between press and release", () => {
  const p = page();
  p.view.take(list([row("a"), row("b")]));
  p.state.held = true;
  p.view.take(fixed([row("b")]));
  assert.equal(p.shows, "list: a, b");
  p.release();
  assert.equal(p.shows, "list: b");
});

test("after the first touch no row comes: a late one is there at the next unfolding", () => {
  const p = page();
  p.view.take(list([row("a"), row("r", "running")]));
  p.view.take(fixed([row("late"), row("a"), row("r", "running", { state: "finished" })]));
  assert.equal(p.shows, "list: a, r");
  assert.equal(p.el.querySelector('[data-id="r"] .tx').textContent.trim(), "Finished: Text r.");
  p.view.worked();
  assert.equal(p.shows, "While you were away: 2 finished");
  p.tap("While you were away");
  assert.equal(p.shows, "list: late, a, r");
});

test("a list only looked at follows chi web; a page behind isn't told it is gone", () => {
  const p = page();
  p.view.take(list([row("a")]), { look: true });
  p.view.take(list([row("b"), row("a")]), { look: true });
  assert.equal(p.shows, "list: b, a");
  p.view.take(null, { look: false });
  assert.equal(p.shows, "list: b, a");
  p.view.take(null, { look: true });
  assert.equal(p.shows, "");
});

test("three finished ones, the rest behind +N more; over the limit they are only counted", () => {
  const p = page();
  p.view.take(fixed([1, 2, 3, 4, 5].map((n) => row(String(n))), { more: 2 }));
  assert.equal(p.shows, "list: 1, 2, 3");
  assert.equal(p.button("+").textContent, "+4 more");
  p.view.take(fixed([2, 3, 4, 5].map((n) => row(String(n))), { more: 2 }));
  assert.equal(p.shows, "list: 2, 3", "one that left makes no other come");
  p.tap("+");
  assert.equal(p.shows, "list: 2, 3, 4, 5");
  assert.equal(p.el.querySelector(".aw-over").textContent, "and 2 more");
});

test("the second tap of a double one on +N more opens nothing that just came under it", () => {
  const p = page();
  p.view.take(fixed([1, 2, 3, 4, 5].map((n) => row(String(n)))));
  p.tap("+");
  p.state.clock += 200;
  p.tap("Session 4");
  assert.deepEqual([p.log, p.shows], [[], "list: 1, 2, 3, 4, 5"]);
  p.state.clock += 200;
  p.tap("Session 4");
  assert.deepEqual(p.log, ["open 4", "go 4"]);
});

test("a tap on a row opens its session: the row leaves, the list is one line", () => {
  const p = page();
  p.view.take(fixed(four()));
  p.tap("Session a");
  assert.deepEqual(p.log, ["open a", "go a"]);
  assert.equal(p.shows, "While you were away: 1 needs you");
});

test("the row of the session on view is a tap to its answer, not a load", () => {
  const p = page({ selected: "a" });
  p.view.take(fixed(four()));
  p.tap("Session a");
  assert.deepEqual(p.log, ["open a", "go a, here"]);
});

test("a question's row stays when its session is opened, and goes when it is answered", () => {
  const p = page();
  p.view.take(fixed([row("n", "need")]));
  p.view.opened("n");
  assert.equal(p.shows, "While you were away: 1 needs you");
  p.view.take(fixed([row("n", "need")], { opened: 1 }), { own: true });
  p.state.selected = "n";
  p.view.take(null, { look: true });
  assert.equal(p.shows, "", "answered: the line goes, nothing was seen");
});

test("the last one opened here: all seen, until the next open or Close", () => {
  const p = page();
  p.view.take(fixed([row("a"), row("r", "running")]));
  p.view.opened("a");
  assert.equal(p.shows, "While you were away: all seen", "a running one alone keeps no line");
  p.view.take(null, { own: true });
  p.view.take(null, { look: true });
  assert.equal(p.shows, "While you were away: all seen");
  assert.equal(p.button("While"), undefined, "nothing to open");
  p.view.opened("z", { touch: false });
  assert.equal(p.shows, "");
  assert.deepEqual(p.log, ["open a", "open z, no touch"]);
});

test("the last one opened on another device: the line goes quietly", () => {
  const p = page();
  p.view.take(fixed([row("a")]));
  p.view.take(null, { look: true });
  assert.equal(p.shows, "");
});

test("only in the middle of: the first open or send ends it without a word", () => {
  const p = page();
  p.view.take(fixed([row("m", "middle")]));
  p.view.opened("z");
  assert.equal(p.shows, "");
});

test("a send into another session folds it and leaves the other rows", () => {
  const p = page();
  p.view.take(fixed(four()));
  p.view.opened("open");
  assert.equal(p.shows, "While you were away: 1 needs you·1 finished");
});

test("Close ends it everywhere; on all seen there is nothing left to end", () => {
  const p = page();
  p.view.take(fixed([row("a")]));
  p.tap("Close");
  assert.deepEqual([p.shows, p.log], ["", ["close"]]);
  p.view.take(null, { own: true });
  assert.equal(p.shows, "");

  const seen = page();
  seen.view.take(fixed([row("a")]));
  seen.view.opened("a");
  seen.tap("Close");
  assert.deepEqual([seen.shows, seen.log], ["", ["open a"]]);
});

test("chi web busy for a moment: the list comes back as it was, folded too; a new break starts open", () => {
  const p = page();
  p.view.take(fixed(four()));
  p.view.worked();
  p.view.take(null, { look: true });
  assert.equal(p.shows, "");
  p.state.clock += 30_000;
  p.view.take(fixed(four(), { since_s: 110 * MIN + 30 }));
  assert.equal(p.shows, "While you were away: 1 needs you·1 finished");
  p.state.clock += 3 * 3600 * 1000;
  p.view.take(list(four(), { since_s: 3 * 3600 }));
  assert.equal(p.shows, "list: n, m, a, r");
});

test("unsent text: this browser's own, another device's, and none once it is gone here", () => {
  const rows = () => [row("m", "middle", { draft: true, wrote: { text: "Skip it.", age_s: 60 } }), row("a")];
  const second = (p) => p.el.querySelector(".l2").textContent.trim();
  const p = page({ drafts: { m: "And a note" } });
  p.view.take(list(rows()));
  assert.equal(second(p), "Not sent yet: And a note");
  delete p.state.drafts.m;
  p.view.redraw();
  assert.equal(second(p), "Finished: Text m.");
  const other = page();
  other.view.take(list(rows()));
  assert.equal(second(other), "Not sent yet: on another device");
});

test("another project's session says its folder and opens in its own page; a delegate has its parent's name", () => {
  const p = page({ foreign: { x: "labels" } });
  p.view.take(list([row("x"), row("d", "need", { parent: "Release notes" })]));
  assert.equal(p.el.querySelector('[data-id="x"] .tx').textContent.trim(), "labels · Text x.");
  assert.deepEqual([...p.el.querySelectorAll('[data-id="x"] bdi')].map((b) => b.textContent), ["Session x", "labels", "Text x."],
    "a name or text written right to left turns nothing around it");
  assert.ok(p.button("Release notes"));
  p.tap("Session x");
  assert.deepEqual(p.log, ["leave /?dir=/shop#/s/x"]);
});

test("the focus: a tap leaves it where it is; the keyboard's stays in the list", () => {
  const p = page();
  const box = document.createElement("textarea");
  document.body.append(box);
  p.view.take(fixed(four()));
  p.view.worked();
  box.focus();
  const press = new window.Event("mousedown", { bubbles: true, cancelable: true });
  p.button("While").dispatchEvent(press);
  assert.equal(press.defaultPrevented, true);
  p.button("While").click();
  assert.ok(document.activeElement === box);
  p.view.worked();
  p.button("While").focus();
  p.button("While").click();
  assert.equal(document.activeElement.dataset.id, "n", "the first row, not Close");
  p.button("Close").focus();
  p.button("Close").click();
  assert.deepEqual(p.log, ["to the box", "close"]);

  const more = page();
  more.view.take(fixed([1, 2, 3, 4, 5].map((n) => row(String(n)))));
  more.button("+").focus();
  more.button("+").click();
  assert.equal(document.activeElement.dataset.id, "4", "the first one that came");
  more.button("Close").click();
  assert.deepEqual(more.log, ["to the box", "close"]);
  const tapped = page();
  box.focus();
  tapped.view.take(fixed(four()));
  tapped.button("Close").click();
  assert.deepEqual(tapped.log, ["close"], "a tap's leaves it");
});
