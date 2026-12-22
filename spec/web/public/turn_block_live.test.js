import { htmlOf, markupOf } from "./dom_shim.js";
import test from "node:test";
import assert from "node:assert/strict";
import { createTurnBlock, stepTemplate } from "../../../lib/samagotchi/web/public/turn_block.js";
import { toolRowTemplate } from "../../../lib/samagotchi/web/public/turn_html.js";
import { render } from "../../../lib/samagotchi/web/public/vendor/lit-html.js";
import { answerRefsOf } from "../../../lib/samagotchi/web/public/answer_refs.js";

// A live turn block on the stage's seams (stage_view.js): the block in a
// host (the cloud), the answer in its own slot (a plain turn's block goes),
// newest step first.
function liveBlock(opts = {}) {
  const historyEl = document.createElement("div");
  const host = document.createElement("div");
  const answer = document.createElement("div");
  const turnBlock = createTurnBlock({
    historyEl,
    isNearBottom: () => false,
    follow: () => {},
    sawText: () => {},
    sessionId: () => "s1",
    blockHost: (el) => host.appendChild(el),
    placeAnswer: (pieces, { plain, blockEl }) => {
      if (plain) blockEl.remove();
      answer.append(...pieces);
    },
    ...opts,
  });
  return { turnBlock, host, answer };
}

// A live block's markup without its rows' place stamps (data-at): turn_block.js
// stamps a row where it makes it; a reload's rows get theirs from
// stampHistory (working_set_view.js), not from the row's template.
const unstamped = (markup) => markup.replace(/ data-at="[^"]*"/g, "");

// A step's markup as stepTemplate draws it with a reload's defaults.
function reloadStepHtml(gen, rows = []) {
  const frag = document.createDocumentFragment();
  const items = rows.length ? [document.createRange().createContextualFragment(rows.map((r) => markupOf(toolRowTemplate(r))).join(""))] : [];
  render(stepTemplate(gen, { items }), frag);
  return htmlOf(frag);
}

function stepOne(turnBlock) {
  turnBlock.turnStarted({ prompt: "p" });
  turnBlock.generationStarted({ iteration: 1 });
  turnBlock.chunk({ thinking: "First a plan. Then a check.", iteration: 1 });
  turnBlock.chunk({ text: "Let me check.", iteration: 1 });
  turnBlock.flush();
  turnBlock.generationCompleted();
  turnBlock.toolStarted({ iteration: 1, call_index: 1, tool: "read", params: 'path="R.md"' });
  turnBlock.toolCompleted({ iteration: 1, call_index: 1, tool: "read", status: "ok", output: "[read]\nok" });
}

test("createTurnBlock: a closed live step is the reload's markup for the same gen", () => {
  const { turnBlock } = liveBlock();
  stepOne(turnBlock);
  turnBlock.generationStarted({ iteration: 2 });
  const { turn } = turnBlock.current();
  const gen = turn.gens[0];
  const live = unstamped(htmlOf(turnBlock.step(0).el.cloneNode(true)));
  assert.equal(live, reloadStepHtml(gen, gen.tools));
  assert.match(live, /^<details class="gen"><summary class="repeats">/);
  assert.match(live, /<details class="thinking"><summary>thinking<\/summary><div class="thinking-body">First a plan\. Then a check\.<\/div><\/details><div class="gen-text">Let me check\.<\/div>/);
});

test("createTurnBlock: a live step is open, 'step N', its narration streaming; no empty narration element without text", () => {
  const { turnBlock } = liveBlock();
  turnBlock.turnStarted({});
  turnBlock.generationStarted({ iteration: 1 });
  const el = turnBlock.step(0).el;
  assert.equal(el.className, "gen live");
  assert.equal(el.open, true);
  assert.equal(el.querySelector(":scope > summary").textContent, "step 1");
  assert.ok(el.querySelector(".gen-text") === null);
  turnBlock.chunk({ text: "One. Two", iteration: 1 });
  turnBlock.flush();
  assert.deepEqual([...el.querySelectorAll(".gen-text.streaming .narration .sentence")].map((s) => s.textContent), ["One."]);
});

