// A finished turn's steps block in a run line (agent_runs.js, the steps
// kind; fold-levels Build 3): a finished, completed block in a run with
// anything else is the segment "N calls" (turn_block.js data-calls), its own
// row under the line as today (footprint and all, one tap deeper); a block
// alone, a cancelled, failed or running one stays as it is.
import "./dom_shim.js";
import test from "node:test";
import assert from "node:assert/strict";

for (const k of ["MutationObserver", "localStorage"]) {
  if (!(k in globalThis)) globalThis[k] = window[k];
}

const { FOLD_PREFIX, installAnswerFold } = await import("../../../lib/samagotchi/web/public/answer_fold.js");
const { installAgentRuns, segments } = await import("../../../lib/samagotchi/web/public/agent_runs.js");
const { revealInHistory } = await import("../../../lib/samagotchi/web/public/history_reveal.js");
const { installReviseStacks } = await import("../../../lib/samagotchi/web/public/revise_stack.js");
const { showRow } = await import("../../../lib/samagotchi/web/public/refs.js");
const { turnHistoryNodes } = await import("../../../lib/samagotchi/web/public/turn_block.js");
const { normalizeTiming } = await import("../../../lib/samagotchi/web/public/timing.js");
const { elementOf, noteBubbleTemplate, userBubbleTemplate } = await import("../../../lib/samagotchi/web/public/turn_html.js");
const { drawnHistory } = await import("./drawn_history.js");

const tick = () => new Promise((resolve) => setTimeout(resolve, 0));

function clearFolds() {
  for (let i = localStorage.length - 1; i >= 0; i--) {
    const key = localStorage.key(i);
    if (key?.startsWith(FOLD_PREFIX)) localStorage.removeItem(key);
  }
}

// The page as app.js installs it (answer_fold.js, then this owner).
function page() {
  const history = document.createElement("div");
  history.id = "history";
  document.body.append(history);
  installAnswerFold({ historyEl: history, sessionId: () => "s1", projectRoot: () => "/p", motion: () => false });
  installAgentRuns({ historyEl: history, sessionId: () => "s1", projectRoot: () => "/p", motion: () => false });
  return history;
}

// A steps block as turn_block.js leaves it: done, how it ended, its calls
// stamped; its summary line holds the working set's footprint (a memory's
// step tag) before its count. +done+ false: still running.
function block({ calls = 2, end = "completed", done = true, turn = 2, participant = false } = {}) {
  const el = document.createElement("details");
  el.className = done ? "turn-work done" : "turn-work";
  if (done) {
    el.dataset.end = end;
    el.dataset.calls = String(calls);
  }
  if (participant) el.dataset.participant = "1";
  el.dataset.turn = String(turn);
  el.innerHTML = `<summary><span class="tw-sum"><span class="ws-foot" data-ws-turn="${turn}" tabindex="0"><span class="w">touched README.md · ◆ style</span> <button type="button" class="ws-step p" data-ws="jump" data-at="${turn}.0.1">s1</button></span><span class="turn-steps">1 step · ${calls} tool call${calls === 1 ? "" : "s"}</span></span></summary>`
    + `<details class="gen"><summary>Checking.</summary><div class="activity-body"><div class="activity-row" data-at="0.0">read README.md</div><div class="activity-row" data-at="0.1">memory_read style</div></div></details>`;
  return el;
}

const REPORT = "session: 6f2ec1d6-41b0-4c50-8fd8-83a43e56d0d9\nstatus: answered\n---\nThe guard is added.";
// A report that opens its wake turn (its turn id: keyed).
const report = (turnId = "T3") => elementOf(userBubbleTemplate({ content: REPORT, source: "delegate_report", turn_id: turnId }, { label: "delegate report" }));
// A peer's answer; +turnStart+: it opens a wake turn.
const peer = ({ serial = 4, turnStart = false, verdict = "CHANGES" } = {}) => elementOf(noteBubbleTemplate({
  content: "[PEER MESSAGE from Claude]\nThe route misses a 404.\n[END PEER MESSAGE]", label: "note from claude", turn_start: turnStart,
  turn_id: turnStart ? `P${serial}` : undefined, at: "2026-11-28T10:00:00Z",
  peer: { peer: "claude", label: "Claude", summary: `phase A: VERDICT ${verdict}`, serial, verdict, box: "inbox", inline: true },
}));
const markup = (html) => {
  const el = document.createElement("div");
  el.innerHTML = html;
  return el.firstElementChild;
};
const notice = (text = "check-in: 50 tool calls") => markup(`<div class="bubble hook-notice">${text}</div>`);
const answer = (text = "The first child is done.") => markup(`<div class="bubble output">${text}</div>`);
const timing = () => markup('<div class="turn-timing">turn 3 · 8.1s</div>');
const prompt = (id = "T1") => markup(`<div class="bubble user" data-turn-id="${id}" data-copy-source="p">p</div>`);
const gap = () => markup('<div class="time-gap" role="separator">── 14:32 · 47 min later ──</div>');

