import "./dom_shim.js";
import test from "node:test";
import assert from "node:assert/strict";
import { capturePlace, keepPlace, restorePlace, stopKeeping } from "../../../lib/samagotchi/web/public/reader_place.js";

// A history with a layout of its own (happy-dom has none): rows stacked in
// order, +h+ px each, a hidden one 0 px with no client rects; the viewport
// 500 px high at 100 px from the page's top; scrollTop clamped as a browser's.
const VIEW = 500;
function history(rows) {
  const h = document.createElement("div");
  let top = 0;
  const total = () => [...h.children].reduce((sum, c) => sum + (c.hiddenRow ? 0 : c.rowH), 0);
  Object.defineProperties(h, {
    scrollTop: { get: () => top, set: (v) => { top = Math.max(0, Math.min(v, total() - VIEW)); }, configurable: true },
    scrollHeight: { get: total, configurable: true },
    clientHeight: { get: () => VIEW, configurable: true },
  });
  h.getBoundingClientRect = () => ({ top: 100, bottom: 100 + VIEW });
  fill(h, rows);
  return h;
}
// Replaces the rows (a re-render): [attrs, height, hidden].
function fill(h, rows) {
  h.replaceChildren(...rows.map(([attrs, height, hidden = false]) => {
    const el = document.createElement("div");
    for (const [k, v] of Object.entries(attrs)) el.setAttribute(k, v);
    el.rowH = height;
    el.hiddenRow = hidden;
    el.getClientRects = () => (el.hiddenRow ? [] : [{}]);
    el.getBoundingClientRect = () => {
      let y = 0;
      for (const c of h.children) {
        if (c === el) break;
        if (!c.hiddenRow) y += c.rowH;
      }
      const t = 100 + y - h.scrollTop;
      return { top: t, bottom: t + (el.hiddenRow ? 0 : el.rowH) };
    };
    return el;
  }));
}
// A turn: its prompt, its drawn block, its answer.
const turn = (id, { block = 300, hidden = false } = {}) => [
  [{ "data-turn-id": id, "data-drawn": id }, 60],
  [{ "data-drawn": id }, block, hidden],
  [{ "data-answer-turn": id, "data-drawn": id }, 200],
];
const turns = (n, opts = {}) => Array.from({ length: n }, (_, i) => turn(`t${i}`, opts[`t${i}`])).flat();
// Where an element sits under the viewport's top.
const offsetOf = (h, sel) => h.querySelector(sel).getBoundingClientRect().top - 100;

test("at the bottom there is no place; nor in a history with nothing keyed", () => {
  const h = history(turns(10));
  h.scrollTop = h.scrollHeight;
  assert.ok(capturePlace(h) === null);
  const plain = history([[{}, 2000]]);
  plain.scrollTop = 300;
  assert.ok(capturePlace(plain) === null);
});

test("mid-history the place is the keyed element at the viewport's top: turn, role, offset", () => {
  const h = history(turns(10));
  // t4: its prompt at 2240, its block at 2300, its answer at 2600.
  h.scrollTop = 2340; // inside t4's block: measured at the turn's first drawn piece, its prompt
  assert.deepEqual(capturePlace(h), { role: "drawn", turnId: "t4", offset: -100, index: 1, count: 3, at: -40 });
  h.scrollTop = 2650; // inside t4's answer
  assert.deepEqual(capturePlace(h), { role: "answer", turnId: "t4", offset: -50, index: 2, count: 3, at: -50 });
});

test("a restore puts the turn back at its offset after taller or shorter content above", () => {
  const h = history(turns(10));
  h.scrollTop = 560 * 5 + 20;
  const place = capturePlace(h);
  assert.deepEqual(place, { role: "prompt", turnId: "t5", offset: -20, index: 0, count: 3, at: -20 });
  fill(h, turns(10, { t1: { block: 900 } }));
  assert.equal(restorePlace(h, place), true);
  assert.equal(offsetOf(h, '[data-turn-id="t5"]'), -20);
  fill(h, turns(10, { t1: { block: 10 } }));
  restorePlace(h, place);
  assert.equal(offsetOf(h, '[data-turn-id="t5"]'), -20);
});