test("createTurnBlock: a thinking-only step closes unwrapped (one 'thinking'); with text or tools it keeps its wrap", () => {
  const { turnBlock } = liveBlock();
  turnBlock.turnStarted({});
  turnBlock.generationStarted({ iteration: 1 });
  turnBlock.chunk({ thinking: "Only thinking here.", iteration: 1 });
  turnBlock.flush();
  assert.ok(turnBlock.step(0).thinkingWrap, "wrapped while live");
  turnBlock.generationStarted({ iteration: 2 });
  const closed = turnBlock.step(0).el;
  assert.equal(turnBlock.step(0).thinkingWrap, null);
  assert.ok(closed.querySelector(":scope > .thinking-body"));
  assert.equal(closed.querySelector(":scope > summary").textContent, "thinking");

  const other = liveBlock().turnBlock;
  stepOne(other);
  other.generationStarted({ iteration: 2 });
  assert.ok(other.step(0).thinkingWrap, "a step with text and a call keeps its wrap");
});

test("createTurnBlock: a hand-opened thinking wrap stays open across re-renders and the step's close", () => {
  const { turnBlock } = liveBlock();
  turnBlock.turnStarted({});
  turnBlock.generationStarted({ iteration: 1 });
  turnBlock.chunk({ thinking: "A first thought. ", iteration: 1 });
  turnBlock.flush();
  const wrap = turnBlock.step(0).thinkingWrap;
  wrap.querySelector(":scope > summary").click();
  assert.equal(wrap.open, true);
  turnBlock.chunk({ thinking: "A second thought.", text: "Done here.", iteration: 1 });
  turnBlock.flush();
  turnBlock.toolStarted({ iteration: 1, call_index: 1, tool: "read", params: "x" });
  turnBlock.generationStarted({ iteration: 2 });
  assert.equal(turnBlock.step(0).thinkingWrap, wrap, "the same element");
  assert.equal(wrap.open, true);
  assert.equal(wrap.querySelector(".thinking-body").textContent, "A first thought. A second thought.");
  // A later step's wrap starts closed (a peek is per step).
  turnBlock.chunk({ thinking: "Next.", iteration: 2 });
  turnBlock.flush();
  assert.equal(turnBlock.step(1).thinkingWrap.open, false);
});

test("createTurnBlock: the thinking streams into one text node (a selection in it survives)", () => {
  const { turnBlock } = liveBlock();
  turnBlock.turnStarted({});
  turnBlock.generationStarted({ iteration: 1 });
  turnBlock.chunk({ thinking: "abc", iteration: 1 });
  turnBlock.flush();
  const body = turnBlock.step(0).thinkingWrap.querySelector(".thinking-body");
  const node = [...body.childNodes].find((n) => n.nodeType === 3);
  turnBlock.chunk({ thinking: "def", iteration: 1 });
  turnBlock.flush();
  assert.equal(node.data, "abcdef");
  assert.equal([...body.childNodes].filter((n) => n.nodeType === 3).length, 1);
});

// P3 (c2): a finished turn's block is its outline, the same live as on a
// reload (turn_block.js outlineBlock on turn_model.js outlineRuns).
function narratedTurn(turnBlock) {
  stepOne(turnBlock);
  turnBlock.generationStarted({ iteration: 2 });
  turnBlock.toolStarted({ iteration: 2, call_index: 1, tool: "read", params: 'path="A.md"' });
  turnBlock.toolCompleted({ iteration: 2, call_index: 1, tool: "read", status: "ok", output: "ok" });
  turnBlock.generationStarted({ iteration: 3 });
  turnBlock.chunk({ thinking: "Hmm.", iteration: 3 });
  turnBlock.generationCompleted();
  turnBlock.generationStarted({ iteration: 4 });
  turnBlock.chunk({ text: "Middle note: switching to dev.", iteration: 4 });
  turnBlock.flush();
  turnBlock.generationCompleted();
  turnBlock.toolStarted({ iteration: 4, call_index: 1, tool: "edit", params: 'path="B.md"' });
  turnBlock.toolCompleted({ iteration: 4, call_index: 1, tool: "edit", status: "ok", output: "ok" });
  turnBlock.generationStarted({ iteration: 5 });
  turnBlock.chunk({ text: "Done.", iteration: 5 });
  turnBlock.flush();
  turnBlock.generationCompleted();
  turnBlock.turnEnded({ kind: "completed" });
  return turnBlock.current().blockEl;
}