const lines = (history) => [...history.querySelectorAll(":scope > .agent-line")];
const words = (line) => [...line.querySelectorAll(".qn-seg")].map((b) => b.textContent);
const hidden = (el) => el.classList.contains("quiet-hidden");

test("segments: a calls segment sums its blocks' stamped calls, after the reports and peers, before the notes", () => {
  const items = [notice(), block({ calls: 1 }), report(), block({ calls: 3 }), peer()];
  assert.deepEqual(segments(items).map((s) => [s.key, s.label]),
    [["report", "1 report"], ["peer:Claude", "Claude: changes"], ["calls", "4 calls"], ["notes", "1 note"]]);
  assert.equal(segments([block({ calls: 1 }), notice()])[0].label, "1 call");
});

test("the report-woken turn: one line with its calls; the block is the calls segment's row as today, footprint and all", async () => {
  clearFolds();
  const history = page();
  const steps = block();
  // Live order: the block before the report's row (the plan's found-not-fixed).
  history.append(notice(), peer(), steps, report(), answer(), timing());
  await tick();
  const [line] = lines(history);
  assert.deepEqual(words(line), ["1 report", "Claude: changes", "2 calls", "1 note"]);
  assert.ok(hidden(steps), "behind the closed line");
  assert.ok(!history.querySelector(".bubble.output").classList.contains("quiet-hidden"), "chi's answer stays open");
  // One tap on "2 calls": the block shows under the line, closed, as it is
  // outside one (its summary line, the footprint in it).
  line.querySelector('[data-seg="calls"]').click();
  assert.equal(line.querySelector('[data-seg="calls"]').getAttribute("aria-expanded"), "true");
  assert.ok(!hidden(steps) && steps.classList.contains("in-line"));
  assert.equal(steps.open, false);
  assert.equal(steps.querySelector(":scope > summary > .tw-sum > .ws-foot").textContent, "touched README.md · ◆ style s1");
  assert.equal(steps.querySelector(":scope > summary .turn-steps").textContent, "1 step · 2 tool calls");
  // Another segment hides it again (one segment at a time).
  line.querySelector('[data-seg="report"]').click();
  assert.ok(hidden(steps));
  line.querySelector('[data-seg="report"]').click();
  assert.equal(line.dataset.open, undefined);
  // The reload's order (the report before the block): the same line.
  history.remove();
  const again = page();
  const reloaded = block();
  again.append(notice(), peer(), report(), reloaded, answer(), timing());
  await tick();
  assert.deepEqual(lines(again).map(words), [["1 report", "Claude: changes", "2 calls", "1 note"]]);
  assert.ok(hidden(reloaded));
  again.remove();
});

test("a block alone keeps today's look: a typed turn, and a run of blocks only; it never gets the line's classes", async () => {
  const history = page();
  const typed = block();
  history.append(prompt("T1"), typed, answer(), timing());
  // Two blocks side by side (a turn with no answer, then another): still no line.
  const a = block({ calls: 1 });
  const b = block({ calls: 3 });
  history.append(prompt("T2"), a, timing(), b, answer());
  await tick();
  assert.equal(lines(history).length, 0);
  assert.equal(history.querySelectorAll(".quiet-notes").length, 0);
  for (const el of [typed, a, b]) assert.ok(!hidden(el) && !el.classList.contains("in-line"));
  history.remove();
});

