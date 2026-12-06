// The reader's place in the history across a full re-render (a resync: the
// stream dropped, a reset, a restart): the turn element nearest the
// viewport's top and how far below the history's top it sat. A reader at the
// bottom has no place (the re-render follows the end, as before).
//
// A place is {turnId, role, offset}: role "prompt" (data-turn-id), "answer"
// (data-answer-turn) or "drawn" (a drawn turn's top-level piece, data-drawn),
// offset in px from the history's top. No index: the turn's first rendered
// element of that role is the anchor, measured and found again the same way.
// An element that isn't rendered (getClientRects() empty: a fold, a stack's
// hidden version) is never an anchor; a restore whose anchor is hidden or gone
// takes the turn's next rendered element, else the bottom.
//
// keepPlace() restores now and keeps restoring for a settle window (each
// frame, until SETTLE_MS or the reader's first wheel, touch, key or pointer):
// what lands after the render (lazy pictures, the stage's moves, a follow on a
// clamped scrollTop) doesn't move the reader. One window per history: the next
// keepPlace or stopKeeping ends it.

import { shouldFollowScroll } from "./scroll.js";

export const SETTLE_MS = 1500;
const ROLES = [["prompt", "data-turn-id"], ["answer", "data-answer-turn"], ["drawn", "data-drawn"]];
const ANY = ROLES.map(([, attr]) => `[${attr}]`).join(", ");
const STOP_ON = ["wheel", "touchstart", "touchmove", "keydown", "pointerdown"];
const windows = new WeakMap();

const rendered = (el) => el.getClientRects().length > 0;
const quoted = (value) => `"${String(value).replace(/["\\]/g, "\\$&")}"`;
const topOf = (historyEl) => historyEl.getBoundingClientRect().top;

function keyOf(el) {
  for (const [role, attr] of ROLES) {
    const turnId = el.getAttribute(attr);
    if (turnId) return { role, turnId };
  }
  return null;
}

const attrOf = (role) => ROLES.find(([r]) => r === role)?.[1];
const ofRole = (historyEl, turnId, role) => [...historyEl.querySelectorAll(`[${attrOf(role)}=${quoted(turnId)}]`)];
const ofTurn = (historyEl, turnId) => [...historyEl.querySelectorAll(ROLES.map(([, attr]) => `[${attr}=${quoted(turnId)}]`).join(", "))];

// The place's element: the turn's first rendered one of its role, else the
// turn's first rendered one after a hidden one of that role (else any).
function anchorOf(historyEl, { turnId, role }) {
  const same = ofRole(historyEl, turnId, role);
  const shown = same.find(rendered);
  if (shown) return shown;
  const all = ofTurn(historyEl, turnId);
  const after = same.length ? all.slice(all.indexOf(same[0]) + 1) : [];
  return after.find(rendered) || all.find(rendered) || null;
}

// @return the place, or null: at the bottom, or nothing keyed in view
export function capturePlace(historyEl) {
  if (!historyEl || shouldFollowScroll(historyEl)) return null;
  const top = topOf(historyEl);
  for (const el of historyEl.querySelectorAll(ANY)) {
    if (!rendered(el) || el.getBoundingClientRect().bottom <= top) continue;
    const key = keyOf(el);
    const anchor = anchorOf(historyEl, key) || el;
    return { ...key, offset: anchor.getBoundingClientRect().top - top };
  }
  return null;
}

// Puts the place's anchor back at its offset; none found: the bottom.
// @return whether the anchor was found
export function restorePlace(historyEl, place) {
  if (!historyEl || !place) return false;
  const anchor = anchorOf(historyEl, place);
  if (!anchor) {
    historyEl.scrollTop = historyEl.scrollHeight;
    return false;
  }
  moveTo(historyEl, anchor, place.offset);
  return true;
}

function moveTo(historyEl, anchor, offset) {
  const drift = anchor.getBoundingClientRect().top - topOf(historyEl) - offset;
  if (Math.abs(drift) >= 1) historyEl.scrollTop += drift;
}

export function stopKeeping(historyEl) {
  windows.get(historyEl)?.();
}

// Restores +place+ now, then each frame for +ms+, until the reader moves.
// raf and now are seams for the spec.
export function keepPlace(historyEl, place, { ms = SETTLE_MS, raf = (fn) => requestAnimationFrame(fn), now = () => performance.now() } = {}) {
  stopKeeping(historyEl);
  if (!historyEl || !place) return;
  if (!restorePlace(historyEl, place)) return;
  const doc = historyEl.ownerDocument;
  const start = now();
  let anchor = null;
  let done = false;
  const stop = () => {
    if (done) return;
    done = true;
    STOP_ON.forEach((type) => doc.removeEventListener(type, stop, true));
    if (windows.get(historyEl) === stop) windows.delete(historyEl);
  };
  STOP_ON.forEach((type) => doc.addEventListener(type, stop, { capture: true, passive: true }));
  windows.set(historyEl, stop);
  const tick = () => {
    if (done) return;
    if (now() - start >= ms) return stop();
    if (!anchor?.isConnected || !rendered(anchor)) anchor = anchorOf(historyEl, place);
    if (anchor) moveTo(historyEl, anchor, place.offset);
    raf(tick);
  };
  raf(tick);
}
