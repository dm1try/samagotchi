import test from "node:test";
import assert from "node:assert/strict";
import {
  PRESENCE_EVERY_MS, TOUCH_FRESH_MS, createPagePresence, presenceSender,
} from "../../../lib/samagotchi/web/public/page_presence.js";

// A fake page: a document whose visibility and focus the test sets, a
// window, what the page reported, its 30 s tick and its clock.
function fakePage({ front = false, clock = { ms: 1_000_000 } } = {}) {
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
  createPagePresence({
    doc, win, now: () => clock.ms, pageId: "page-1",
    send: (body, leaving) => reports.push(leaving ? { ...body, leaving } : body),
    every: (fn, ms) => ticks.push({ fn, ms }),
  });
  const tick = () => ticks.forEach((t) => t.fn());
  return { doc, win, fire, reports, ticks, tick, clock };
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

test("presenceSender: a beacon (JSON) when leaving, else the api; errors swallowed", async () => {
  const sent = [];
  const nav = { sendBeacon: (url, blob) => { sent.push(["beacon", url, blob.type]); return true; } };
  const api = (method, path, body) => { sent.push([method, path, body]); return Promise.reject(new Error("offline")); };
  const send = presenceSender({ nav, api });
  send({ page: "p", front: false }, true);
  send({ page: "p", front: true }, false);
  assert.deepEqual(sent, [["beacon", "/api/push/presence", "application/json"], ["POST", "/api/push/presence", { page: "p", front: true }]]);

  // A beacon refused (or none) goes through the api; a throwing api is swallowed.
  const fallback = [];
  presenceSender({ nav: { sendBeacon: () => false }, api: (m, path) => { fallback.push(path); } })({ page: "p", front: false }, true);
  presenceSender({ nav: {}, api: (m, path) => { fallback.push(path); } })({ page: "p", front: false }, true);
  presenceSender({ nav: {}, api: () => { throw new Error("x"); } })({ page: "p", front: false }, true);
  assert.deepEqual(fallback, ["/api/push/presence", "/api/push/presence"]);
  await new Promise((r) => setImmediate(r));
});