test("a hidden anchor gives way to the turn's next rendered element; a missing turn to the bottom", () => {
  const h = history(turns(10));
  h.scrollTop = 560 * 3 + 100;
  const place = capturePlace(h);
  assert.equal(place.role, "drawn");
  // The first drawn piece is the prompt (it carries data-drawn too): the anchor.
  assert.equal(place.turnId, "t3");
  fill(h, turns(10).filter((row) => row[0]["data-turn-id"] !== "t3"));
  // The prompt gone: the turn's block, its next rendered drawn piece.
  assert.equal(restorePlace(h, place), true);
  assert.equal(offsetOf(h, '[data-drawn="t3"]'), place.offset);

  // The prompt hidden (a fold): the turn's next rendered element, its block.
  const prompt = { role: "prompt", turnId: "t3", offset: 10 };
  fill(h, turns(10).map((row) => (row[0]["data-turn-id"] === "t3" ? [row[0], row[1], true] : row)));
  assert.equal(restorePlace(h, prompt), true);
  const hidden = h.querySelector('[data-turn-id="t3"]');
  assert.ok(hidden.getClientRects().length === 0);
  assert.equal(hidden.nextElementSibling.getBoundingClientRect().top - 100, 10);

  // A turn no longer there: the bottom.
  h.scrollTop = 0;
  assert.equal(restorePlace(h, { role: "prompt", turnId: "t99", offset: 0 }), false);
  assert.equal(h.scrollTop, h.scrollHeight - VIEW);
});

test("the settle window keeps the place each frame and stops at the reader's first input", () => {
  const h = history(turns(10));
  document.body.appendChild(h);
  h.scrollTop = 560 * 5 + 20;
  const place = capturePlace(h);
  const frames = [];
  let clock = 0;
  keepPlace(h, place, { raf: (fn) => frames.push(fn), now: () => clock });
  const frame = () => frames.shift()?.();
  // Something follows to the end (a clamped scrollTop read as "at the end").
  h.scrollTop = h.scrollHeight;
  frame();
  assert.equal(offsetOf(h, '[data-turn-id="t5"]'), -20);
  // Content lands above: the reader stays with the turn.
  fill(h, turns(10, { t0: { block: 800 } }));
  frame();
  assert.equal(offsetOf(h, '[data-turn-id="t5"]'), -20);
  // The reader scrolls: the window ends, nothing moves them back.
  document.dispatchEvent(new window.Event("wheel"));
  h.scrollTop = 100;
  frame();
  assert.equal(h.scrollTop, 100);
  assert.equal(frames.length, 0);
  h.remove();
});

test("the settle window ends after its time, and a new one or stopKeeping ends the last", () => {
  const h = history(turns(10));
  h.scrollTop = 560 * 5 + 20;
  const place = capturePlace(h);
  const frames = [];
  let clock = 0;
  keepPlace(h, place, { ms: 100, raf: (fn) => frames.push(fn), now: () => clock });
  clock = 100;
  h.scrollTop = 0;
  frames.shift()();
  assert.equal(h.scrollTop, 0, "past its time: left alone");
  assert.equal(frames.length, 0);

  keepPlace(h, place, { raf: (fn) => frames.push(fn), now: () => 0 });
  stopKeeping(h);
  h.scrollTop = 0;
  frames.shift()();
  assert.equal(h.scrollTop, 0);
});

test("deep in a long turn the reader stays on their own piece when one above it in the turn changes height", () => {
  const h = history(turns(10));
  h.scrollTop = 2240 + 60 + 300 + 30; // t4's answer, 30 px into it
  const place = capturePlace(h);
  assert.equal(place.index, 2);
  fill(h, turns(10, { t4: { block: 700 } }));
  restorePlace(h, place);
  assert.equal(offsetOf(h, '[data-answer-turn="t4"]'), -30);
  // A piece more or less in the turn: the role's first element at its offset.
  fill(h, turns(10).filter((row) => !(row[0]["data-drawn"] === "t4" && !row[0]["data-turn-id"] && !row[0]["data-answer-turn"])));
  restorePlace(h, place);
  assert.equal(offsetOf(h, '[data-answer-turn="t4"]'), place.offset);
});

