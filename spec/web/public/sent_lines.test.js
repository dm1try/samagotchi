// The lines on their way (sent_lines.js): what ↑ offers after a page ended
// before its send was answered.
import "./dom_shim.js";
import test from "node:test";
import assert from "node:assert/strict";
import { forgetSent, keepSent, withSent, withSentLines } from "../../../lib/samagotchi/web/public/sent_lines.js";

const KEY = "chi_sent_lines:s1";
const saved = () => JSON.parse(localStorage.getItem(KEY) ?? "[]").map((l) => l.line);

test("a kept line is the newest ↑ entry in its session only, then keeps its place as the history grows", (t) => {
  t.after(() => localStorage.removeItem(KEY));
  keepSent("s1", " lost one\n");
  keepSent("s1", "lost two");
  assert.deepEqual(withSent("s1", ["a", "b"]), ["a", "b", "lost one", "lost two"]);
  assert.deepEqual(withSent("s2", ["a", "b"]), ["a", "b"]);
  assert.deepEqual(withSent("s1", ["a", "b", "c"]), ["a", "b", "lost one", "lost two", "c"]);
});

test("gone: answered, in the history by now, its place fallen off the history, or a day old", (t) => {
  t.after(() => localStorage.removeItem(KEY));
  keepSent("s1", "answered");
  forgetSent("s1", "answered");
  assert.ok(localStorage.getItem(KEY) === null);
  keepSent("s1", "taken");
  assert.deepEqual(withSent("s1", ["a", "taken"]), ["a", "taken"]);
  assert.deepEqual(saved(), []);
  keepSent("s1", "!lost");
  withSent("s1", ["a"]);
  assert.deepEqual(withSent("s1", ["b", "c"]), ["b", "c"]);
  assert.deepEqual(saved(), []);
  keepSent("s1", "old", { now: 0 });
  assert.deepEqual(withSent("s1", [], { now: 25 * 3600 * 1000 }), []);
});

test("an empty history, one entry kept at its start", (t) => {
  t.after(() => localStorage.removeItem(KEY));
  keepSent("s1", "first");
  assert.deepEqual(withSent("s1", []), ["first"]);
  assert.deepEqual(withSent("s1", ["later"]), ["first", "later"]);
});

test("no session, a broken store or a viewer without ↑: the history as it is", async (t) => {
  t.after(() => localStorage.removeItem(KEY));
  keepSent("", "start page");
  assert.deepEqual(withSent("", ["a"]), ["a"]);
  localStorage.setItem(KEY, "{");
  assert.deepEqual(withSent("s1", ["a"]), ["a"]);
  assert.equal(withSentLines(null, () => "s1"), null);
  keepSent("s1", "lost");
  assert.deepEqual(await withSentLines(async () => ["a"], () => "s1")(), ["a", "lost"]);
});