test("createTurnBlock: a completed turn's answer bubble carries its turn id (data-answer-turn), as a reload's; a canceled one's partial text doesn't", () => {
  const ended = (kind) => {
    const { turnBlock, answer } = liveBlock();
    turnBlock.turnStarted({ prompt: "p" });
    turnBlock.generationStarted({ iteration: 1 });
    turnBlock.chunk({ text: "Done.", iteration: 1 });
    turnBlock.flush();
    turnBlock.generationCompleted();
    turnBlock.turnEnded({ kind, turnId: "T9" });
    return answer.querySelector(".bubble.output");
  };
  assert.equal(ended("completed").dataset.answerTurn, "T9");
  assert.equal(ended("canceled").dataset.answerTurn, undefined);
});

// The block's children as the outline reads: a step's class and head, a fold's text.
const outlineOf = (block) => [...block.children].filter((el) => !el.matches("summary")).map((el) =>
  el.matches(".outline-fold") ? `fold ${el.textContent}` : `${el.className} ${el.querySelector(":scope > summary").textContent.split(" · ")[0]}`);

test("createTurnBlock: the block's summary line holds its count in .turn-steps, kept up to date", () => {
  const { turnBlock } = liveBlock();
  stepOne(turnBlock);
  const steps = turnBlock.current().blockEl.querySelector(":scope > summary > .tw-sum > .turn-steps");
  assert.match(steps.textContent, /^working · 1 step/);
  turnBlock.turnEnded({ kind: "canceled" });
  assert.match(steps.textContent, /^1 step/);
});

test("createTurnBlock: a canceled or failed turn with narrated steps stays open; with none said it closes", () => {
  for (const kind of ["canceled", "failed"]) {
    const { turnBlock } = liveBlock();
    stepOne(turnBlock);
    turnBlock.generationStarted({ iteration: 2 });
    turnBlock.toolStarted({ iteration: 2, call_index: 1, tool: "read", params: 'path="A.md"' });
    turnBlock.toolCompleted({ iteration: 2, call_index: 1, tool: "read", status: "ok", output: "ok" });
    turnBlock.turnEnded({ kind });
    assert.equal(turnBlock.current().blockEl.open, true, kind);
  }
  const { turnBlock } = liveBlock();
  turnBlock.turnStarted({ prompt: "p" });
  turnBlock.generationStarted({ iteration: 1 });
  turnBlock.toolStarted({ iteration: 1, call_index: 1, tool: "read", params: 'path="A.md"' });
  turnBlock.toolCompleted({ iteration: 1, call_index: 1, tool: "read", status: "ok", output: "ok" });
  turnBlock.turnEnded({ kind: "canceled" });
  assert.equal(turnBlock.current().blockEl.open, false);
});

test("createTurnBlock: a finished turn with narrated steps is its outline, closed, tool-only steps folded", () => {
  const { turnBlock } = liveBlock();
  const block = narratedTurn(turnBlock);
  assert.equal(block.open, false);
  assert.ok(block.classList.contains("outline"));
  assert.deepEqual(outlineOf(block), [
    "gen Let me check.", "fold 2 steps", "gen folded working with read", "gen folded thinking", "gen Middle note: switching to dev.",
  ]);
  // The fold shows its steps and hides them again.
  const fold = block.querySelector(".outline-fold");
  fold.click();
  assert.equal(fold.getAttribute("aria-expanded"), "true");
  assert.equal(block.querySelectorAll(".gen.folded.unfolded").length, 2);
  fold.click();
  assert.equal(block.querySelectorAll(".gen.folded.unfolded").length, 0);
});

