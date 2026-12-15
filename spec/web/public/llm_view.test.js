// The conversation's two views (llm_view.js, messages-edit P4b): a switch is
// a class on the body and the session's own setting; after a ✂ event the
// Model's view reads the session again first (rows drawn before it carry no
// edit data), and a turn's end does while it is on; the pinned line shows
// only in the Model's view. And the edits' wiring (edits_wiring.js): none of
// it on a participant's page; a snapshot's replay is not an event.
import "./dom_shim.js";
import test from "node:test";
import assert from "node:assert/strict";
import { BODY_CLASS, EVERYTHING, MODEL, createLlmView, lineWords } from "../../../lib/samagotchi/web/public/llm_view.js";
import { LLM_VIEW } from "../../../lib/samagotchi/web/public/llm_view_key.js";
import { read } from "../../../lib/samagotchi/web/public/session_prefs.js";
import { wireEdits } from "../../../lib/samagotchi/web/public/edits_wiring.js";
import { render } from "../../../lib/samagotchi/web/public/vendor/lit-html.js";
import { editsChipModel, editsChipTemplate } from "../../../lib/samagotchi/web/public/edits_chip.js";

function harness({ sid = "s1", count = 37 } = {}) {
  const body = document.createElement("div");
  const historyEl = document.createElement("div");
  const lineEl = document.createElement("div");
  lineEl.hidden = true;
  let session = sid;
  let resyncs = 0;
  let lists = 0;
  let changes = 0;
  const view = createLlmView({
    historyEl, lineEl, body, session: () => session, count: () => count,
    resync: () => { resyncs += 1; return Promise.resolve(); },
    openList: () => { lists += 1; }, onChange: () => { changes += 1; },
  });
  return { body, lineEl, view, setSession: (id) => { session = id; }, resyncs: () => resyncs, lists: () => lists, changes: () => changes };
}

test("lineWords: the pinned line's count", () => {
  assert.equal(lineWords(37), "all 37 edits");
  assert.equal(lineWords(1), "all 1 edit");
  assert.equal(lineWords(0), "");
});

