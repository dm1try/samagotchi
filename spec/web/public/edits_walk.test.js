// Walking through the edits (edits_walk.js, messages-edit P4c; mock-up
// section 3): the Model's view as it was after edit k (the forms of later
// edits classed llm-later, a left-out step and a dropped step's note with
// them, chi's unnumbered stubs always applied), the edit's place ringed and
// shown, ‹ › on the pinned line, the walk's end.
import "./dom_shim.js";
import test from "node:test";
import assert from "node:assert/strict";
import { render } from "../../../lib/samagotchi/web/public/vendor/lit-html.js";
import {
  BODY_CLASS, LATER, RING, applyStep, createEditsWalk, editPlace, walkEdits, walkLineTemplate, walkWords,
} from "../../../lib/samagotchi/web/public/edits_walk.js";

const tick = () => new Promise((resolve) => setTimeout(resolve, 0));

const LIST = {
  count: 3,
  turns: [
    { turn: 4, edits: [{ id: "b3", order: 3, who: "loop-guard", turn: 4, note: "the same call gave the same result", items: [{ kind: "step", ref: "step:t9" }] }] },
    { turn: 3, edits: [
      { id: "b1", order: 1, who: "the user", turn: 3, note: "old plan, replaced in turn 6", items: [{ kind: "answer", ref: "#5:ab12" }] },
      { id: "b2", order: 2, who: "the agent", turn: 3, note: "dead end: the callers do not build the key, they pass a name. NEXT: read lib/cache/key.rb", items: [{ id: "t7" }] },
    ] },
  ],
};

function page() {
  const history = document.createElement("div");
  history.id = "history";
  history.innerHTML = `
    <div class="bubble user" data-ref="#4:aa11">Where is the cache key built?</div>
    <details class="turn-work"><summary>steps</summary>
      <details class="gen"><summary>s</summary><div class="activity-body">
        <div class="activity-row" data-tool-id="t7"><div class="llm-form llm-row-text" data-edit="b2" data-order="2">(forgotten) dead end</div>out</div>
        <div class="activity-row" data-tool-id="t8"><div class="llm-form llm-row-text">chi's stub</div>out</div>
        <div class="activity-row" data-tool-id="t9a"><div class="llm-form llm-added" data-edit="b3">(dropped by loop-guard · 1 step after this result)</div></div>
      </div></details>
      <details class="gen llm-left-step"><summary>s</summary><div class="activity-body">
        <div class="activity-row" data-tool-id="t9"><span class="llm-left" hidden data-edit="b3" data-order="3"></span></div>
      </div></details>
    </details>
    <div class="bubble output llm-edited llm-stub" data-ref="#5:ab12">old plan<div class="llm-form" data-edit="b1" data-order="1">(dropped by the user: old plan)</div></div>`;
  document.body.appendChild(history);
  return history;
}