test("createTurnBlock: the newest step is on top while the turn runs, the finished outline is chronological", () => {
  const { turnBlock } = liveBlock();
  stepOne(turnBlock);
  turnBlock.generationStarted({ iteration: 2 });
  const steps = () => [...turnBlock.current().blockEl.querySelectorAll(":scope > details.gen")];
  assert.ok(steps()[0] === turnBlock.step(1).el, "the live step first");
  assert.ok(steps()[1] === turnBlock.step(0).el);
  const block = narratedTurn(liveBlock().turnBlock);
  assert.deepEqual(outlineOf(block), [
    "gen Let me check.", "fold 2 steps", "gen folded working with read", "gen folded thinking", "gen Middle note: switching to dev.",
  ]);
});

test("createTurnBlock: a finished turn whose steps said nothing closes as before (no outline)", () => {
  const { turnBlock } = liveBlock();
  turnBlock.turnStarted({ prompt: "p" });
  turnBlock.generationStarted({ iteration: 1 });
  turnBlock.toolStarted({ iteration: 1, call_index: 1, tool: "read", params: 'path="R.md"' });
  turnBlock.toolCompleted({ iteration: 1, call_index: 1, tool: "read", status: "ok", output: "ok" });
  turnBlock.generationStarted({ iteration: 2 });
  turnBlock.chunk({ text: "Done.", iteration: 2 });
  turnBlock.flush();
  turnBlock.generationCompleted();
  turnBlock.turnEnded({ kind: "completed" });
  const { blockEl } = turnBlock.current();
  assert.equal(blockEl.open, false);
  assert.equal(blockEl.classList.contains("outline"), false);
  assert.equal(blockEl.querySelectorAll(".outline-fold").length, 0);
});

test("createTurnBlock: a ref's reveal (show in turn) on a row in a folded step unfolds its run", () => {
  const { turnBlock } = liveBlock();
  const block = narratedTurn(turnBlock);
  const row = block.querySelector(".gen.folded .activity-row");
  row.dispatchEvent(new window.CustomEvent("ref:reveal", { bubbles: true }));
  assert.equal(block.querySelectorAll(".gen.folded.unfolded").length, 2);
  assert.equal(block.querySelector(".outline-fold").getAttribute("aria-expanded"), "true");
  // Again: it stays unfolded (a reveal never folds).
  row.dispatchEvent(new window.CustomEvent("ref:reveal", { bubbles: true }));
  assert.equal(block.querySelectorAll(".gen.folded.unfolded").length, 2);
});

// A row whose command the user switched to raw and whose diff they opened.
function editedRow(turnBlock) {
  const steps = [{ text: "ruby a.rb" }, { op: "&&", text: "git diff" }];
  turnBlock.turnStarted({ prompt: "p" });
  turnBlock.generationStarted({ iteration: 1 });
  turnBlock.toolStarted({ iteration: 1, call_index: 1, tool: "execute", params: 'command="ruby a.rb && git diff"', title: "ruby a.rb",
    view: { command: "ruby a.rb && git diff", steps } });
  const done = { iteration: 1, call_index: 1, tool: "execute", output: "[execute]\nok", diff: { text: "@@ -1 +1 @@\n-a\n+b", added: 1, removed: 1 },
    activity: { status: "ok", params: 'command="ruby a.rb && git diff"', title: "ruby a.rb" } };
  turnBlock.toolCompleted(done);
  return done;
}

