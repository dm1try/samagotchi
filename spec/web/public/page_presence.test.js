import test from "node:test";
import assert from "node:assert/strict";
import {
  PRESENCE_EVERY_MS, TOUCH_FRESH_MS, createPagePresence, presenceSender,
} from "../../../lib/samagotchi/web/public/page_presence.js";

// A fake page: a document whose visibility and focus the test sets, a
// window, what the page reported, its 30 s tick and its clock.
// +view+, +onAnswer+, +asking+: the away list's (a page without one sends none of its fields).
function fakePage({ front = false, clock = { ms: 1_000_000 }, ...away } = {}) {
  const listeners = {};
  const on = (target) => (type, fn) => { (listeners[`${target}:${type}`] ||= []).push(fn); };
  const fire = (key) => (listeners[key] || []).forEach((fn) => fn());
  const doc = {
    visibilityState: front ? "visible" : "hidden",
    focused: front,
    hasFocus() { return this.focused; },
    addEventListener: on("doc"),
  };
  const win = { addEventListener: on("win") };
  const reports = [];
  const ticks = [];
  const presence = createPagePresence({
    doc, win, now: () => clock.ms, pageId: "page-1",
    send: (body, leaving) => { reports.push(leaving ? { ...body, leaving } : body); return `answer ${reports.length}`; },
    every: (fn, ms) => ticks.push({ fn, ms }),
    ...away,
  });
  const tick = () => ticks.forEach((t) => t.fn());
  return { doc, win, fire, reports, ticks, tick, clock, presence };
}

// ── Presence (POST /api/push/presence: chi web pushes nothing while a page is in front) ──
test("presence: a page loaded in front says so; one behind says nothing until it comes to the front", () => {
  const front = fakePage({ front: true });
  assert.deepEqual(front.reports, [{ page: "page-1", front: true }]);
  const behind = fakePage();
  assert.deepEqual(behind.reports, []);
  behind.doc.visibilityState = "visible";
  behind.doc.focused = true;
  behind.fire("win:focus");
  assert.deepEqual(behind.reports, [{ page: "page-1", front: true }]);
});

test("presence: visible without focus is not front; blur says behind, hiding and pagehide beacon it", () => {
  const p = fakePage({ front: true });
  p.reports.length = 0;
  p.doc.focused = false;
  p.fire("win:blur");
  p.doc.visibilityState = "hidden";
  p.fire("doc:visibilitychange");
  p.fire("win:pagehide");
  assert.deepEqual(p.reports, [{ page: "page-1", front: false }, { page: "page-1", front: false, leaving: true },
    { page: "page-1", front: false, leaving: true }]);
  p.doc.visibilityState = "visible";
  p.fire("doc:visibilitychange");
  assert.deepEqual(p.reports.at(-1), { page: "page-1", front: false }, "visible, not yet focused");
});

test("presence: the 30 s tick reports only while front, and once more when 2 min pass untouched", () => {
  const p = fakePage({ front: true });
  assert.deepEqual(p.ticks.map((t) => t.ms), [PRESENCE_EVERY_MS]);
  p.reports.length = 0;
  p.clock.ms += PRESENCE_EVERY_MS;
  p.tick();
  assert.deepEqual(p.reports, [{ page: "page-1", front: true }]);
  p.clock.ms = 1_000_000 + TOUCH_FRESH_MS;
  p.tick();
  p.tick();
  assert.deepEqual(p.reports, [{ page: "page-1", front: true }, { page: "page-1", front: false }], "untouched: once, then quiet");

  // The first touch after being idle says front at once; the next ones wait for the tick.
  for (const type of ["doc:pointerdown", "doc:keydown", "doc:touchstart"]) p.fire(type);
  assert.deepEqual(p.reports.slice(2), [{ page: "page-1", front: true }]);
});

test("presence: a page behind never ticks a report", () => {
  const p = fakePage();
  p.fire("doc:pointerdown");
  p.tick();
  p.tick();
  assert.deepEqual(p.reports, []);
});

test("a turn of the wheel is a touch: a page read by scrolling stays in front", () => {
  const p = fakePage({ front: true });
  p.clock.ms += TOUCH_FRESH_MS - 1000;
  p.fire("doc:wheel");
  p.reports.length = 0;
  p.clock.ms += 5000;
  p.tick();
  assert.deepEqual(p.reports, [{ page: "page-1", front: true }]);
});

// ── What the away list needs (docs/internals/web-push.md, While you were away) ──
const HOUR = 60 * 60 * 1000;
const away = (over = {}) => {
  const answers = [];
  const page = fakePage({ front: true, view: () => ({ session: "s1", draft: true }), onAnswer: (answer, body) => answers.push([answer, body.look]), ...over });
  return { ...page, answers };
};

