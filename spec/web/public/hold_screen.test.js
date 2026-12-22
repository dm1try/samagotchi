import test from "node:test";
import assert from "node:assert/strict";
import { holdScreen } from "../../../lib/samagotchi/web/public/hold_screen.js";

// A scrolling box as a browser has it: scrollTop is clamped to the content
// at once, so what is read after a change is no longer what it was before.
// Its bottom edge stays at 600, unless a test moves its +edge+ itself.
function box({ content = 2000, height = 600, top = 0 } = {}) {
  let at = top;
  const max = () => Math.max(0, content - el.clientHeight);
  const el = {
    clientHeight: height, dataset: {}, edge: null,
    getBoundingClientRect() { return { top: this.edge ?? 600 - this.clientHeight }; },
    get scrollHeight() { return Math.max(content, this.clientHeight); },
    get scrollTop() { at = Math.min(at, max()); return at; },
    set scrollTop(v) { at = Math.min(Math.max(0, v), max()); },
  };
  return el;
}
// Where a line of the content is on the screen: the box's top edge comes
// down by what the list above it takes.
const lineAt = (el, full = 600) => full - el.clientHeight - el.scrollTop;

for (const [who, top] of [["at the end", 1400], ["in the middle", 700]]) {
  test(`a reader ${who}: a list that comes, folds and goes moves no line`, () => {
    const el = box({ top });
    const was = lineAt(el);
    for (const height of [380, 561, 600]) {
      holdScreen(el, () => { el.clientHeight = height; });
      assert.equal(lineAt(el), was, `box ${height}`);
    }
    assert.equal(el.scrollTop, top);
  });
}

test("a short conversation moves down by what doesn't scroll", () => {
  const el = box({ content: 300 });
  holdScreen(el, () => { el.clientHeight = 400; });
  assert.equal(el.scrollTop, 0);
});

test("a box pushed down whole, as tall as before (its least height, or its reserve gone in the same frame), is read by its top", () => {
  const el = box({ height: 160, top: 700 });
  el.edge = 100;
  holdScreen(el, () => { el.edge = 195.5; });
  assert.equal(el.scrollTop, 795.5);
  holdScreen(el, () => { el.clientHeight = 400; });
  assert.equal(el.scrollTop, 795.5, "its bottom edge alone moved");
});

test("the change's value comes back, and a box that isn't drawn is left alone", () => {
  const el = box({ height: 0 });
  assert.equal(holdScreen(el, () => 7), 7);
  assert.equal(el.scrollTop, 0);
});

test("an eased follow already running is told how far it was moved", () => {
  const el = box({ top: 1000 });
  el.dataset.following = "";
  holdScreen(el, () => { el.clientHeight = 500; });
  assert.equal(el.dataset.following, "100");
  holdScreen(el, () => { el.clientHeight = 560; });
  assert.equal(el.dataset.following, "40");
});