test("a switch with nothing new: the class and the session's setting, no read; Everything forgets the setting", async () => {
  const h = harness({ sid: "view-a" });
  await h.view.show(MODEL);
  assert.ok(h.body.classList.contains(BODY_CLASS));
  assert.equal(read(LLM_VIEW, "view-a"), "model");
  assert.equal(h.resyncs(), 0);
  assert.equal(h.lineEl.hidden, false);
  assert.match(h.lineEl.textContent, /^Model's view · all 37 editsListEverything$/);
  await h.view.show(EVERYTHING);
  assert.ok(!h.body.classList.contains(BODY_CLASS));
  assert.equal(read(LLM_VIEW, "view-a"), null);
  assert.equal(h.lineEl.hidden, true);
  assert.equal(h.changes(), 2);
});

test("after a ✂ event: the Model's view reads the session again once; Everything never does", async () => {
  const h = harness({ sid: "view-b" });
  h.view.noteEdit();
  await h.view.show(EVERYTHING);
  assert.equal(h.resyncs(), 0);
  await h.view.show(MODEL);
  assert.equal(h.resyncs(), 1);
  assert.ok(h.body.classList.contains(BODY_CLASS), "the class before the render");
  await h.view.show(EVERYTHING);
  await h.view.show(MODEL);
  assert.equal(h.resyncs(), 1, "nothing new since");
  await h.view.show(EVERYTHING);
});

test("a turn's end: a read only with the Model's view on and a ✂ event since", async () => {
  const h = harness({ sid: "view-c" });
  h.view.noteEdit();
  assert.equal(h.view.turnEnded(), null, "Everything: nothing to read");
  await h.view.show(MODEL);
  assert.equal(h.resyncs(), 1);
  assert.equal(h.view.turnEnded(), null, "nothing new");
  h.view.noteEdit();
  await h.view.turnEnded();
  assert.equal(h.resyncs(), 2);
  await h.view.show(EVERYTHING);
});

test("sessionShown: each session opens with its own setting; the pinned line's List and Everything", async () => {
  const h = harness({ sid: "view-d" });
  await h.view.show(MODEL);
  h.setSession("view-e");
  h.view.sessionShown();
  assert.ok(!h.body.classList.contains(BODY_CLASS), "a session never set: Everything");
  assert.equal(h.lineEl.hidden, true);
  h.setSession("view-d");
  h.view.sessionShown();
  assert.ok(h.body.classList.contains(BODY_CLASS));
  h.lineEl.querySelector('[data-llm-act="list"]').click();
  assert.equal(h.lists(), 1);
  h.lineEl.querySelector('[data-llm-act="everything"]').click();
  await Promise.resolve();
  assert.ok(!h.body.classList.contains(BODY_CLASS));
});

test("wireEdits: a participant's page gets nothing; the owner's notes ✂ events, not a snapshot's replay", async () => {
  const handlers = { llm_context_edited: () => "drawn" };
  const none = wireEdits({ viewer: { can: () => false }, store: {}, historyEl: document.createElement("div"), infoEl: document.createElement("div") });
  assert.deepEqual(none.bar(), {});
  assert.equal(none.observe(handlers), handlers);

  const writes = [];
  const listeners = {};
  const store = { selected: "s1", current: { llmEdits: { count: 1, stubs: 0, waiting: 0, session: "s1" } }, update: (patch) => writes.push(patch),
                  touch() {}, on: (name, fn) => { listeners[name] = fn; } };
  const asked = [];
  const api = (path) => { asked.push(path); return Promise.resolve({ count: 2, stubs: { count: 1 }, waiting: [] }); };
  const infoEl = document.createElement("div");
  document.body.appendChild(infoEl);
  const edits = wireEdits({ viewer: { can: () => true }, store, historyEl: document.createElement("div"), infoEl, lineEl: document.createElement("div"),
                            api, send: () => Promise.resolve(), resync: () => Promise.resolve() });
  listeners.infoBar();
  assert.equal(edits.bar().edits.text, "✂ 1");
  assert.equal(edits.bar().edits.changed, false, "a session opened: no dot");
  const wrapped = edits.observe(handlers);
  assert.equal(wrapped.llm_context_edited({ replayed: true }), "drawn");
  assert.deepEqual(asked, []);
  assert.equal(wrapped.llm_context_edited({ text: "✂ forgot 1 output" }), "drawn");
  await Promise.resolve();
  await Promise.resolve();
  assert.deepEqual(asked, ["/api/sessions/s1/edits"]);
  assert.deepEqual(writes, [{ current: { llmEdits: { count: 2, stubs: 1, waiting: 0, session: "s1" } } }]);
  store.current.llmEdits = writes[0].current.llmEdits;
  listeners.infoBar();
  assert.equal(edits.bar().edits.changed, true, "the count moved since the list was last seen: the dot");
  store.current.llmEdits = { count: 5, stubs: 0, waiting: 0, session: "other" };
  assert.equal(edits.bar().edits, null, "another session's numbers: no chip");
  wrapped.command_ran?.({ line: "/edits restore b1" });
  infoEl.remove();
  document.getElementById("editsPopover")?.remove();
  document.body.classList.remove("llm-edits");
});

// A wired page for the edits (the owner's), its count reads held until the test lets them land.
function wired({ sid = "s1" } = {}) {
  const writes = [];
  const listeners = {};
  const store = { selected: sid, current: { llmEdits: { count: 1, stubs: 0, waiting: 0, session: sid } },
                  update: (patch) => writes.push(patch), touch() {}, on: (name, fn) => { listeners[name] = fn; } };
  const asked = [];
  const api = (path) => new Promise((resolve) => asked.push({ path, resolve }));
  const infoEl = document.createElement("div");
  document.body.appendChild(infoEl);
  let resyncs = 0;
  const edits = wireEdits({ viewer: { can: () => true }, store, historyEl: document.createElement("div"), infoEl,
                            lineEl: document.createElement("div"), api, send: () => Promise.resolve(),
                            resync: () => { resyncs += 1; return Promise.resolve(); } });
  listeners.infoBar();
  const done = () => {
    infoEl.remove();
    document.getElementById("editsPopover")?.remove();
    document.body.classList.remove("llm-edits", "llm-model");
  };
  return { store, listeners, writes, asked, edits, handlers: edits.observe({}), resyncs: () => resyncs, done };
}
const settle = async () => { for (let i = 0; i < 4; i += 1) await Promise.resolve(); };

test("wireEdits: a count read that lands after a switch to another session writes nothing", async () => {
  const w = wired();
  w.handlers.llm_context_edited({ text: "✂" });
  assert.equal(w.asked.length, 1);
  w.store.selected = "s2";
  w.listeners.infoBar();
  w.asked[0].resolve({ count: 9, stubs: { count: 0 }, waiting: [] });
  await settle();
  assert.deepEqual(w.writes, []);
  w.done();
});

test("wireEdits: an /edits command that ran is a ✂ event; a busy, dropped or failed one, or another command, is not", async () => {
  const w = wired();
  for (const status of ["busy", "dropped", "error"]) w.handlers.command_ran({ line: "/edits restore b1", status });
  w.handlers.command_ran({ line: "/model x", status: "ok" });
  assert.equal(w.asked.length, 0);
  w.handlers.command_ran({ line: "/edits restore b1", status: "ok" });
  assert.equal(w.asked.length, 1);
  w.done();
});

// messages-edit P4c: after a ✂ event the list read names what rows drawn before it can't (no form); the walk,
// whose numbers are its own list's, ends.
test("wireEdits: a ✂ event's list read gives the pill \"Not sent\" on a row drawn before it, and ends a walk", async () => {
  const listeners = {};
  const store = { selected: "s1", current: { llmEdits: { count: 1, stubs: 0, waiting: 0, session: "s1" } }, update() {}, touch() {},
                  on: (name, fn) => { listeners[name] = fn; } };
  const LIST = { count: 1, stubs: { count: 0 }, waiting: [], turns: [{ turn: 1, edits: [{ id: "b1", order: 1, items: [{ id: "t41" }] }] }] };
  const infoEl = document.createElement("div");
  const historyEl = document.createElement("div");
  historyEl.innerHTML = '<div class="activity-row" data-tool-id="t41">read</div>';
  document.body.append(infoEl, historyEl);
  const edits = wireEdits({ viewer: { can: () => true }, store, historyEl, infoEl, lineEl: document.createElement("div"),
                            api: () => Promise.resolve(LIST), send: () => Promise.resolve(), resync: () => Promise.resolve(),
                            clientId: "web:t", run: () => Promise.resolve() });
  listeners.infoBar();
  const source = { kind: "tool", root: historyEl.firstElementChild };
  assert.equal(edits.annotate.extra(source).label, "Don't send to the model…");
  // A walk from the list (the chip's panel: an edit, Show in the conversation).
  render(editsChipTemplate(editsChipModel({ count: 1 })), infoEl);
  infoEl.querySelector(".edits-chip").click();
  for (let i = 0; i < 4; i += 1) await Promise.resolve();
  document.querySelector('#editsPopover [data-act="edit:b1"]').click();
  document.querySelector("#editsPopover .ed-show").click();
  for (let i = 0; i < 6; i += 1) await Promise.resolve();
  assert.ok(document.body.classList.contains("llm-walk"), "walking");
  const handlers = edits.observe({});
  handlers.llm_context_edited({ text: "✂" });
  for (let i = 0; i < 4; i += 1) await Promise.resolve();
  assert.equal(edits.annotate.extra(source).label, "Not sent: show the edit");
  assert.equal(edits.annotate.extra(source).edit, "b1");
  assert.ok(!document.body.classList.contains("llm-walk"), "the ✂ event ended the walk");
  infoEl.remove();
  historyEl.remove();
  for (const id of ["editsPopover", "editAsk"]) document.getElementById(id)?.remove();
  document.querySelector(".edit-ask-anchor")?.remove();
  document.body.classList.remove("llm-edits", "llm-model", "llm-walk");
});

// messages-edit P4c: "Not sent: show the edit" with the ✂ chip folded into ⋯ opens the list at ⋯, not at the
// pinned line (hidden in Everything).
test("wireEdits: \"Not sent\" opens the list at the chip, or at ⋯ when the chip is folded into it", async () => {
  const listeners = {};
  const store = { selected: "s1", current: { llmEdits: { count: 1, stubs: 0, waiting: 0, session: "s1" } }, update() {}, touch() {},
                  on: (name, fn) => { listeners[name] = fn; } };
  const LIST = { count: 1, stubs: { count: 0 }, waiting: [], turns: [{ turn: 1, edits: [{ id: "b1", order: 1, items: [{ id: "t41" }] }] }] };
  const bar = document.createElement("div");
  bar.id = "infoBar";
  bar.innerHTML = '<div id="infoText"></div><button id="infoMoreBtn">⋯</button>';
  const infoEl = bar.querySelector("#infoText");
  const lineEl = document.createElement("div");
  document.body.append(bar, lineEl);
  const edits = wireEdits({ viewer: { can: () => true }, store, historyEl: document.createElement("div"), infoEl, lineEl,
                            api: () => Promise.resolve(LIST), send: () => Promise.resolve(), resync: () => Promise.resolve(),
                            clientId: "web:t", run: () => Promise.resolve() });
  listeners.infoBar();
  render(editsChipTemplate(editsChipModel({ count: 1 })), infoEl);
  const tick = async () => { await new Promise((r) => setTimeout(r, 0)); for (let i = 0; i < 4; i += 1) await Promise.resolve(); };
  const chip = infoEl.querySelector(".edits-chip");
  const more = bar.querySelector("#infoMoreBtn");

  edits.annotate.onExtra({ edit: "b1" }, null);
  await tick();
  assert.equal(chip.getAttribute("aria-expanded"), "true", "the chip on the bar");
  document.getElementById("editsPopover").hidden = true;
  chip.setAttribute("aria-expanded", "false");

  bar.setAttribute("data-folded", "notes edits");
  edits.annotate.onExtra({ edit: "b1" }, null);
  await tick();
  assert.equal(more.getAttribute("aria-expanded"), "true", "folded: at ⋯");
  assert.notEqual(lineEl.getAttribute("aria-expanded"), "true");
  bar.remove();
  lineEl.remove();
  for (const id of ["editsPopover", "editAsk"]) document.getElementById(id)?.remove();
  document.querySelector(".edit-ask-anchor")?.remove();
  document.body.classList.remove("llm-edits", "llm-model", "llm-walk");
});