test("a typed turn's block next to notices or a steer row keeps today's row (owner decision (b)): the notes get today's notes row", async () => {
  const history = page();
  const steps = block({ calls: 6 });
  const steer = markup('<div class="bubble steer-row">btw: also the docs</div>');
  history.append(prompt("T1"), notice("x: before"), steps, notice("check-in: the turn ended"), steer, answer(), timing());
  await tick();
  assert.equal(lines(history).length, 0);
  assert.ok(!hidden(steps) && !steps.classList.contains("in-line"));
  // The block cuts the notes: one row before it, one after it.
  const rows = [...history.querySelectorAll(":scope > .quiet-notes")];
  assert.equal(rows.length, 2);
  assert.equal(rows[0].nextElementSibling.nextElementSibling, steps);
  assert.equal(steps.nextElementSibling, rows[1]);
  history.remove();
});

test("an objectives line after a block is passed over: on view, the run not split, the same line with or without it", async () => {
  for (const cls of ["obj-moves", "obj-nomove"]) {
    const history = page();
    const steps = block();
    const moves = markup(`<div class="${cls}">O1 moved to progress</div>`);
    // Live order: the block, its objectives line, then the report's row.
    history.append(notice(), peer(), steps, moves, report(), answer());
    await tick();
    assert.deepEqual(lines(history).map(words), [["1 report", "Claude: changes", "2 calls", "1 note"]], cls);
    assert.ok(!hidden(moves), cls);
    assert.ok(hidden(steps), cls);
    history.remove();
  }
});

test("a cancelled, a failed and a running block stay out of the line and visible; a running one joins when it ends completed", async () => {
  for (const end of ["canceled", "failed"]) {
    const history = page();
    const steps = block({ end });
    history.append(notice(), peer(), steps, notice("after"), answer());
    await tick();
    // The block ends the run: the line before it, the notice after it its own notes row.
    assert.deepEqual(lines(history).map(words), [["Claude: changes", "1 note"]], end);
    assert.ok(!hidden(steps) && !steps.classList.contains("in-line"), end);
    assert.equal(steps.previousElementSibling.matches(".bubble.note.peer-answer"), true, end);
    history.remove();
  }
  // A running turn opened in the history mid-turn (stage_asking.js openTurn
  // marks its block data-opened-turn): out of the line at its end too; it
  // joins at the hand-off (stage_handoff.js drops the mark).
  const history = page();
  const running = block({ done: false });
  running.dataset.openedTurn = "";
  history.append(peer({ turnStart: true }), running);
  await tick();
  assert.equal(lines(history).length, 0);
  assert.ok(!hidden(running));
  running.dataset.calls = "1";
  running.dataset.end = "completed";
  running.classList.add("done");
  await tick();
  assert.equal(lines(history).length, 0, "ended, not handed off yet");
  assert.ok(!hidden(running));
  delete running.dataset.openedTurn;
  await tick();
  assert.deepEqual(lines(history).map(words), [["Claude: changes", "1 call"]]);
  assert.ok(hidden(running));
  history.remove();
});

test("several steps blocks in one run: one calls segment, its count their sum, every block under it", async () => {
  const history = page();
  const first = block({ calls: 2, turn: 2 });
  const second = block({ calls: 3, turn: 3 });
  history.append(report("T3"), first, timing(), peer({ turnStart: true }), second, answer());
  await tick();
  const [line] = lines(history);
  assert.deepEqual(words(line), ["1 report", "Claude: changes", "5 calls"]);
  line.querySelector('[data-seg="calls"]').click();
  assert.ok(!hidden(first) && !hidden(second));
  assert.ok(first.classList.contains("in-line") && second.classList.contains("in-line"));
  history.remove();
});

test("a turn a peer answer woke, with tool calls: the answer and its steps are one line, chi's answer open under it", async () => {
  const history = page();
  const steps = block({ calls: 1 });
  const said = answer("Noted the peer's answer.");
  history.append(prompt("T1"), answer("Sent."), timing(), peer({ turnStart: true }), steps, said, timing());
  await tick();
  assert.deepEqual(lines(history).map(words), [["Claude: changes", "1 call"]]);
  assert.ok(hidden(steps) && !hidden(said));
  history.remove();
});

test("a time divider inside the run splits it: each side its own line or row", async () => {
  const history = page();
  const steps = block();
  history.append(notice(), peer(), gap(), report(), steps, answer());
  await tick();
  assert.deepEqual(lines(history).map(words), [["Claude: changes", "1 note"], ["1 report", "2 calls"]]);
  assert.ok(hidden(steps));
  history.remove();
});

