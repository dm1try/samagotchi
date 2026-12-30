// The lines on their way (sent_lines.js): what ↑ offers after a page ended
// before its send was answered.
import "./dom_shim.js";
import test from "node:test";
import assert from "node:assert/strict";
import { forgetSent, keepSent, privateLine, sweepSent, withSent } from "../../../lib/samagotchi/web/public/sent_lines.js";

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

test("no session, a broken store: the history as it is", (t) => {
  t.after(() => localStorage.removeItem(KEY));
  keepSent("", "start page");
  assert.deepEqual(withSent("", ["a"]), ["a"]);
  localStorage.setItem(KEY, "{");
  assert.deepEqual(withSent("s1", ["a"]), ["a"]);
});

test("a line whose words the prompt history leaves out is never kept: chi's own by the page's list, a bundle's private one by the session's", (t) => {
  document.body.dataset.privateCommands = "/callback /edits";
  t.after(() => { delete document.body.dataset.privateCommands; localStorage.removeItem(KEY); });
  const commands = [{ name: "/secret", private: true }, { name: "/model" }];
  for (const line of ["/callback http://127.0.0.1:5/?code=abc", "/queue /callback http://x", "/callback\nhttp://x", "/secret word", "/Secret word"]) {
    keepSent("s1", line, { commands });
    assert.ok(localStorage.getItem(KEY) === null, line);
  }
  for (const line of ["/model x", "see /callback", "/callbacks", "", "!ls"]) assert.equal(privateLine(line, commands), false, line);
  delete document.body.dataset.privateCommands;
  assert.equal(privateLine("hello", null), false, "a chi web from before the list");
});

test("lines over a day old are removed from the browser's storage, in every session, at a sweep and at a read of any", (t) => {
  const other = "chi_sent_lines:s2";
  t.after(() => { localStorage.removeItem(KEY); localStorage.removeItem(other); });
  const day = 24 * 3600 * 1000;
  keepSent("s1", "old", { now: Date.now() - day - 1 });
  keepSent("s2", "older", { now: Date.now() - 2 * day });
  localStorage.setItem(other, JSON.stringify([...JSON.parse(localStorage.getItem(other)), { line: "new", at: Date.now() }]));
  sweepSent();
  assert.ok(localStorage.getItem(KEY) === null);
  assert.deepEqual(JSON.parse(localStorage.getItem(other)).map((l) => l.line), ["new"]);
  withSent("s1", [], { now: Date.now() + day + 1000 });
  assert.ok(localStorage.getItem(other) === null);
});