test("a load is a look, not a touch; the first touch says so at once, with the session on view", () => {
  const p = away();
  assert.deepEqual(p.reports, [{ page: "page-1", front: true, look: true, touched_ms: null, session: "s1", draft: true }]);
  p.clock.ms += 5000;
  p.fire("doc:pointerdown");
  p.fire("doc:touchstart");
  p.fire("doc:keydown");
  assert.deepEqual(p.reports.slice(1), [{ page: "page-1", front: true, look: true, touched_ms: 0, session: "s1", draft: true }]);
  p.clock.ms += 20_000;
  p.tick();
  assert.equal(p.reports.at(-1).touched_ms, 20_000, "how long ago, for a device whose clock is wrong");
});

test("a page focused again after a break looks, and its first touch is said at once, also when it never seemed to leave", () => {
  const p = away();
  p.fire("doc:pointerdown");
  p.clock.ms += 2 * HOUR;
  p.reports.length = 0;
  p.fire("win:focus");
  p.fire("doc:keydown");
  assert.deepEqual(p.reports.map((r) => [r.front, r.look, r.touched_ms]), [[false, true, 2 * HOUR], [true, true, 0]]);

  // The machine slept with the page in front: no focus event, the timer not run yet.
  p.clock.ms += 2 * HOUR;
  p.reports.length = 0;
  p.fire("doc:keydown");
  p.fire("doc:keydown");
  assert.deepEqual(p.reports.map((r) => r.touched_ms), [0]);
});

test("each report's answer is handed on, but a leaving page's; behind is no look", () => {
  const p = away();
  p.doc.focused = false;
  p.fire("win:blur");
  p.doc.visibilityState = "hidden";
  p.fire("doc:visibilitychange");
  assert.deepEqual(p.answers, [["answer 1", true], ["answer 2", false]]);
  assert.equal(p.reports.at(-1).look, false);
  assert.equal(p.reports.at(-1).leaving, true);
});

test("a page that still asks (a list shows, an ask failed) ticks while it is looked at, untouched too, and can ask now", () => {
  let asking = true;
  const p = away({ asking: () => asking });
  p.clock.ms += 10 * TOUCH_FRESH_MS;
  p.tick();
  p.reports.length = 0;
  p.tick();
  assert.deepEqual(p.reports.map((r) => [r.front, r.look]), [[false, true]]);
  asking = false;
  p.tick();
  assert.equal(p.reports.length, 1);
  p.presence.ask();
  assert.equal(p.reports.length, 2);
  asking = true;
  p.doc.focused = false;
  p.tick();
  assert.equal(p.reports.length, 2, "not looked at");
});

test("presence says how long ago the page was touched", () => {
  const p = away();
  assert.equal(p.presence.touchedAgo(), null);
  p.fire("doc:pointerdown");
  p.clock.ms += 700;
  assert.equal(p.presence.touchedAgo(), 700);
  p.presence.touch(); // a line sent: said at once, as a touch of now
  assert.equal(p.reports.at(-1).touched_ms, 0);
});

test("presenceSender: a beacon (JSON) when leaving, else the api; errors swallowed", async () => {
  const sent = [];
  const nav = { sendBeacon: (url, blob) => { sent.push(["beacon", url, blob.type]); return true; } };
  const api = (method, path, body) => { sent.push([method, path, body]); return Promise.reject(new Error("offline")); };
  const send = presenceSender({ nav, api });
  send({ page: "p", front: false }, true);
  send({ page: "p", front: true }, false);
  assert.deepEqual(sent, [["beacon", "/api/push/presence", "application/json"], ["POST", "/api/push/presence", { page: "p", front: true }]]);

  // The api's answer comes back; a beacon has none.
  const answering = presenceSender({ nav, api: async () => ({ away: null }) });
  assert.equal(answering({ page: "p", front: false }, true), undefined);
  assert.deepEqual(await answering({ page: "p", front: true }, false), { away: null });

  // A beacon refused (or none) goes through the api; a throwing api is swallowed.
  const fallback = [];
  presenceSender({ nav: { sendBeacon: () => false }, api: (m, path) => { fallback.push(path); } })({ page: "p", front: false }, true);
  presenceSender({ nav: {}, api: (m, path) => { fallback.push(path); } })({ page: "p", front: false }, true);
  presenceSender({ nav: {}, api: () => { throw new Error("x"); } })({ page: "p", front: false }, true);
  assert.deepEqual(fallback, ["/api/push/presence", "/api/push/presence"]);
  await new Promise((r) => setImmediate(r));
});

test("a slow open goes with a report of its own, once", () => {
  const p = fakePage({ front: true });
  p.reports.length = 0;
  p.presence.slowOpen({ id: "s1", ms: 1500 });
  p.presence.ask();
  assert.deepEqual(p.reports, [{ page: "page-1", front: true, slow_open: { id: "s1", ms: 1500 } }, { page: "page-1", front: true }]);
});