test("createTurnBlock: a live row drawn again keeps its elements, the raw command and the diff the user opened", () => {
  const { turnBlock } = liveBlock();
  const done = editedRow(turnBlock);
  const row = turnBlock.step(0).el.querySelector(".activity-row");
  const [title, command, diff, mark] = [".activity-params", ".activity-command", ".activity-diff", ".activity-status"].map((s) => row.querySelector(s));
  row.querySelector(".activity-command-raw input").checked = true;
  diff.open = true;
  // The same call's result again (a re-dispatched event), its output changed.
  turnBlock.toolCompleted({ ...done, output: "[execute]\nok again", duration_ms: 1500 });
  assert.equal(turnBlock.step(0).el.querySelector(".activity-row"), row);
  // Booleans: a failed deepEqual over happy-dom elements takes minutes to print.
  assert.deepEqual([".activity-params", ".activity-command", ".activity-diff", ".activity-status"].map((s, i) => row.querySelector(s) === [title, command, diff, mark][i]), [true, true, true, true]);
  assert.equal(row.querySelector(".activity-command-raw input").checked, true);
  assert.equal(diff.open, true);
  assert.equal(row.querySelector(".activity-output").textContent, "ok again");
  assert.equal(row.querySelector(".activity-duration").textContent, "1.5s");
});

test("createTurnBlock: a live row is the reloaded row's markup", () => {
  const { turnBlock } = liveBlock();
  editedRow(turnBlock);
  const { turn } = turnBlock.current();
  const row = turn.gens[0].tools[0];
  assert.equal(unstamped(htmlOf(turnBlock.step(0).el.querySelector(".activity-row"))), markupOf(toolRowTemplate(row)));
});

test("createTurnBlock: a running task_wait's row has its stop-task button after its title, the same one across redraws, gone once done", () => {
  const taskStop = { target: (row) => (row.status === "running" && row.tool === "task_wait" ? "t1" : null), busy: () => false, stop: () => Promise.resolve() };
  const { turnBlock } = liveBlock({ taskStop });
  turnBlock.turnStarted({ prompt: "p" });
  turnBlock.generationStarted({ iteration: 1 });
  const started = { iteration: 1, call_index: 1, tool: "task_wait", params: 'task_id="t1"', title: "t1" };
  turnBlock.toolStarted(started);
  const row = turnBlock.step(0).el.querySelector(".activity-row");
  const btn = row.querySelector(".task-stop");
  assert.ok(btn.previousElementSibling === row.querySelector(".activity-params"));
  turnBlock.toolStarted(started);
  assert.ok(row.querySelector(".task-stop") === btn);
  turnBlock.toolCompleted({ iteration: 1, call_index: 1, tool: "task_wait", output: "[task_wait]\ndone", activity: { status: "ok", title: "t1" } });
  assert.ok(row.querySelector(".task-stop") === null);
});

test("createTurnBlock: a question's refs on the asking step go on its closed text (once), none on the others", () => {
  const refs = [{ match: "DEMO-123", kind: "issue", target: { id: "DEMO-123" }, actions: [] }];
  const { turnBlock } = liveBlock();
  turnBlock.turnStarted({ prompt: "p" });
  turnBlock.generationStarted({ iteration: 1 });
  turnBlock.chunk({ text: "Proceed with DEMO-123?", iteration: 1 });
  turnBlock.flush();
  turnBlock.generationCompleted();
  turnBlock.toolStarted({ iteration: 1, call_index: 1, tool: "ask_user_question", params: "" });
  turnBlock.questionRefs(refs);
  assert.equal(turnBlock.current().turn.gens[0].refs, refs);
  // Live: nothing on the step's text yet (the stage's asking slot pairs them).
  assert.equal(answerRefsOf(turnBlock.step(0).el.querySelector(":scope > .gen-text")), null);
  turnBlock.toolCompleted({ iteration: 1, call_index: 1, tool: "ask_user_question", status: "ok", output: "a" });
  turnBlock.generationStarted({ iteration: 2 });
  const text = turnBlock.step(0).el.querySelector(":scope > .gen-text");
  assert.equal(text.textContent, "Proceed with DEMO-123?");
  assert.deepEqual(answerRefsOf(text), refs);
  turnBlock.chunk({ text: "Reading.", iteration: 2 });
  turnBlock.flush();
  turnBlock.generationCompleted();
  turnBlock.toolStarted({ iteration: 2, call_index: 1, tool: "read", params: 'path="R.md"' });
  turnBlock.toolCompleted({ iteration: 2, call_index: 1, tool: "read", status: "ok", output: "ok" });
  turnBlock.generationStarted({ iteration: 3 });
  assert.equal(answerRefsOf(turnBlock.step(1).el.querySelector(":scope > .gen-text")), null);
});

