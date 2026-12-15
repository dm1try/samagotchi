// The ✂ chip's panel (edits_panel.js, messages-edit P4b): the switch, the
// totals, the edits by turn (the newest open, 12 turns then "Older turns…"),
// chi's stubs and the waiting edits as one line each, an opened edit's
// parts, Restore's cost and Restore (`/edits restore ID`). The list is
// GET …/edits (LLMContextBatch::List::Result#to_h), read at each open.
import "./dom_shim.js";
import test from "node:test";
import assert from "node:assert/strict";
import { render } from "../../../lib/samagotchi/web/public/vendor/lit-html.js";
import {
  TURNS_SHOWN, createEditsPanel, footWords, makersWords, partsWords, restoreWords, sumWords, tokens,
} from "../../../lib/samagotchi/web/public/edits_panel.js";
import { editsChipModel, editsChipTemplate } from "../../../lib/samagotchi/web/public/edits_chip.js";

const tick = () => new Promise((resolve) => setTimeout(resolve, 0));

const edit = (id, turn, extra = {}) => ({
  id, by: "model", who: "the agent", kind: "forget", turn, order: 1, note: `note ${id}`, what: "3 steps, 1 output",
  items: [{ kind: "step", ref: "step:t52", tool: "execute", title: 'grep "cache_key" lib/' }, { id: "t41", tool: "read", title: "lib/cache/key.rb" }],
  freed_tokens: 14000, restore_tail_tokens: 78000, at: "2026-12-14T14:41:00Z", waiting: false, ...extra,
});
const turn = (n, edits) => ({ turn: n, at: null, count: edits.length, freed_tokens: 1400 * edits.length,
                              makers: { "the agent": edits.length }, edits });
const LIST = {
  v: 1, strategy: "stale,forget", count: 37, freed_tokens: 118000, sent_tokens: 96000, whole_tokens: 275000,
  turns: [turn(7, [edit("b7a1", 7), edit("b7a2", 7, { who: "loop-guard", what: "1 step", freed_tokens: 1100 })]),
          turn(6, [edit("b6a1", 6)])],
  waiting: [edit("b8w1", null, { waiting: true })],
  stubs: { count: 46, freed_tokens: 61000 },
};

test("tokens: the panel's sizes", () => {
  assert.equal(tokens(640), "640");
  assert.equal(tokens(1400), "1.4k");
  assert.equal(tokens(14000), "14k");
  assert.equal(tokens(118000), "118k");
  assert.equal(tokens(undefined), "0");
});

test("the words: the totals, a turn's makers, an edit's parts, Restore's cost, the foot lines", () => {
  const sum = sumWords(LIST);
  assert.equal(`${sum.head}${sum.frees}${sum.gets}`, "37 edits in force · they free about 118k tokens · the model gets 96k of 275k");
  assert.equal(`${sumWords({ count: 0, sent_tokens: 10, whole_tokens: 10 }).head}`, "No edits in force");
  assert.equal(makersWords({ "the agent": 2, "loop-guard": 1 }), "the agent 2, loop-guard 1");
  assert.equal(partsWords([{ kind: "step", ref: "step:t9" }, { kind: "answer", ref: "#5:ab12" }]), "t9 · answer #5:ab12", "an older worker's step: its id");
  assert.equal(partsWords(LIST.turns[0].edits[0].items), 't52 execute grep "cache_key" lib/ · t41 read lib/cache/key.rb');
  assert.equal(restoreWords(LIST.turns[0].edits[0]),
               "Restore sends them again. The next turn reads what comes after the first of them again (about 78k tokens).");
  assert.match(restoreWords({ items: [{ id: "t1" }], restore_tail_tokens: 500 }), /^Restore sends it again\. .* first of it again \(about 500 tokens\)\.$/);
  assert.match(restoreWords({ items: [{ id: "t1" }], restore_tail_tokens: 74000, restore_cost: "≈$0.39" }), / again \(about 74k tokens, ≈\$0\.39\)\.$/,
    "with the model's price: the money too");
  assert.deepEqual(footWords(LIST).map((line) => line.text + line.more), [
    "chi stubbed 46 outdated outputs · ~61k (a newer copy of each is sent; nothing to restore)",
    "Waiting: 1 edit of the agent (applies when the running turn ends)",
  ]);
  assert.deepEqual(footWords({ stubs: { count: 0 }, waiting: [] }), []);
});

