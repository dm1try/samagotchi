// The selection bar's "Don't send to the model…" and its question
// (edit_ask.js, messages-edit P4c; mock-up sections 4 and 5): what a
// selection names (a bubble's ref, a row's output and step), the pill's
// words ("Not sent: show the edit" on an entry already not sent), the
// question's cost from a dry run ("counting…" first, the button already
// working), the line it runs.
import "./dom_shim.js";
import test from "node:test";
import assert from "node:assert/strict";
import {
  COUNTING, askTarget, askWords, costWords, createEditAsk, dropLine, notSentIndex, pillWords, quoteWord, shownEdit, withListedEdit,
} from "../../../lib/samagotchi/web/public/edit_ask.js";
import { annotationSource } from "../../../lib/samagotchi/web/public/annotations.js";

const tick = () => new Promise((resolve) => setTimeout(resolve, 0));

function make(htmlText) {
  const host = document.createElement("div");
  host.innerHTML = htmlText;
  document.body.appendChild(host);
  return host;
}

test("askTarget: an answer and a message by their ref, a row by its output and step; nothing the page can't name", () => {
  const host = make(`
    <div class="bubble output" data-ref="#12:ab12">An answer</div>
    <div class="bubble output">A live answer</div>
    <div class="bubble user" data-ref="#9:cd34"><div class="user-message">Mine</div></div>
    <div class="activity-row" data-tool-id="t41">read</div>
    <div class="activity-row" data-tool-id="e12.1">derived</div>
    <div class="activity-row">live</div>`);
  const [answer, liveAnswer, user, row, derived, liveRow] = host.children;
  assert.deepEqual(askTarget({ kind: "answer", root: answer }), { kind: "answer", ref: "#12:ab12", step: null, edit: null });
  assert.equal(askTarget({ kind: "answer", root: liveAnswer }), null, "no ref yet: no pill");
  assert.deepEqual(askTarget({ kind: "user", root: user.querySelector(".user-message") }), { kind: "message", ref: "#9:cd34", step: null, edit: null });
  assert.deepEqual(askTarget({ kind: "tool", root: row }), { kind: "output", ref: "t41", step: "step:t41", edit: null });
  assert.equal(askTarget({ kind: "tool", root: derived }), null, "an older session's derived id");
  assert.equal(askTarget({ kind: "tool", root: liveRow }), null);
  assert.equal(askTarget({ kind: "thinking", root: answer }), null);
  assert.equal(askTarget({ kind: "answer", root: answer }, { live: () => true }), null, "the running turn's");
  // The Model's view: a masked message's form (annotations.js names it as yours): not sent, its edit.
  const masked = make('<div class="bubble user" data-ref="#9:cd34"><div class="user-message">Mine</div><div class="llm-form" data-edit="b7">(edited by redact)</div></div>').firstElementChild;
  assert.deepEqual(askTarget(annotationSource(masked.querySelector(".llm-form"))), { kind: "message", ref: "#9:cd34", step: null, edit: "b7" });
  masked.parentElement.remove();
  liveAnswer.dataset.ref = "step:t3";
  assert.equal(askTarget({ kind: "answer", root: liveAnswer }), null, "a step's ref is never asked as an answer's");
  host.remove();
});

test("an entry already not sent: its edit (a bubble's form, a row's stub or left-out mark; not a dropped step's added note)", () => {
  const host = make(`
    <div class="bubble output llm-edited" data-ref="#12:ab12">x<div class="llm-form" data-edit="b1a2" data-order="3">(dropped)</div></div>
    <div class="activity-row" data-tool-id="t5"><div class="llm-form llm-row-text" data-edit="b3c4">(forgotten)</div></div>
    <div class="activity-row" data-tool-id="t6"><span class="llm-left" hidden data-edit="b5e6"></span></div>
    <div class="activity-row" data-tool-id="t7"><div class="llm-form llm-added" data-edit="b7f8">(dropped by the user · 1 step after)</div></div>`);
  const [answer, stub, left, noted] = host.children;
  assert.equal(shownEdit(answer), "b1a2");
  assert.equal(askTarget({ kind: "tool", root: stub }).edit, "b3c4");
  assert.equal(askTarget({ kind: "tool", root: left }).edit, "b5e6");
  assert.equal(askTarget({ kind: "tool", root: noted }).edit, null, "the note speaks for the steps after the row");
  assert.deepEqual(pillWords({ kind: "answer", edit: "b1a2" }).label, "Not sent: show the edit");
  host.remove();
});