// The flush's cadence on hand-run frames, a fake timer and a fake clock:
// +advance(ms)+ moves the clock and fires what is due; +frames.run()+ runs
// the frames requested so far.
function cadence(t, opts = {}) {
  let queue = [];
  let clock = 1000;
  t.mock.method(globalThis, "requestAnimationFrame", (fn) => { queue.push(fn); return queue.length; });
  t.mock.method(performance, "now", () => clock);
  t.mock.timers.enable({ apis: ["setTimeout"] });
  let changes = 0;
  const { turnBlock } = liveBlock({ onChange: () => { changes++; }, ...opts });
  turnBlock.turnStarted({});
  turnBlock.generationStarted({ iteration: 1 });
  const frames = {
    pending: () => queue.length,
    run() {
      const now = queue;
      queue = [];
      for (const fn of now) fn(clock);
    },
  };
  return {
    turnBlock,
    frames,
    changes: () => changes,
    advance(ms) {
      clock += ms;
      t.mock.timers.tick(ms);
    },
    say: (text) => turnBlock.chunk({ thinking: text, iteration: 1 }),
    // The chunks so far flushed: the interval's clock runs from here.
    flushed() {
      this.say("first. ");
      frames.run();
    },
  };
}

test("flush cadence: the first chunk is on the next frame, with no wait", (t) => {
  const c = cadence(t);
  c.say("first. ");
  assert.equal(c.frames.pending(), 1);
  c.say("second. ");
  assert.equal(c.frames.pending(), 1, "one frame for what comes before it");
});

test("flush cadence: chunks inside the interval wait for its end and share one frame, one onChange", (t) => {
  const c = cadence(t);
  c.flushed();
  const before = c.changes();
  c.say("a. ");
  c.advance(30);
  c.say("b. ");
  c.advance(30);
  c.say("c. ");
  c.advance(39);
  assert.equal(c.frames.pending(), 0, "99 ms: no frame yet");
  assert.equal(c.changes(), before, "a chunk alone doesn't refresh the stage");
  c.advance(1);
  assert.equal(c.frames.pending(), 1, "at the interval's end: a frame, not a flush (a hidden tab's flush pauses)");
  assert.equal(c.changes(), before);
  c.frames.run();
  assert.equal(c.changes(), before + 1);
  assert.equal(c.turnBlock.current().turn.gens[0].thinking, "first. a. b. c. ");
});

test("flush cadence: past the interval the next chunk is on the next frame again", (t) => {
  const c = cadence(t);
  c.flushed();
  c.advance(100);
  c.say("late. ");
  assert.equal(c.frames.pending(), 1);
});

test("flush cadence: a chunk that opens a step shows it at once, not at the flush", (t) => {
  const c = cadence(t);
  c.flushed();
  const before = c.changes();
  c.turnBlock.chunk({ text: "Next step.", iteration: 2 });
  assert.equal(c.changes(), before + 1);
  assert.ok(c.turnBlock.step(1), "the step's element is there");
});

test("flush cadence: reset drops the waiting timer", (t) => {
  const c = cadence(t);
  c.flushed();
  c.say("a. ");
  c.turnBlock.reset();
  c.advance(100);
  assert.equal(c.frames.pending(), 0);
});

test("flush cadence: a new turn's first chunk doesn't wait for the old turn's interval", (t) => {
  const c = cadence(t);
  c.flushed();
  c.turnBlock.turnStarted({});
  c.turnBlock.generationStarted({ iteration: 1 });
  c.say("again. ");
  assert.equal(c.frames.pending(), 1);
});

test("flush cadence: a turn's end drops the waiting timer and what it held", (t) => {
  const c = cadence(t);
  c.flushed();
  c.say("a. ");
  c.turnBlock.turnEnded({ kind: "completed" });
  c.advance(100);
  assert.equal(c.frames.pending(), 0, "no timer left");
  // Nothing left marked pending: a late chunk asks for a flush of its own.
  c.turnBlock.chunk({ text: "late", iteration: 1 });
  assert.equal(c.frames.pending(), 1);
});