function harness({ list = LIST, model = false, onShow = undefined } = {}) {
  const el = document.createElement("div");
  document.body.appendChild(el);
  render(editsChipTemplate(editsChipModel({ count: list.count })), el);
  const reads = [];
  const sent = [];
  const shown = [];
  let on = model;
  const view = { on: () => on, show: (v) => { shown.push(v); on = v === "model"; return Promise.resolve(); } };
  const win = { innerWidth: 1000, innerHeight: 800, addEventListener() {} };
  let seen = 0;
  const panel = createEditsPanel({
    el, session: () => "s1", view, win,
    read: (id) => { reads.push(id); return Promise.resolve(list); },
    send: (line) => { sent.push(line); return Promise.resolve(); },
    onSeen: () => { seen += 1; },
    onShow,
  });
  const pop = () => document.getElementById("editsPopover");
  const done = () => { panel.reset(); el.remove(); pop()?.remove(); };
  return { el, panel, reads, sent, shown, pop, done, seen: () => seen };
}

test("the chip opens the list: read at the open, the newest turn open, the stubs and waiting lines; the dot's seen", async () => {
  const h = harness();
  h.el.querySelector(".edits-chip").click();
  assert.equal(h.pop().hidden, false);
  assert.match(h.pop().textContent, /Reading the list…/);
  await tick();
  assert.deepEqual(h.reads, ["s1"]);
  assert.equal(h.seen(), 1);
  const text = h.pop().textContent;
  assert.match(h.pop().querySelector(".edits-sum").textContent, /^37 edits in force · they free about 118k tokens · the model gets 96k of 275k$/);
  const groups = [...h.pop().querySelectorAll(".grp")];
  assert.equal(groups.length, 2);
  assert.equal(groups[0].getAttribute("aria-expanded"), "true");
  assert.match(groups[0].textContent, /Turn 7 · the agent 2.*2 edits · ~2.8k/);
  assert.equal(groups[1].getAttribute("aria-expanded"), "false");
  assert.equal(h.pop().querySelectorAll(".ed").length, 2, "turn 7's two edits, turn 6's folded");
  assert.match(text, /chi stubbed 46 outdated outputs · ~61k/);
  assert.match(text, /Waiting: 1 edit of the agent \(applies when the running turn ends\)/);
  assert.ok(h.pop().querySelector(".more-grip")?.matches(":first-child"), "the More sheet's grip on top (shown on a phone's sheet)");
  h.done();
});

test("an opened edit: its note, parts, Restore's cost; Restore sends /edits restore ID", async () => {
  const h = harness();
  h.el.querySelector(".edits-chip").click();
  await tick();
  h.pop().querySelector('[data-act="edit:b7a1"]').click();
  const open = h.pop().querySelector(".ed.open");
  assert.equal(open.dataset.edit, "b7a1");
  assert.equal(open.querySelector(".ed-parts").textContent, 't52 execute grep "cache_key" lib/ · t41 read lib/cache/key.rb');
  assert.match(open.querySelector(".ed-cost").textContent, /^Restore sends them again\./);
  open.querySelector(".ed-restore").click();
  await tick();
  assert.deepEqual(h.sent, ["/edits restore b7a1"]);
  h.done();
});

test("the switch: Model's view and Everything go through the view", async () => {
  const h = harness();
  h.el.querySelector(".edits-chip").click();
  await tick();
  const seg = () => h.pop().querySelector(".seg");
  assert.equal(seg().querySelector(".on").textContent, "Everything");
  seg().querySelector('[data-act="view:model"]').click();
  await tick();
  assert.deepEqual(h.shown, ["model"]);
  assert.equal(seg().querySelector(".on").textContent, "Model's view");
  h.done();
});