test("the words: the pill, the question (a turn running), the line, the cost", () => {
  assert.deepEqual(pillWords({ kind: "answer", edit: null }), { label: "Don't send to the model…", short: "Don't send…", title: "Stop sending this answer to the model", edit: null });
  assert.equal(pillWords(null), null);
  const words = askWords({ kind: "answer" });
  assert.equal(words.title, "Don't send this answer to the model");
  assert.equal(words.why, "Why: the model reads this note in place of the answer.");
  assert.equal(words.stays, "The answer stays on this page and in the session. The list of edits can restore it.");
  assert.equal(words.button, "Don't send");
  assert.equal(askWords({ kind: "output" }, { whole: true, running: true }).title, "Don't send this step to the model");
  assert.equal(askWords({ kind: "output" }, { running: true }).button, "Don't send (after this turn)");
  assert.equal(dropLine("#57:3fa2", "old plan, replaced in turn 6"), '/edits drop #57:3fa2 "old plan, replaced in turn 6"');
  assert.equal(dropLine("t41", "  "), "/edits drop t41");
  assert.equal(dropLine("step:t41", 't41 said "no"\nagain'), '/edits drop step:t41 "t41 said \\"no\\" again"', "a note that starts like a ref stays the note");
  assert.equal(quoteWord("a\\b"), '"a\\\\b"');
  assert.deepEqual(costWords({ cost: "Frees about 2.1k tokens. The next turn reads …", refused: [] }), { text: "Frees about 2.1k tokens. The next turn reads …", refused: false });
  assert.deepEqual(costWords({ refused: [{ ref: "#5:ab12", why: "already dropped" }] }), { text: "already dropped", refused: true });
});

function harness({ running = false } = {}) {
  const asks = [];
  const runs = [];
  const ask = createEditAsk({
    session: () => "s1", running: () => running,
    dryRun: (id, ops) => new Promise((resolve, reject) => asks.push({ id, ops, resolve, reject })),
    run: (line) => { runs.push(line); return Promise.resolve(); },
    win: Object.assign(Object.create(window), { innerWidth: 1000, innerHeight: 800, addEventListener() {} }),
  });
  const pop = () => document.getElementById("editAsk");
  return { ask, asks, runs, pop, done: () => { ask.close(); pop()?.remove(); document.querySelector(".edit-ask-anchor")?.remove(); } };
}

test("the question: counting… at once, the button already works; the worker's cost when it answers", async () => {
  const h = harness();
  h.ask.open({ kind: "answer", ref: "#12:ab12", step: null, edit: null }, { left: 10, top: 20, width: 100, height: 18 });
  assert.equal(h.pop().hidden, false);
  assert.equal(h.pop().querySelector("strong").textContent, "Don't send this answer to the model");
  assert.equal(h.pop().querySelector(".ea-cost").textContent, COUNTING);
  assert.equal(h.pop().querySelector(".ea-send").disabled, false, "the button works before the count");
  assert.ok(h.pop().querySelector(".seg") === null, "no output/step choice on an answer");
  assert.deepEqual(h.asks.map((a) => [a.id, a.ops]), [["s1", [{ op: "drop", refs: ["#12:ab12"] }]]]);
  h.asks[0].resolve({ cost: "Frees about 2.1k tokens. The next turn reads what comes after the first change again (about 48k tokens, ≈$0.24).", refused: [] });
  await tick();
  assert.match(h.pop().querySelector(".ea-cost").textContent, /^Frees about 2\.1k tokens\./);
  const why = h.pop().querySelector(".ea-why");
  why.value = "old plan, replaced in turn 6";
  why.dispatchEvent(new window.Event("input", { bubbles: true }));
  h.pop().querySelector(".ea-send").click();
  await tick();
  assert.deepEqual(h.runs, ['/edits drop #12:ab12 "old plan, replaced in turn 6"']);
  assert.equal(h.pop().hidden, true, "sent: the question closes");
  h.done();
});