test("flush cadence: a turn's end forgets the dirty steps, so its late frame doesn't count as a flush", (t) => {
  const c = cadence(t);
  c.turnBlock.chunk({ text: "Next step.", iteration: 2 }); // closes the first step
  c.say("first. "); // a late chunk for it, dirty and not the step the end closes; a frame requested
  c.turnBlock.turnEnded({ kind: "completed" });
  c.advance(100);
  c.frames.run(); // late, nothing left to write
  c.advance(1);
  c.turnBlock.chunk({ text: "late", iteration: 1 });
  assert.equal(c.frames.pending(), 1, "no wait: no flush wrote anything");
});

test("flush cadence: a direct flush takes the waiting timer with it", (t) => {
  const c = cadence(t);
  c.flushed();
  c.say("a. ");
  c.turnBlock.flush();
  c.advance(100);
  assert.equal(c.frames.pending(), 0);
});

test("flush cadence: a frame that runs while a timer waits takes the timer with it", (t) => {
  const c = cadence(t);
  c.say("first. ");
  c.turnBlock.flush(); // the frame it requested stays requested
  c.say("a. ");
  assert.equal(c.frames.pending(), 1, "the old frame only: the chunk took a timer");
  c.advance(20);
  c.frames.run();
  const changes = c.changes();
  c.advance(100);
  assert.equal(c.frames.pending(), 0, "no second frame from the timer");
  assert.equal(c.changes(), changes);
});

test("flush cadence: an empty late frame doesn't count as a flush, so the next first chunk has no wait", (t) => {
  const c = cadence(t);
  c.say("first. ");
  c.turnBlock.flush(); // at 1000; its frame still to come
  c.advance(150);
  c.frames.run(); // late, nothing to write
  c.advance(1);
  c.say("next. ");
  assert.equal(c.frames.pending(), 1, "the interval runs from the flush that wrote, 151 ms ago");
});

test("a finished block says how it ended and whose turn it was; its rows say their tool (objectives_moves.js reads them)", () => {
  const { turnBlock, host } = liveBlock();
  stepOne(turnBlock);
  turnBlock.turnEnded({ kind: "canceled" });
  const block = host.querySelector(".turn-work");
  assert.equal(block.dataset.end, "canceled");
  assert.equal(block.dataset.participant, undefined);
  assert.equal(block.querySelector(".activity-row").dataset.tool, "read");

  const other = liveBlock();
  other.turnBlock.turnStarted({ prompt: "p", author: "p:p_0001abcd" });
  other.turnBlock.toolStarted({ iteration: 1, call_index: 1, tool: "edit", params: 'path="a"' });
  other.turnBlock.turnEnded({ kind: "completed" });
  assert.equal(other.host.querySelector(".turn-work").dataset.participant, "1");
  assert.equal(other.host.querySelector(".turn-work").dataset.end, "completed");
});

test("a finished block stamps its tool calls (data-calls, the run line's \"N calls\"), all of them, before it is done", () => {
  const { turnBlock, host } = liveBlock();
  // The stamp is there when `done` lands (the history's observers settle on that class).
  const seen = [];
  stepOne(turnBlock);
  const block = host.querySelector(".turn-work");
  new window.MutationObserver(() => seen.push(block.classList.contains("done") ? block.dataset.calls : "not done"))
    .observe(block, { attributes: true, attributeFilter: ["class"] });
  turnBlock.generationStarted({ iteration: 2 });
  for (const [i, tool] of ["execute", "execute", "read"].entries()) {
    turnBlock.toolStarted({ iteration: 2, call_index: i + 1, tool, params: 'command="true"' });
    turnBlock.toolCompleted({ iteration: 2, call_index: i + 1, tool, status: i === 0 ? "error" : "ok", output: "x" });
  }
  assert.equal(block.dataset.calls, undefined, "not while it runs");
  turnBlock.turnEnded({ kind: "completed" });
  // Four calls, a failed one too: the summary says them as a tally, the stamp counts them.
  assert.equal(block.dataset.calls, "4");
  assert.equal(block.querySelector(".turn-steps").textContent, "2 steps · 4 tool calls · read ×2 · execute ×2");
  return Promise.resolve().then(() => assert.equal(seen.at(-1), "4"));
});

