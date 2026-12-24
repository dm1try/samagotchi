// Which answers can be acted on (answer_turns.js): the one rule for every
// button in the row under an answer.
import "./dom_shim.js";
import test from "node:test";
import assert from "node:assert/strict";

const { answerTurns } = await import("../../../lib/samagotchi/web/public/answer_turns.js");

function bubble(cls = "bubble output") {
  const el = document.createElement("div");
  el.className = cls;
  return el;
}
const turn = (id, over = {}) => ({ id, wake: false, stopped: false, answer: bubble(), ...over });
const ids = (set) => [...set].map((t) => t.id);

test("an ended turn's answer is one; a stopped, a woken, an unanswered, a streaming and an unnamed turn's isn't", () => {
  assert.deepEqual(ids(answerTurns([
    turn("a"), turn("stopped", { stopped: true }), turn("woken", { wake: true }), turn("none", { answer: null }),
    turn("streams", { answer: bubble("bubble output streaming") }), turn(null), turn("z"),
  ])), ["a", "z"]);
  assert.deepEqual(ids(answerTurns([])), []);
});

test("the running turn's answer isn't one: by its id, and the newest prompt's while the page has none", () => {
  const turns = [turn("a"), turn("b"), turn("w", { wake: true })];
  assert.deepEqual(ids(answerTurns(turns, { turnId: "b" })), ["a"]);
  assert.deepEqual(ids(answerTurns(turns, { turnId: null })), ["a"]);
  assert.deepEqual(ids(answerTurns(turns, null)), ["a", "b"]);
});