test("a jump behind a closed line: a step tag in the footprint, a row in a folded run of steps (the outline): calls opens, the row lands", async () => {
  clearFolds();
  // A real reloaded report-woken turn: a narrated step, then two tool-only
  // steps (the outline folds them), then the answer; a note before it.
  const items = [
    { role: "note", content: "2 links added", label: "source-links" },
    { role: "user", content: REPORT, source: "delegate_report", turn_id: "T1" },
    { role: "assistant", content: "Checking the report.", parts: { tools: [{ tool: "read", params: 'path="a"', output: "x" }] } },
    { role: "assistant", content: "", parts: { tools: [{ tool: "read", params: 'path="b"', output: "x" }] } },
    { role: "assistant", content: "", parts: { tools: [{ tool: "execute", params: 'command="ls"', output: "x" }] } },
    { role: "assistant", content: "Noted the report." },
  ];
  const { items: shown, drawings } = drawnHistory(items);
  const history = page();
  history.append(turnHistoryNodes(shown, normalizeTiming({ turn_records: [{ id: "T1", duration_ms: 900 }] }), { thumbs: () => "", drawings, workingSet: true }));
  await tick();
  const [line] = lines(history);
  const steps = history.querySelector(":scope > .turn-work");
  assert.deepEqual(words(line), ["1 report", "3 calls", "1 note"]);
  assert.equal(steps.dataset.calls, "3");
  assert.ok(hidden(steps) && steps.querySelector(".outline-fold"), "closed behind the line, its run of steps folded");
  // A row in the folded run (the working set's step tag goes through
  // refs.js showRow): the calls segment opens, the block, the run, the row flashes.
  const row = steps.querySelectorAll(".gen.folded .activity-row")[1];
  showRow(row, { behavior: "auto" });
  assert.equal(line.dataset.open, "calls");
  assert.ok(!hidden(steps) && steps.open);
  assert.ok(row.closest(".gen").classList.contains("unfolded"), "its run unfolded");
  assert.ok(row.classList.contains("ref-flash"));
  history.remove();

  // A step tag inside the footprint, the line closed (a jump to it, or to
  // the summary it sits in): the calls segment opens first.
  const again = page();
  const foot = block();
  again.append(notice(), report(), foot, answer());
  await tick();
  assert.ok(hidden(foot));
  revealInHistory(foot.querySelector(".ws-foot .ws-step"));
  assert.equal(lines(again)[0].dataset.open, "calls");
  assert.ok(!hidden(foot));
  // Open, a jump to a row of the shown block leaves the line as it is.
  revealInHistory(foot.querySelector(".activity-row"));
  assert.equal(lines(again)[0].dataset.open, "calls");
  again.remove();
});

test("Revise: a superseded version folded to its stub hides its line with its items; opened, the line is back", async () => {
  clearFolds();
  const history = page();
  // A typed turn whose merged report and steps make a line, then its revision.
  const turn = (id, revises) => {
    const opening = prompt(id);
    if (revises) opening.dataset.revises = revises;
    const merged = elementOf(userBubbleTemplate({ content: REPORT, source: "delegate_report" }, { label: "delegate report", state: "steered", lineKey: `${id}:input:2` }));
    const said = answer(`answer ${id}`);
    said.dataset.answerTurn = id;
    said.dataset.copySource = `answer ${id}`;
    history.append(opening, block(), merged, said, timing());
  };
  turn("T1");
  turn("T2", "T1");
  installReviseStacks({ historyEl: history, sessionId: () => "s1" });
  await tick();
  await tick();
  const [old, top] = lines(history);
  assert.deepEqual([old, top].map(words), [["1 report", "2 calls"], ["1 report", "2 calls"]]);
  assert.ok(hidden(old), "the folded version's line goes with its items");
  assert.ok(!hidden(top));
  // A jump into the folded version's steps (a step tag): its stub opens,
  // its line shows, the calls segment opens.
  const steps = history.querySelector(".turn-work");
  revealInHistory(steps.querySelector(".activity-row"));
  await tick();
  await tick();
  assert.ok(!hidden(old), "the version opened: its line shows");
  assert.equal(old.dataset.open, "calls");
  assert.ok(!hidden(steps) && !steps.classList.contains("stack-hidden"));
  // Folded again while a segment of its line has the focus: the line goes,
  // the focus moves to the stub.
  const stub = history.querySelector(".stack-stub");
  old.querySelector('[data-seg="calls"]').focus();
  stub.click();
  await tick();
  await tick();
  assert.ok(hidden(old), "folded again: its line goes");
  assert.ok(document.activeElement === stub, "the focus went to the stub");
  history.remove();
  clearFolds();
});