test("a row: this output or the whole step (counted again); a refusal blocks the button; a late answer is dropped", async () => {
  const h = harness({ running: true });
  h.ask.open({ kind: "output", ref: "t41", step: "step:t41", edit: null }, null);
  assert.equal(h.pop().querySelector(".ea-send").textContent, "Don't send (after this turn)");
  assert.equal(h.pop().querySelector(".seg .on").textContent, "this output");
  h.pop().querySelector('[data-act="part:step"]').click();
  assert.equal(h.pop().querySelector("strong").textContent, "Don't send this step to the model");
  assert.deepEqual(h.asks.map((a) => a.ops[0].refs[0]), ["t41", "step:t41"]);
  h.asks[0].resolve({ cost: "the output's", refused: [] });
  await tick();
  assert.equal(h.pop().querySelector(".ea-cost").textContent, COUNTING, "the first count, asked before the choice, is dropped");
  h.asks[1].resolve({ refused: [{ ref: "step:t41", why: "an older session's output that chi can't name" }] });
  await tick();
  assert.equal(h.pop().querySelector(".ea-cost").textContent, "an older session's output that chi can't name");
  assert.equal(h.pop().querySelector(".ea-send").disabled, true);
  h.pop().querySelector(".ea-send").click();
  assert.deepEqual(h.runs, []);
  h.done();
});

test("a count that fails says so and leaves the button working", async () => {
  const h = harness();
  h.ask.open({ kind: "message", ref: "#9:cd34", step: null, edit: null }, null);
  h.asks[0].reject(new Error("this session's worker is older: restart it"));
  await tick();
  assert.equal(h.pop().querySelector(".ea-cost").textContent, "Can't count: this session's worker is older: restart it");
  assert.equal(h.pop().querySelector(".ea-send").disabled, false);
  h.pop().querySelector(".ea-send").click();
  await tick();
  assert.deepEqual(h.runs, ["/edits drop #9:cd34"]);
  h.done();
});

test("rows drawn before a ✂ event carry no form: the list read after it names what is not sent", () => {
  const index = notSentIndex({ turns: [{ edits: [
    { id: "b1", items: [{ kind: "step", ref: "step:t52", tool: "read" }, { id: "t41", tool: "read" }] },
    { id: "b2", items: [{ kind: "answer", ref: "#57:3fa2" }] },
  ] }] });
  assert.equal(withListedEdit({ kind: "output", ref: "t41", step: "step:t41", edit: null }, index).edit, "b1");
  assert.equal(withListedEdit({ kind: "output", ref: "t52", step: "step:t52", edit: null }, index).edit, "b1", "its step");
  assert.equal(withListedEdit({ kind: "answer", ref: "#57:3fa2", step: null, edit: null }, index).edit, "b2");
  assert.equal(withListedEdit({ kind: "answer", ref: "#9:aaaa", step: null, edit: null }, index).edit, null);
  assert.equal(withListedEdit({ kind: "answer", ref: "#57:3fa2", step: null, edit: "b9" }, index).edit, "b9", "a form's own edit first");
  assert.equal(withListedEdit(null, index), null);
  // A step of two calls: its second row finds it by its own id (the list's +ids+).
  const two = notSentIndex({ turns: [{ edits: [{ id: "b3", items: [{ kind: "step", ref: "step:t52", ids: ["t52", "t53"] }] }] }] });
  assert.equal(withListedEdit({ kind: "output", ref: "t53", step: "step:t53", edit: null }, two).edit, "b3", "the step's second row");
  assert.equal(withListedEdit({ kind: "output", ref: "t52", step: "step:t52", edit: null }, two).edit, "b3");
});