test("more than 12 turns: the older ones behind Older turns…", async () => {
  const many = { ...LIST, turns: Array.from({ length: TURNS_SHOWN + 3 }, (_, i) => turn(30 - i, [edit(`b${i}`, 30 - i)])) };
  const h = harness({ list: many });
  h.el.querySelector(".edits-chip").click();
  await tick();
  assert.equal(h.pop().querySelectorAll(".grp:not(.grp-older)").length, TURNS_SHOWN);
  h.pop().querySelector(".grp-older").click();
  assert.equal(h.pop().querySelectorAll(".grp:not(.grp-older)").length, TURNS_SHOWN + 3);
  assert.ok(h.pop().querySelector(".grp-older") === null);
  h.done();
});

test("a ✂ line's tap: the list opens at its edit, its turn opened", async () => {
  const h = harness();
  const line = document.createElement("div");
  document.body.appendChild(line);
  h.panel.open(line, { edit: "b6a1" });
  await tick();
  assert.equal(h.pop().querySelector(".ed.open").dataset.edit, "b6a1");
  assert.equal(h.pop().querySelector('[data-act="turn:6"]').getAttribute("aria-expanded"), "true");
  line.remove();
  h.done();
});

test("a list read that lands after the panel closed and opened for another session is dropped", async () => {
  const el = document.createElement("div");
  document.body.appendChild(el);
  render(editsChipTemplate(editsChipModel({ count: 1 })), el);
  let sid = "s1";
  const reads = [];
  const view = { on: () => false, show: () => Promise.resolve() };
  const panel = createEditsPanel({ el, session: () => sid, view, win: { innerWidth: 1000, innerHeight: 800, addEventListener() {} },
                                   read: () => new Promise((resolve) => reads.push(resolve)), send: () => Promise.resolve() });
  const pop = () => document.getElementById("editsPopover");
  el.querySelector(".edits-chip").click();
  panel.reset();
  sid = "s2";
  el.querySelector(".edits-chip").click();
  assert.equal(reads.length, 2);
  reads[0](LIST);
  await tick();
  assert.match(pop().textContent, /Reading the list…/, "s1's list never drawn in s2's panel");
  reads[1]({ ...LIST, count: 2, turns: [] });
  await tick();
  assert.match(pop().querySelector(".edits-sum").textContent, /^2 edits in force/);
  panel.reset();
  el.remove();
  pop()?.remove();
});


// messages-edit P4c: Show in the conversation (edits_walk.js) on an opened edit, before Restore.
test("an opened edit's Show in the conversation: the panel closes, the walk gets the edit and the list", async () => {
  const shows = [];
  const h = harness({ onShow: (id, list) => shows.push([id, list.count]) });
  h.el.querySelector(".edits-chip").click();
  await tick();
  h.pop().querySelector('[data-act="edit:b7a1"]').click();
  const acts = [...h.pop().querySelectorAll(".ed.open .ed-acts button")].map((b) => b.textContent);
  assert.deepEqual(acts, ["Show in the conversation", "Restore"]);
  h.pop().querySelector(".ed-show").click();
  assert.deepEqual(shows, [["b7a1", 37]]);
  assert.equal(h.pop().hidden, true);
  h.done();
  const none = harness();
  none.el.querySelector(".edits-chip").click();
  await tick();
  none.pop().querySelector('[data-act="edit:b7a1"]').click();
  assert.ok(none.pop().querySelector(".ed-show") === null, "no walk wired: no button");
  none.done();
});

// messages-edit P4c: "Not sent: show the edit" (and a ✂ line) on an edit of a turn behind "Older turns…".
test("opened at an edit of an older turn: the older turns show, that turn and edit open", async () => {
  const many = { ...LIST, turns: Array.from({ length: TURNS_SHOWN + 3 }, (_, i) => turn(30 - i, [edit(`b${i}`, 30 - i)])) };
  const h = harness({ list: many });
  const line = document.createElement("div");
  document.body.appendChild(line);
  h.panel.open(line, { edit: `b${TURNS_SHOWN + 1}` });
  await tick();
  assert.equal(h.pop().querySelector(".ed.open").dataset.edit, `b${TURNS_SHOWN + 1}`);
  assert.ok(h.pop().querySelector(".grp-older") === null, "no Older turns… left");
  line.remove();
  h.done();
});