test("a live row is stamped with its place (step.row) where it is made, across steps; a late completion keeps it", () => {
  const { turnBlock } = liveBlock();
  turnBlock.turnStarted({ prompt: "p" });
  turnBlock.generationStarted({ iteration: 1 });
  turnBlock.toolStarted({ iteration: 1, call_index: 0, tool: "read", params: 'path="A.md"' });
  turnBlock.toolStarted({ iteration: 1, call_index: 1, tool: "read", params: 'path="B.md"' });
  turnBlock.generationStarted({ iteration: 2 });
  // A completion with no start seen makes its row: stamped too.
  turnBlock.toolCompleted({ iteration: 2, call_index: 0, tool: "read", status: "ok", output: "[read]\nok" });
  turnBlock.toolStarted({ iteration: 2, call_index: 1, tool: "read", params: 'path="C.md"' });
  const places = (i) => [...turnBlock.step(i).el.querySelectorAll(".activity-row")].map((r) => r.dataset.at);
  assert.deepEqual(places(0), ["0.0", "0.1"]);
  turnBlock.toolCompleted({ iteration: 1, call_index: 1, tool: "read", status: "ok", output: "[read]\nok" });
  assert.deepEqual(places(0), ["0.0", "0.1"]);
  assert.deepEqual(places(1), ["1.0", "1.1"]);
});

// messages-edit P4c: the selection bar's "Don't send" names a row and its step by the id its output is saved under.
test("a row is stamped with its output's tool id once an event carries it; a row without one gets none", () => {
  const { turnBlock } = liveBlock();
  turnBlock.turnStarted({ prompt: "p" });
  turnBlock.generationStarted({ iteration: 1 });
  // ToolRunner's started and completed events both carry it; a completion with no start seen makes its row.
  turnBlock.toolStarted({ iteration: 1, call_index: 0, tool: "read", params: 'path="A.md"', tool_id: "t41" });
  turnBlock.toolStarted({ iteration: 1, call_index: 1, tool: "read", params: 'path="B.md"' });
  turnBlock.toolCompleted({ iteration: 1, call_index: 2, tool: "read", status: "ok", output: "[read]\nok", tool_id: "t43" });
  const ids = () => [...turnBlock.step(0).el.querySelectorAll(".activity-row")].map((r) => r.dataset.toolId);
  assert.deepEqual(ids(), ["t41", undefined, "t43"]);
  turnBlock.toolCompleted({ iteration: 1, call_index: 0, tool: "read", status: "ok", output: "[read]\nok", tool_id: "t41" });
  assert.deepEqual(ids(), ["t41", undefined, "t43"]);
});

test("a too long request asked again keeps its step's ✂ row and drops what it had streamed", () => {
  const { turnBlock, host } = liveBlock();
  turnBlock.turnStarted({ prompt: "p" });
  turnBlock.generationStarted({ iteration: 1 });
  turnBlock.chunk({ thinking: "Half an answer. And", iteration: 1 });
  turnBlock.flush();
  assert.match(host.textContent, /Half an answer\./);
  turnBlock.notice({ line: "✂ stubbed 1 stale read · frees ~640 tokens (after a context overflow)" });
  turnBlock.generationRestarted({ iteration: 1, restarted: true, reason: "context_overflow" });

  assert.match(host.textContent, /✂ stubbed 1 stale read/);
  assert.doesNotMatch(host.textContent, /Half an answer/);

  turnBlock.chunk({ thinking: "The whole one. And", iteration: 1 });
  turnBlock.flush();
  assert.match(host.textContent, /The whole one\./);
  assert.match(host.textContent, /✂ stubbed 1 stale read/);
});
