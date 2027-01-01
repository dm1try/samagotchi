// The Model's view's forms (llm_forms.js, messages-edit P4b): what the model
// reads in place of an edited part, drawn inside the item that is there (a
// bubble, a tool row) beside the original; nothing at all for an item with
// no edit (the page's bytes unchanged). And the tail's refs stamped on a
// finished turn's live bubbles.
import { htmlOf } from "./dom_shim.js";
import test from "node:test";
import fs from "node:fs";
import assert from "node:assert/strict";
import { render } from "../../../lib/samagotchi/web/public/vendor/lit-html.js";
import { bubbleFormTemplate, formClasses, hasForm, rowFormTemplate, stampTurnRefs } from "../../../lib/samagotchi/web/public/llm_forms.js";
import { answerBubbleTemplate, noteBubbleTemplate, userBubbleTemplate } from "../../../lib/samagotchi/web/public/turn_html.js";

const markupOf = (template) => {
  const frag = document.createDocumentFragment();
  render(template, frag);
  return htmlOf(frag);
};
const elOf = (template) => {
  const el = document.createElement("div");
  render(template, el);
  return el.firstElementChild;
};

test("hasForm / formClasses: a text is a form; a drop, a forget or chi's cut (or no kind) is a stub, a replace an edited text", () => {
  assert.equal(hasForm(null), false);
  assert.equal(hasForm({ edit: "b1" }), false);
  assert.equal(hasForm({ text: "" }), true);
  assert.equal(formClasses(null), "");
  assert.equal(formClasses({ text: "x", kind: "drop" }), " llm-edited llm-stub");
  assert.equal(formClasses({ text: "x", kind: "forget" }), " llm-edited llm-stub");
  assert.equal(formClasses({ text: "x", kind: "cut" }), " llm-edited llm-stub");
  assert.equal(formClasses({ text: "x" }), " llm-edited llm-stub");
  assert.equal(formClasses({ text: "x", kind: "replace" }), " llm-edited");
});

test("bubbleFormTemplate: a stub's one line; a replace's first line (who changed it) set apart; the edit's id and order on it", () => {
  assert.equal(markupOf(bubbleFormTemplate({ text: "(dropped by the user: old plan)", kind: "drop", edit: "b1", order: 3 })),
               '<div class="llm-form" data-edit="b1" data-order="3">(dropped by the user: old plan)</div>');
  assert.equal(markupOf(bubbleFormTemplate({ text: "(edited by redact: key masked)\nUse [redacted]", kind: "replace" })),
               '<div class="llm-form"><span class="llm-by">(edited by redact: key masked)</span>\nUse [redacted]</div>');
  assert.equal(markupOf(bubbleFormTemplate(null)), "");
});

test("rowFormTemplate: a stub in place of the output, the line a dropped step's note adds, a left-out row's mark; none without", () => {
  assert.equal(markupOf(rowFormTemplate({ kind: "forget", llm: { text: "(forgotten) a <b>", edit: "b2", order: 1 } })),
               '<div class="llm-form llm-row-text" data-edit="b2" data-order="1">(forgotten) a &lt;b&gt;</div>');
  assert.equal(markupOf(rowFormTemplate({ llm: { added: "1 step after this result left out", for: ["b3", "b4"] } })),
               '<div class="llm-form llm-added" data-edit="b3 b4">1 step after this result left out</div>');
  assert.equal(markupOf(rowFormTemplate({ llm: { left_out: true, edit: "b3" } })), '<span class="llm-left" hidden="" data-edit="b3"></span>');
  assert.equal(markupOf(rowFormTemplate({ kind: "stale", note: "x" })), "");
  assert.equal(markupOf(rowFormTemplate(null)), "");
});

test("an answer with a form: its plain text in a span.llm-orig, the form after it, its ref; without one the markup as before", () => {
  const plain = { role: "assistant", content: "Old plan." };
  assert.equal(markupOf(answerBubbleTemplate(plain)), markupOf(answerBubbleTemplate({ ...plain })));
  assert.doesNotMatch(markupOf(answerBubbleTemplate(plain)), /llm-|data-ref/);
  const el = elOf(answerBubbleTemplate({ ...plain, ref: "#5:ab12", llm: { text: "(dropped by the user: old)", kind: "drop", edit: "b1", order: 2 } }));
  assert.ok(el.classList.contains("llm-edited") && el.classList.contains("llm-stub"));
  assert.equal(el.dataset.ref, "#5:ab12");
  assert.equal(el.querySelector(":scope > .llm-orig").textContent, "Old plan.");
  assert.equal(el.querySelector(":scope > .llm-form").textContent, "(dropped by the user: old)");
});