test("the settle window ends at a scroll the content didn't make (a scrollbar drag), not at a shift or a follow to the end", () => {
  const h = history(turns(10));
  h.scrollTop = 560 * 5 + 20;
  const place = capturePlace(h);
  const frames = [];
  const frame = () => frames.shift()?.();
  keepPlace(h, place, { raf: (fn) => frames.push(fn), now: () => 0 });
  // Content above grew and the browser kept the anchor (scroll anchoring):
  // scrollTop moved, the anchor didn't: kept.
  fill(h, turns(10, { t0: { block: 500 } }));
  h.scrollTop += 200;
  frame();
  assert.equal(offsetOf(h, '[data-turn-id="t5"]'), -20);
  assert.equal(frames.length, 1);
  // A follow to the end: undone.
  h.scrollTop = h.scrollHeight;
  frame();
  assert.equal(offsetOf(h, '[data-turn-id="t5"]'), -20);
  // The reader drags the scrollbar: the anchor moved by just the scroll. Left alone.
  h.scrollTop -= 300;
  frame();
  assert.equal(offsetOf(h, '[data-turn-id="t5"]'), 280);
  assert.equal(frames.length, 0);
});

// The end held ({end: true}), its frames run by hand. +grow(px)+: rows taller
// than when it began; the browser clamps the scroll to a shorter text.
function atEnd() {
  const h = history(turns(10));
  document.body.appendChild(h);
  const page = { h, frames: [], clock: 0 };
  page.frame = () => page.frames.shift()?.();
  page.gap = () => h.scrollHeight - VIEW - h.scrollTop;
  page.grow = (px) => { fill(h, turns(10, { t8: { block: 300 + px } })); h.scrollTop = h.scrollTop; };
  keepPlace(h, { end: true }, { raf: (fn) => page.frames.push(fn), now: () => page.clock });
  return page;
}

test("the end: gone to at once, then held while the text grows or shrinks, for the settle window only", () => {
  const p = atEnd();
  assert.equal(p.gap(), 0);
  for (const px of [55, 77, -100, 0, 400]) {
    p.grow(px);
    p.frame();
    assert.equal(p.gap(), 0, `${px} px`);
  }
  p.clock = 1500;
  p.grow(500);
  p.frame();
  assert.equal(p.gap(), 100, "past its time: left alone");
  assert.equal(p.frames.length, 0);
  p.h.remove();
});

test("the end is let go at the reader's first wheel, touch, key or pointer", () => {
  for (const type of ["wheel", "touchstart", "touchmove", "keydown", "pointerdown"]) {
    const p = atEnd();
    document.dispatchEvent(new window.Event(type));
    p.grow(55);
    p.frame();
    assert.equal(p.gap(), 55, type);
    assert.equal(p.frames.length, 0);
    p.h.remove();
  }
});

test("the end is let go at a scroll up with no input event (a drag, a jump to a message), also as the text grows or shrinks", () => {
  for (const [px, up] of [[0, 300], [55, 300], [55, 5], [-100, 300]]) {
    const p = atEnd();
    p.grow(px);
    const to = p.h.scrollTop - up;
    p.h.scrollTop = to;
    p.frame();
    assert.equal(p.h.scrollTop, to, `${px} px, ${up} up`);
    assert.equal(p.frames.length, 0);
    p.h.remove();
  }
});

test("the end waits for an eased follow, then holds on; one that came to rest above the end lets go", () => {
  const p = atEnd();
  const end = p.h.scrollTop;
  p.h.dataset.following = "";
  p.grow(200);
  p.h.scrollTop = end + 80;
  p.frame();
  assert.equal(p.h.scrollTop, end + 80, "the ease writes the scroll");
  p.h.scrollTop = p.h.scrollHeight;
  delete p.h.dataset.following;
  p.grow(255);
  p.frame();
  assert.equal(p.gap(), 0, "more text after the ease");

  p.h.dataset.following = "";
  p.h.scrollTop -= 400;
  p.frame();
  delete p.h.dataset.following;
  p.frame();
  assert.equal(p.gap(), 400);
  assert.equal(p.frames.length, 0);
  p.h.remove();
});

test("the end is not taken from a reason read from its first line", () => {
  const p = atEnd();
  p.h.dataset.reading = "";
  p.grow(300);
  p.frame();
  assert.equal(p.gap(), 300);
  assert.equal(p.frames.length, 0);
  // Drawn while one is read: not even at first.
  p.h.scrollTop = 100;
  keepPlace(p.h, { end: true }, { raf: (fn) => p.frames.push(fn), now: () => 0 });
  assert.equal(p.h.scrollTop, 100);
  assert.equal(p.frames.length, 0);
  p.h.remove();
});