test("Revise: a notes row inside a folded superseded version is hidden over its stub too", async () => {
  clearFolds();
  const history = page();
  const turn = (id, revises) => {
    const opening = prompt(id);
    if (revises) opening.dataset.revises = revises;
    const said = answer(`answer ${id}`);
    said.dataset.answerTurn = id;
    said.dataset.copySource = `answer ${id}`;
    history.append(opening, block({ end: "canceled" }), notice("x: a"), notice("y: b"), said, timing());
  };
  turn("T1");
  turn("T2", "T1");
  installReviseStacks({ historyEl: history, sessionId: () => "s1" });
  await tick();
  await tick();
  const [old, top] = [...history.querySelectorAll(":scope > .quiet-notes")];
  assert.ok(hidden(old) && !hidden(top));
  history.remove();
  clearFolds();
});

test("Revise: a divider between two folded stubs folds into the later one, past a notes row hidden over the earlier", async () => {
  clearFolds();
  const history = page();
  const turn = (id, revises) => {
    const opening = prompt(id);
    if (revises) opening.dataset.revises = revises;
    const said = answer(`answer ${id}`);
    said.dataset.answerTurn = id;
    said.dataset.copySource = `answer ${id}`;
    // The notes last in the version, so its notes row sits just before the divider's walk.
    history.append(opening, said, timing(), notice("x: a"), notice("y: b"));
  };
  turn("T1");
  history.append(gap());
  turn("T2", "T1");
  turn("T3", "T2");
  installReviseStacks({ historyEl: history, sessionId: () => "s1" });
  await tick();
  await tick();
  assert.ok(history.querySelector(".time-gap").classList.contains("stack-gap"));
  // Opened and folded again (the walk runs with the notes row hidden): still folded into it.
  const later = history.querySelectorAll(".stack-stub")[1];
  later.click();
  await tick();
  await tick();
  assert.ok(!history.querySelector(".time-gap").classList.contains("stack-gap"));
  later.click();
  await tick();
  await tick();
  assert.ok(history.querySelector(".time-gap").classList.contains("stack-gap"));
  history.remove();
  clearFolds();
});

test("the calls segment counts the blocks on view: one a folded Revise version hides doesn't count", async () => {
  const first = block({ calls: 2 });
  const second = block({ calls: 3 });
  first.classList.add("stack-hidden");
  assert.equal(segments([report(), first, second]).find((seg) => seg.key === "calls").label, "3 calls");
  second.classList.add("stack-hidden");
  assert.equal(segments([report(), first, second]).find((seg) => seg.key === "calls").label, "5 calls", "all hidden: all count");
});

test("a participant's turn (no peers on its page): its block alone, or beside a notice, as today", async () => {
  const history = page();
  const alone = block({ participant: true });
  history.append(prompt("T1"), alone, answer(), timing());
  const withNote = block({ participant: true, calls: 1 });
  history.append(prompt("T2"), withNote, notice(), answer());
  await tick();
  for (const el of [alone, withNote]) assert.ok(!hidden(el) && !el.classList.contains("in-line"));
  assert.equal(lines(history).length, 0);
  assert.equal(history.querySelectorAll(":scope > .quiet-notes").length, 1, "the notice's own notes row");
  history.remove();
});

test("no self-feeding: a settle with a steps block in a line writes nothing; a footprint redrawn inside it settles nothing", async () => {
  const history = page();
  const steps = block();
  history.append(notice(), report(), steps, answer());
  await tick();
  lines(history)[0].querySelector('[data-seg="calls"]').click();
  await tick();
  const label = steps.querySelector(".ws-foot .w");
  const others = [];
  new MutationObserver((records) => others.push(...records.filter((r) => r.target !== label))).observe(history, { subtree: true, childList: true, attributes: true });
  // The working set redraws a footprint in place (refreshFootprints).
  label.textContent = "touched README.md · ◆ style · 1 stale";
  await tick();
  await tick();
  assert.equal(others.length, 0, "only the footprint's own write");
  history.remove();
});
