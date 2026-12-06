// The reader's place in the history across a full re-render (a resync: the
// stream dropped, a reset, a restart): the turn element nearest the
// viewport's top and how far below the history's top it sat. A reader at the
// bottom has no place (the re-render follows the end, as before).
//
// A place is {turnId, role, offset, index, count, at}: role "prompt"
// (data-turn-id), "answer" (data-answer-turn) or "drawn" (a drawn turn's
// top-level piece, data-drawn), offset in px from the history's top of the
// turn's first rendered element of that role. +index+ (null: none) is the
// element's own place among the turn's +count+ rendered drawn pieces, +at+ its
// offset: a reader deep in a long turn stays on their piece when something
// above them in the turn changes height. The restore takes that piece when the
// turn has the same count of them, else the first element of the role.
// An element that isn't rendered (getClientRects() empty: a fold, a stack's
// hidden version) is never an anchor; a restore whose anchor is hidden or gone
// takes the turn's next rendered element, else the bottom.
//
// keepPlace() restores now and keeps restoring for a settle window (each
// frame, until SETTLE_MS, the reader's first wheel, touch, key or pointer, or
// a scroll the content didn't make: a scrollbar drag, find-in-page): what
// lands after the render (lazy pictures, the stage's moves, a follow on a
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

const drawnOf = (historyEl, turnId) => ofRole(historyEl, turnId, "drawn").filter(rendered);

// The turn's first rendered element of +role+, else the turn's first rendered
// one after a hidden one of that role (else any).
function firstOf(historyEl, { turnId, role }) {
  const same = ofRole(historyEl, turnId, role);
  const shown = same.find(rendered);
  if (shown) return shown;
  const all = ofTurn(historyEl, turnId);
  const after = same.length ? all.slice(all.indexOf(same[0]) + 1) : [];
  return after.find(rendered) || all.find(rendered) || null;
}

// The place's element and the offset it goes to: its own drawn piece when the
// turn has as many as when it was taken, else the role's first element.
// @return {{el, offset}} or null
function anchorOf(historyEl, place) {
  if (place.index != null) {
    const drawn = drawnOf(historyEl, place.turnId);
    if (drawn.length === place.count) return { el: drawn[place.index], offset: place.at };
  }
  const el = firstOf(historyEl, place);
  return el ? { el, offset: place.offset } : null;
}

// @return the place, or null: at the bottom, or nothing keyed in view
export function capturePlace(historyEl) {
  if (!historyEl || shouldFollowScroll(historyEl)) return null;
  const top = topOf(historyEl);
  for (const el of historyEl.querySelectorAll(ANY)) {
    if (!rendered(el) || el.getBoundingClientRect().bottom <= top) continue;
    const key = keyOf(el);
    const first = firstOf(historyEl, key) || el;
    const drawn = drawnOf(historyEl, key.turnId);
    const index = drawn.indexOf(el);
    const own = index >= 0 ? { index, count: drawn.length, at: el.getBoundingClientRect().top - top } : { index: null };
    return { ...key, offset: first.getBoundingClientRect().top - top, ...own };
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
  moveTo(historyEl, anchor);
  return true;
}

const driftOf = (historyEl, { el, offset }) => el.getBoundingClientRect().top - topOf(historyEl) - offset;
function moveTo(historyEl, anchor) {
  const drift = driftOf(historyEl, anchor);
  if (Math.abs(drift) >= 1) historyEl.scrollTop += drift;
}

// The history scrolled since the last tick (+seen+) and the content didn't
// move under it: the anchor moved by just the scroll. The reader's own scroll
// (no pointer event for a scrollbar drag or find-in-page). Not a follow to the
// end (an ease, or a clamped scrollTop at the bottom): the window undoes those.
function readerScrolled(historyEl, anchor, seen) {
  const moved = historyEl.scrollTop - seen;
  if (Math.abs(moved) < 1 || "following" in historyEl.dataset) return false;
  if (historyEl.scrollTop >= historyEl.scrollHeight - historyEl.clientHeight - 1) return false;
  return Math.abs(driftOf(historyEl, anchor) + moved) < 2;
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
  let seen = historyEl.scrollTop;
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
    if (!anchor?.el.isConnected || !rendered(anchor.el)) anchor = anchorOf(historyEl, place);
    if (anchor && readerScrolled(historyEl, anchor, seen)) return stop();
    if (anchor) moveTo(historyEl, anchor);
    seen = historyEl.scrollTop;
    raf(tick);
  };
  raf(tick);
}
