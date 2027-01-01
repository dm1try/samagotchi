// Whether the user is at this page, for chi web (POST /api/push/presence):
// one clock of the last touch, one "in front", one 30 s tick, and the beacon
// a leaving page sends. chi web pushes nothing while a page is in front
// (docs/internals/web-push.md, Presence), and tells a page that looks what
// happened while the owner was away (While you were away, there):
// away_wiring.js makes it with +view+ for that, notifications.js without
// when the page has no such list.
//
// The browser parts come in as deps so the specs drive it without a DOM.

import { randomTabId } from "./notify.js";

// Presence: a page in front reports this often (chi web counts a report
// 45 s), and is in front only if touched this recently (a tab left focused
// on a screen nobody watches stops quieting the phone).
export const PRESENCE_PATH = "/api/push/presence";
export const PRESENCE_EVERY_MS = 30 * 1000;
export const TOUCH_FRESH_MS = 2 * 60 * 1000;

// How a presence report goes: a beacon when the page is leaving (it
// outlives the page; same origin, so the cookie goes), else the api's
// fetch. Errors swallowed: a lost report only means a push or a quiet one.
// @return (body, leaving) => the api's Promise, or undefined (a beacon, an
//   api that threw)
export function presenceSender({ nav, api, BlobApi = globalThis.Blob }) {
  return (body, leaving) => {
    if (leaving && typeof nav?.sendBeacon === "function" && typeof BlobApi === "function") {
      try {
        if (nav.sendBeacon(PRESENCE_PATH, new BlobApi([JSON.stringify(body)], { type: "application/json" }))) return;
      } catch (_) {}
    }
    try {
      const answer = api("POST", PRESENCE_PATH, body);
      answer?.catch?.(() => {});
      return answer;
    } catch (_) {}
  };
}

// @param doc, win the page's document and window (visibility, focus, listeners)
// @param send (body, leaving) => a Promise or undefined (presenceSender's)
// @param every (fn, ms) => void, a repeating timer (the tick)
// @param now () => ms (the touch)
// @param pageId this page load's id in its reports
// @param view () => {session, draft}: the session on view (null: none) and
//   whether it has unsent text; with it a report also says whether the page
//   is looked at and how long ago it was touched, and is answered
// @param onAnswer (Promise, body) => void: each answer, not a leaving page's
// @param asking () => boolean: a page only looked at reports on the tick too
// @return {inFront() => boolean, touchedAgo() => ms or null, ask(), touch(), slowOpen(slow)}
//   slowOpen(slow): report now, with a slow open's numbers (slow_open.js);
//   ask(): report now; touch(): the page knows of a touch (a line sent), said now
export function createPagePresence({
  doc = globalThis.document,
  win = globalThis.window,
  send,
  every = (fn, ms) => setInterval(fn, ms),
  now = () => Date.now(),
  pageId = randomTabId(),
  view = null,
  onAnswer = () => {},
  asking = () => false,
}) {
  // The user is looking at this tab: visible and focused (a window behind
  // the terminal is visible but not focused).
  function inFront() {
    return doc.visibilityState === "visible" && doc.hasFocus();
  }

  // Loading the page counts as a touch for the pushes; what the owner really
  // did last is realTouch (null: nothing yet), all that counts as being back.
  let touchedAt = now();
  let realTouch = null;
  let reportedFront = null;
  const atPage = () => inFront() && now() - touchedAt < TOUCH_FRESH_MS;
  const touchedAgo = () => (realTouch === null ? null : Math.max(0, now() - realTouch));
  function report(front = atPage(), leaving = false, more = {}) {
    reportedFront = front;
    const body = { page: pageId, front, ...(view ? { look: !leaving && inFront(), touched_ms: touchedAgo(), ...view() } : {}), ...more };
    const answer = send(body, leaving);
    if (view && !leaving && answer) onAnswer(answer, body);
  }
  // The first touch that brings the page to the front (after being idle,
  // or behind), or the first since it loaded, says so at once; the tick has
  // the rest. Idle by the clock: a machine that slept ran no tick.
  function touched() {
    const at = now();
    const news = reportedFront !== true || (view && (realTouch === null || at - touchedAt >= TOUCH_FRESH_MS));
    touchedAt = realTouch = at;
    if (news && atPage()) report(true);
  }
  function touch() {
    touchedAt = realTouch = now();
    report();
  }
  // Every 30 s while in front, and once more when it no longer is (no
  // touch for 2 min).
  every(() => { if (reportedFront || atPage() || (asking() && inFront())) report(); }, PRESENCE_EVERY_MS);
  doc.addEventListener("visibilitychange", () => (doc.visibilityState === "visible" ? report() : report(false, true)));
  win.addEventListener("focus", () => report());
  win.addEventListener("blur", () => report(false));
  win.addEventListener("pagehide", () => report(false, true));
  for (const type of ["pointerdown", "keydown", "touchstart", "wheel"]) doc.addEventListener(type, touched, { capture: true, passive: true });
  if (atPage()) report(true);

  return { inFront, touchedAgo, ask: () => report(), touch, slowOpen: (slow) => report(undefined, false, { slow_open: slow }) };
}