test("an edited answer's rendered html: the bubble's own children as without an edit (Everything's markdown rules), the form last", () => {
  const md = { role: "assistant", content: "# Plan\n\nOld.", html: "<h1>Plan</h1><p>Old.</p>" };
  const before = elOf(answerBubbleTemplate(md));
  const el = elOf(answerBubbleTemplate({ ...md, ref: "#5:ab12", llm: { text: "(forgotten) Plan", kind: "forget", edit: "b1", order: 1 } }));
  const kids = (node) => [...node.children].map((c) => c.outerHTML);
  assert.deepEqual(kids(el).slice(0, -1), kids(before));
  assert.ok(el.lastElementChild.classList.contains("llm-form"));
  assert.ok(el.querySelector(":scope > h1:first-child") !== null, "the h1 the bubble's first child, as Everything's rules want it");
  assert.ok(el.querySelector(".llm-orig") === null);
});

// llm_view.css under body.llm-model: a replaced answer's rendered html goes, its form and the page's chrome stay.
test("the Model's view hides an edited answer's html, not its form, its copy button or a timing line in it", () => {
  const css = fs.readFileSync(new URL("../../../lib/samagotchi/web/public/llm_view.css", import.meta.url), "utf8").replace(/\/\*[\s\S]*?\*\//g, "");
  const hides = [...css.matchAll(/([^{}]*\.bubble\.output\.markdown\.llm-edited[^{}]*)\{display:none\}/g)].map((m) => m[1].trim());
  assert.equal(hides.length, 1);
  const history = document.createElement("div");
  history.id = "history";
  const el = elOf(answerBubbleTemplate({ role: "assistant", content: "# Plan\n\nsk-1", html: "<h1>Plan</h1><p>sk-1</p>",
    llm: { text: "(edited by redact: masked)\n# Plan [r]", kind: "replace", edit: "b1" } }));
  el.insertAdjacentHTML("afterbegin", '<button class="copy-btn"></button>');
  el.insertAdjacentHTML("beforeend", '<div class="turn-timing">turn 3 · 4s</div>');
  history.append(el);
  document.body.append(history);
  document.body.classList.add("llm-model");
  try {
    const hidden = new Set([...document.querySelectorAll(hides[0])]);
    assert.deepEqual([...el.children].filter((c) => hidden.has(c)).map((c) => c.tagName.toLowerCase()), ["h1", "p"]);
  } finally {
    document.body.classList.remove("llm-model");
    history.remove();
  }
});

test("a message of yours and a note with a form: the form after the text, the item's classes and ref", () => {
  const user = elOf(userBubbleTemplate({ role: "user", content: "Use sk-1", ref: "#2:aaaa", llm: { text: "(edited by redact: masked)\nUse [r]", kind: "replace" } }));
  assert.ok(user.classList.contains("llm-edited") && !user.classList.contains("llm-stub"));
  assert.equal(user.querySelector(".user-message").textContent, "Use sk-1");
  assert.equal(user.querySelector(".llm-form .llm-by").textContent, "(edited by redact: masked)");
  assert.equal(user.dataset.ref, "#2:aaaa");
  const note = elOf(noteBubbleTemplate({ content: "a note", ref: "#3:bbbb", llm: { text: "(forgotten) n", kind: "forget" } }));
  assert.equal(note.querySelector(".note-text").textContent, "a note");
  assert.equal(note.querySelector(".llm-form").textContent, "(forgotten) n");
  assert.doesNotMatch(markupOf(userBubbleTemplate({ role: "user", content: "hi" })), /llm-|data-ref/);
});

test("stampTurnRefs: the tail's refs on the turn's live prompt and answer, never over one already there", () => {
  const root = document.createElement("div");
  root.innerHTML = '<div class="bubble user" data-turn-id="t-1"></div><div class="bubble output" data-answer-turn="t-1"></div>' +
    '<div class="bubble user" data-turn-id="t-2" data-ref="#9:keep"></div>';
  stampTurnRefs(root, "t-1", { opening: "#1:aaaa", answer: "#3:bbbb" });
  assert.equal(root.children[0].dataset.ref, "#1:aaaa");
  assert.equal(root.children[1].dataset.ref, "#3:bbbb");
  stampTurnRefs(root, "t-2", { opening: "#7:cccc", answer: null });
  assert.equal(root.children[2].dataset.ref, "#9:keep");
  stampTurnRefs(root, "t-1", undefined);
  stampTurnRefs(null, "t-1", { opening: "x" });
});

test("stampTurnRefs: a turn id that came again stamps the newest turn's bubbles, never an older one's", () => {
  const root = document.createElement("div");
  root.innerHTML = '<div class="bubble user" data-turn-id="turn-again"></div><div class="bubble output" data-answer-turn="turn-again"></div>' +
    '<div class="bubble user" data-turn-id="turn-again"></div><div class="bubble output" data-answer-turn="turn-again"></div>';
  stampTurnRefs(root, "turn-again", { opening: "#5:aaaa", answer: "#7:bbbb" });
  assert.deepEqual([...root.children].map((el) => el.dataset.ref || ""), ["", "", "#5:aaaa", "#7:bbbb"]);
});
