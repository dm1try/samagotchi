// Whether the user is at this page, for chi web (POST /api/push/presence):
// one clock of the last touch, one "in front", one 30 s tick, and the beacon
// a leaving page sends. chi web pushes nothing while a page is in front
// (docs/internals/web-push.md, Presence). notifications.js makes it.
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
// @return (body, leaving) => void
export function presenceSender({ nav, api, BlobApi = globalThis.Blob }) {
  return (body, leaving) => {
    if (leaving && typeof nav?.sendBeacon === "function" && typeof BlobApi === "function") {
      try {
        if (nav.sendBeacon(PRESENCE_PATH, new BlobApi([JSON.stringify(body)], { type: "application/json" }))) return;
      } catch (_) {}
    }
    try { api("POST", PRESENCE_PATH, body)?.catch?.(() => {}); } catch (_) {}
  };
}

// @param doc, win the page's document and window (visibility, focus, listeners)
// @param send (body, leaving) => void (presenceSender's)
// @param every (fn, ms) => void, a repeating timer (the tick)
// @param now () => ms (the touch)
// @param pageId this page load's id in its reports
// @return {inFront() => boolean}
export function createPagePresence({
  doc = globalThis.document,
  win = globalThis.window,
  send,
  every = (fn, ms) => setInterval(fn, ms),
  now = () => Date.now(),
  pageId = randomTabId(),
}) {
  // The user is looking at this tab: visible and focused (a window behind
  // the terminal is visible but not focused).
  function inFront() {
    return doc.visibilityState === "visible" && doc.hasFocus();
  }

  // Loading the page counts as a touch.
  let touchedAt = now();
  let reportedFront = null;
  const atPage = () => inFront() && now() - touchedAt < TOUCH_FRESH_MS;
  function report(front = atPage(), leaving = false) {
    reportedFront = front;
    send({ page: pageId, front }, leaving);
  }
  // The first touch that brings the page to the front (after being idle,
  // or behind) says so at once; the tick has the rest.
  function touched() {
    touchedAt = now();
    if (reportedFront !== true && atPage()) report(true);
  }
  // Every 30 s while in front, and once more when it no longer is (no
  // touch for 2 min).
  every(() => { if (reportedFront || atPage()) report(); }, PRESENCE_EVERY_MS);
  doc.addEventListener("visibilitychange", () => (doc.visibilityState === "visible" ? report() : report(false, true)));
  win.addEventListener("focus", () => report());
  win.addEventListener("blur", () => report(false));
  win.addEventListener("pagehide", () => report(false, true));
  for (const type of ["pointerdown", "keydown", "touchstart"]) doc.addEventListener(type, touched, { capture: true, passive: true });
  if (atPage()) report(true);

  return { inFront };
}