test("the list's numbered edits in order; the pinned line's words (the note cut)", () => {
  assert.deepEqual(walkEdits(LIST).map((e) => e.id), ["b1", "b2", "b3"]);
  assert.deepEqual(walkEdits({ turns: [{ edits: [{ id: "w", order: null }] }] }), [], "a waiting edit has no number");
  const words = walkWords(walkEdits(LIST)[1], 3);
  assert.equal(words.where, "after edit 2 of 3");
  assert.equal(words.who, "the agent, turn 3");
  assert.equal(words.note, '"dead end: the callers do not build the key, the…"');
  const el = document.createElement("div");
  render(walkLineTemplate({ edit: walkEdits(LIST)[0], index: 0, total: 3 }), el);
  assert.match(el.textContent, /^Model's view · after edit 1 of 3 · the user, turn 3 · "old plan, replaced in turn 6"‹›ListEverything$/);
  assert.equal(el.querySelector('[data-llm-act="prev"]').disabled, true, "‹ at the first edit");
  assert.equal(el.querySelector('[data-llm-act="next"]').disabled, false);
});

test("applyStep: the forms of later edits go back to the original; chi's stubs stay; null: the view as it is now", () => {
  const history = page();
  const orders = new Map([["b1", 1], ["b2", 2], ["b3", 3]]);
  applyStep(history, 1, orders);
  const later = () => [...history.querySelectorAll(`.${LATER}`)].map((el) => el.dataset.edit || el.className.split(" ")[0]);
  assert.deepEqual(later(), ["b2", "b3", "gen", "b3"], "b2's stub, b3's note and its left-out step");
  assert.ok(!history.querySelector(".bubble.output").classList.contains(LATER), "edit 1, applied");
  applyStep(history, 2, orders);
  assert.deepEqual(later(), ["b3", "gen", "b3"]);
  applyStep(history, 0, orders);
  assert.ok(history.querySelector(".bubble.output").classList.contains(LATER), "before edit 1: the answer as it was");
  assert.ok(!history.querySelector(".activity-row[data-tool-id=t8] .llm-form").classList.contains(LATER), "chi's stub: at every step");
  applyStep(history, null, orders);
  assert.deepEqual(later(), []);
  history.remove();
});

test("editPlace: the part its form is in, a dropped step's note's row, then what its items name", () => {
  const history = page();
  const [b1, b2, b3] = walkEdits(LIST);
  assert.equal(editPlace(history, b1), history.querySelector(".bubble.output"));
  assert.equal(editPlace(history, b2).dataset.toolId, "t7");
  assert.equal(editPlace(history, b3).dataset.toolId, "t9a", "a dropped step: the row that carries its note");
  history.querySelector(".llm-added").remove();
  assert.equal(editPlace(history, b3), history.querySelector(".bubble.user"), "no note: its turn's opening");
  assert.equal(editPlace(history, { id: "b9", items: [{ kind: "message", ref: "#4:aa11" }] }), history.querySelector(".bubble.user"), "by ref");
  assert.equal(editPlace(history, { id: "b9", items: [] }), null);
  history.remove();
});

test("the walk: Show in the conversation switches to the Model's view at the edit, ‹ › step, a view chosen by hand ends it", async () => {
  const history = page();
  const shown = [];
  let lines = 0;
  const view = {
    show: (v) => { shown.push(v); walk.viewChosen(); return Promise.resolve(); },
    drawLine: () => { lines += 1; },
  };
  const walk = createEditsWalk({ historyEl: history, view });
  assert.equal(await walk.start("b2", LIST), true);
  assert.deepEqual(shown, ["model"]);
  assert.ok(walk.walking(), "the walk's own switch doesn't end it");
  assert.ok(document.body.classList.contains(BODY_CLASS));
  assert.equal(history.querySelector(`.${RING}`).dataset.toolId, "t7", "its place ringed");
  assert.ok(history.querySelector(".turn-work").open && history.querySelectorAll("details.gen")[0].open, "what hid it opened");
  assert.equal(walk.line().edit.id, "b2");
  assert.ok(lines > 0);
  walk.step(1);
  assert.equal(walk.line().edit.id, "b3");
  walk.step(1);
  assert.equal(walk.line().edit.id, "b3", "› stops at the last edit (the view as it is now)");
  walk.step(-1);
  walk.step(-1);
  assert.equal(walk.line().edit.id, "b1");
  assert.ok(!history.querySelector(".bubble.output").classList.contains(LATER));
  assert.ok(history.querySelector(".activity-row .llm-form[data-edit=b2]").classList.contains(LATER));
  assert.equal(await walk.start("nope", LIST), false);
  walk.viewChosen();
  assert.equal(walk.walking(), false);
  assert.equal(walk.line(), null);
  assert.equal(history.querySelectorAll(`.${LATER}, .${RING}`).length, 0);
  assert.ok(!document.body.classList.contains(BODY_CLASS));
  history.remove();
});

test("the walk to chi's drop of a revised answer (messages-edit P6) unfolds the superseded turn that hides it", async () => {
  const history = document.createElement("div");
  history.id = "history";
  history.innerHTML = `
    <button type="button" class="stack-stub" data-stack-stub="v1" aria-expanded="false">v1 · superseded by v2</button>
    <div class="bubble user stack-hidden" data-stack-of="v1" data-turn-id="v1">write the ticket</div>
    <div class="bubble output llm-edited stack-hidden" data-stack-of="v1" data-ref="#2:ab12">PROJ-1: a long draft<div class="llm-form" data-edit="b7" data-order="1">(dropped by chi: revised in turn 2)</div></div>
    <div class="bubble user" data-turn-id="v2" data-revises="v1">shorter</div>
    <div class="bubble output" data-ref="#4:cd34">PROJ-1: shorter</div>`;
  document.body.appendChild(history);
  const list = { turns: [{ turn: 2, edits: [{ id: "b7", order: 1, who: "chi", turn: 2, note: "revised in turn 2", items: [{ kind: "answer", ref: "#2:ab12" }] }] }] };
  const walk = createEditsWalk({ historyEl: history, view: { show: () => Promise.resolve(), drawLine: () => {} } });

  assert.equal(await walk.start("b7", list), true);
  const old = history.querySelector("[data-ref='#2:ab12']");
  assert.ok(old.classList.contains(RING), "the old answer ringed");
  assert.ok(!old.classList.contains("stack-hidden"), "its turn shown");
  assert.ok(!history.querySelector(".bubble.user[data-turn-id=v1]").classList.contains("stack-hidden"));
  assert.ok(history.querySelector(".stack-stub").classList.contains("open"), "the stub opened (not saved)");
  walk.end();
  history.remove();
});
