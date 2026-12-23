import { markupOf } from "./dom_shim.js";
import test from "node:test";
import assert from "node:assert/strict";
import {
  createBubbles, endBubbleTemplate, guardrailWarningTemplate, hintEl, hookNoticeLine, hookNoticeTemplate, outputBubbleTemplate,
  recapTemplate, setBubbleDelivery, setBubbleState, turnPromptBubbles,
} from "../../../lib/samagotchi/web/public/bubbles.js";
import { createShownTexts } from "../../../lib/samagotchi/web/public/shown_texts.js";
import { normalize } from "../../../lib/samagotchi/web/public/format.js";

function history() {
  const el = document.createElement("div");
  document.body.append(el);
  return el;
}

test("the history's turn prompts: a wake's note counts; a plain note, a !cmd's bubble, a steer, a failed prompt and a nested one don't", () => {
  const h = history();
  h.innerHTML = '<div class="bubble user">one</div><div class="bubble note turn-start">woke</div><div class="bubble note">plain</div>'
    + '<div class="bubble command">!ls</div><div class="bubble user steered">more</div><div class="bubble user failed">gone</div>'
    + '<div class="wrap"><div class="bubble user">nested</div><div class="bubble note turn-start">nested</div></div>'
    + '<div class="bubble user">two</div>';
  assert.deepEqual(turnPromptBubbles(h).map((el) => el.textContent), ["one", "woke", "two"]);
});

// The page's wiring over a bare history: no stage, the history at its end.
function harness({ near = true, holds = false, steer = () => false } = {}) {
  const historyEl = history();
  const shownTexts = createShownTexts();
  const liveTurn = { unmatchedMerge: false, wakeStart: false, timing: { el: null } };
  const settled = [];
  const bubbles = createBubbles({
    historyEl,
    appendToHistory: (el) => historyEl.appendChild(el),
    isNearBottom: () => near,
    turnDom: { holds: () => holds, steer, settleFold: () => settled.push(true) },
    findInTurnRoots: (selector) => [...historyEl.querySelectorAll(selector)],
    shownTexts,
    liveTurn,
    selected: () => "s1",
    clientId: "me",
  });
  return { historyEl, shownTexts, liveTurn, bubbles, settled };
}

test("the bubbles' markup", () => {
  assert.equal(markupOf(outputBubbleTemplate("hi <b>")), '<div class="bubble output">hi &lt;b&gt;</div>');
  assert.equal(markupOf(endBubbleTemplate("failed")), '<div class="bubble cancel">failed</div>');
  assert.match(markupOf(endBubbleTemplate("stopped", { stopped: true })), /^<div class="[^"]*">stopped<\/div>$/);
  assert.equal(markupOf(guardrailWarningTemplate("bad.yml", "plugins")), '<div class="bubble guardrail-warning">plugins: bad.yml</div>');
  assert.equal(markupOf(recapTemplate("did things")),
               '<details open="" class="bubble recap"><summary>recap</summary><div class="recap-body">did things</div></details>');
  assert.match(markupOf(recapTemplate("did things", 2)), /class="bubble recap stale".*recap · before the last 2 turns/);
  assert.equal(hintEl("Loading…").outerHTML.replace(/<!--[^]*?-->/g, ""), '<div class="hint">Loading…</div>');
});

test("a hook notice: a bubble, or a step's row; warn, its kind's class and title", () => {
  assert.equal(markupOf(hookNoticeTemplate({ line: "x: y" })), '<div class="bubble hook-notice">x: y</div>');
  assert.equal(markupOf(hookNoticeTemplate({ line: "x", level: "warn", cls: "llm-ctx", title: "t" }, { bubble: false })),
               '<div class="hook-notice warn llm-ctx" title="t">x</div>');
  assert.equal(markupOf(hookNoticeTemplate({ line: "h: see https://x.com/a, ok" })),
               '<div class="bubble hook-notice">h: see <a target="_blank" rel="noopener noreferrer" href="https://x.com/a">https://x.com/a</a>, ok</div>');
  assert.equal(hookNoticeLine({ line: "own" }), "own");
  assert.match(hookNoticeLine({ hook: "after_turn", text: "hi" }), /: hi$/);
});

test("a prompt bubble's state badge and delivery", () => {
  const { bubbles } = harness();
  const b = bubbles.makeUserBubble("go", { state: "queued", own: true, delivery: "queue" });
  assert.ok(b.classList.contains("queued"));
  assert.equal(b.dataset.delivery, "queue");
  setBubbleDelivery(b, null);
  assert.equal(b.dataset.delivery, undefined);
  assert.equal(b.querySelectorAll(".state-badge").length, 1);
  setBubbleState(b, "steered");
  assert.ok(b.classList.contains("steered") && !b.classList.contains("queued"));
  setBubbleState(b, null);
  assert.equal(b.dataset.userState, undefined);
  assert.ok(b.querySelector(".state-badge") === null);
});

test("an own echo is tagged by its turn_enqueued, started by its turn_started; another client's is added", () => {
  const { historyEl, bubbles } = harness();
  historyEl.append(hintEl("No output yet. Send a message."));
  const echo = bubbles.makeUserBubble("do it", { state: "queued", own: true });
  assert.ok(historyEl.querySelector(".hint") === null);
  bubbles.applyPromptOps({ type: "turn_enqueued", enqueued_id: "e1", prompt: "do it", client_id: "me" });
  assert.equal(echo.dataset.enqueuedId, "e1");
  assert.ok(bubbles.bubbleById("e1") === echo);
  const started = bubbles.applyPromptOps({ type: "turn_started", prompt: "do it", turn_id: "turn-1", origin: { enqueued_id: "e1", client_id: "me" } });
  assert.ok(started === echo);
  assert.equal(echo.dataset.turnId, "turn-1");
  assert.ok(!echo.classList.contains("queued"));
  const other = bubbles.applyPromptOps({ type: "turn_started", prompt: "theirs", turn_id: "turn-2", origin: { enqueued_id: "e2", client_id: "tui" } });
  assert.equal(other.dataset.enqueuedId, "e2");
  assert.equal(other.dataset.turnId, "turn-2");
  assert.equal(turnPromptBubbles(historyEl).length, 2);
});

test("a queued-for-after-the-turn bubble draws the remove button; a next-step, steered or started one doesn't", () => {
  const { bubbles } = harness();
  const queued = bubbles.makeUserBubble("later", { state: "queued", own: true, delivery: "queue" });
  const button = queued.querySelector(".state-badge button.unqueue");
  assert.ok(button);
  assert.equal(button.title, "Remove from queue");
  assert.equal(button.getAttribute("aria-label"), "Remove from queue");
  // The badge's words stay its words (the glyph is CSS).
  assert.equal(queued.querySelector(".state-badge").textContent, "after this turn");
  const plain = bubbles.makeUserBubble("now", { state: "queued", own: true });
  assert.ok(plain.querySelector("button.unqueue") === null);
  setBubbleState(queued, null);
  assert.ok(queued.querySelector("button.unqueue") === null);
  setBubbleState(queued, "queued");
  assert.ok(queued.querySelector("button.unqueue"));
  setBubbleState(queued, "steered");
  assert.ok(queued.querySelector("button.unqueue") === null);
  // A queue a turn that ended meanwhile took as the next turn: no button.
  setBubbleState(queued, "queued");
  setBubbleDelivery(queued, "next_step");
  assert.ok(queued.querySelector("button.unqueue") === null);
});

test("a turn_started: the others that waited for the session's start are plain queued ones now", () => {
  const { bubbles } = harness();
  for (const id of ["w1", "w2"]) bubbles.applyPromptOps({ type: "turn_enqueued", enqueued_id: id, prompt: id, client_id: "tui", delivery: "next_start" });
  bubbles.applyPromptOps({ type: "turn_enqueued", enqueued_id: "q3", prompt: "q3", client_id: "tui", delivery: "queue" });
  const badge = (id) => bubbles.bubbleById(id).querySelector(".state-badge")?.textContent;
  assert.equal(badge("w2"), "queued: runs when the session starts again");
  bubbles.applyPromptOps({ type: "turn_started", prompt: "w1", turn_id: "T1", origin: { enqueued_id: "w1", client_id: "tui" } });
  assert.equal(badge("w1"), undefined);
  assert.equal(badge("w2"), "queued");
  assert.equal(badge("q3"), "after this turn");
});

test("an end line goes above the messages that wait for the session's next start", () => {
  const { historyEl, bubbles } = harness();
  bubbles.makeUserBubble("ran");
  for (const id of ["w1", "w2"]) bubbles.applyPromptOps({ type: "turn_enqueued", enqueued_id: id, prompt: id, client_id: "tui", delivery: "next_start" });
  bubbles.addEndBubble("the worker left");
  assert.deepEqual([...historyEl.children].map((el) => el.dataset.enqueuedId || el.className), ["bubble user", "bubble cancel", "w1", "w2"]);
});

test("turn_dequeued removes the bubble it names, and only that one", () => {
  const { bubbles, historyEl } = harness();
  const slot = document.createElement("div");
  slot.className = "ts-queued";
  historyEl.append(slot);
  bubbles.applyPromptOps({ type: "turn_enqueued", enqueued_id: "q1", prompt: "first", client_id: "tui", delivery: "queue" });
  slot.append(bubbles.bubbleById("q1"));
  bubbles.applyPromptOps({ type: "turn_enqueued", enqueued_id: "q2", prompt: "second", client_id: "tui", delivery: "queue" });
  slot.append(bubbles.bubbleById("q2"));
  bubbles.applyPromptOps({ type: "turn_dequeued", enqueued_id: "q2", client_id: "web:x" });
  assert.ok(bubbles.bubbleById("q2") === null);
  assert.deepEqual([...historyEl.querySelectorAll(".bubble.user")].map((el) => el.dataset.enqueuedId), ["q1"]);
  assert.ok(slot.isConnected);
  bubbles.applyPromptOps({ type: "turn_dequeued", enqueued_id: "gone" });
  assert.equal(historyEl.querySelectorAll(".bubble.user").length, 1);
  bubbles.applyPromptOps({ type: "turn_dequeued", enqueued_id: "q1" });
  assert.equal(slot.isConnected, false);
});

test("a merge steers its bubble; one with no bubble draws the merged text", () => {
  const { bubbles, liveTurn, historyEl } = harness();
  bubbles.applyPromptOps({ type: "turn_enqueued", enqueued_id: "e3", prompt: "more", client_id: "tui" });
  bubbles.applyPromptOps({ type: "input_merged", origins: [{ enqueued_id: "e3" }] });
  assert.ok(bubbles.bubbleById("e3").classList.contains("steered"));
  bubbles.applyPromptOps({ type: "input_merged", origins: [{ enqueued_id: "gone" }] });
  assert.equal(liveTurn.unmatchedMerge, true);
  bubbles.applyPromptOps({ type: "pending_input_merged", content: "merged" });
  assert.equal(liveTurn.unmatchedMerge, false);
  const last = historyEl.lastElementChild;
  assert.ok(last.classList.contains("steered"));
  // A steered line isn't a turn's prompt.
  assert.equal(turnPromptBubbles(historyEl).length, 0);
});

test("a delegate report's live bubble carries its source; one that opens a wake turn carries that turn's id, a merged one none", () => {
  const { bubbles, historyEl } = harness();
  const reportMerge = { type: "input_merged", origins: [{ client_id: "child:3f2a1c9e" }] };
  bubbles.applyPromptOps({ type: "turn_started", continue: true, turn_id: "W1", origin: { client_id: "child:3f2a1c9e" } });
  bubbles.applyPromptOps(reportMerge);
  bubbles.applyPromptOps({ type: "pending_input_merged", content: "session: c1\nstatus: answered" });
  const wake = historyEl.lastElementChild;
  assert.equal(wake.dataset.source, "delegate_report");
  assert.equal(wake.dataset.turnId, "W1");
  assert.ok(!wake.classList.contains("steered"));
  bubbles.applyPromptOps(reportMerge);
  bubbles.applyPromptOps({ type: "pending_input_merged", content: "session: c2\nstatus: answered" });
  const merged = historyEl.lastElementChild;
  assert.equal(merged.dataset.source, "delegate_report");
  assert.ok(merged.classList.contains("steered"));
  assert.equal(merged.dataset.turnId, undefined);
  assert.equal(merged.dataset.lineKey, undefined);
});

test("an agent's opening carries the turn_started mark, queued first or not; the owner's, a continue's and a steer's none", () => {
  const { bubbles, historyEl } = harness();
  bubbles.applyPromptOps({ type: "turn_enqueued", enqueued_id: "e1", prompt: "drive it", client_id: "agent:claude" });
  const queued = bubbles.bubbleById("e1");
  assert.equal(queued.dataset.agent, undefined, "queued: no mark until its turn starts");
  const started = bubbles.applyPromptOps({ type: "turn_started", prompt: "drive it", turn_id: "T1", agent: true, origin: { enqueued_id: "e1", client_id: "agent:claude" } });
  assert.ok(started === queued);
  assert.equal(started.dataset.agent, "1");
  assert.equal(started.dataset.turnId, "T1");
  const visitor = bubbles.applyPromptOps({ type: "turn_started", prompt: "look", turn_id: "T2", agent: true, origin: { enqueued_id: "e2", client_id: "agent:codex" } });
  assert.equal(visitor.dataset.agent, "1");
  assert.equal(visitor.dataset.source, undefined, "the mark, not a source: a merged line's source keeps its meaning");
  const owner = bubbles.applyPromptOps({ type: "turn_started", prompt: "mine", turn_id: "T3", origin: { enqueued_id: "e3", client_id: "tui:1" } });
  assert.equal(owner.dataset.agent, undefined);
  bubbles.applyPromptOps({ type: "input_merged", origins: [{ client_id: "agent:codex" }] });
  bubbles.applyPromptOps({ type: "pending_input_merged", content: "also" });
  assert.equal(historyEl.lastElementChild.dataset.agent, undefined);
});

test("an output chunk shows once, follows only a reader at the end", () => {
  const { historyEl, bubbles, shownTexts } = harness({ near: false });
  historyEl.append(hintEl("No output yet."));
  bubbles.appendChunk("hello");
  shownTexts.saw(normalize("seen"));
  bubbles.appendChunk("seen");
  bubbles.appendChunk("");
  assert.deepEqual([...historyEl.children].map((el) => el.textContent), ["hello"]);
});

test("a recap replaces the last; a stale one goes above the turns it doesn't cover; a turn marks it earlier", () => {
  const { historyEl, bubbles, settled } = harness();
  bubbles.makeUserBubble("one");
  bubbles.makeUserBubble("two");
  bubbles.showRecap("first");
  bubbles.showRecap("second", 1);
  const recaps = historyEl.querySelectorAll(".bubble.recap");
  assert.equal(recaps.length, 1);
  assert.ok(recaps[0].nextElementSibling === turnPromptBubbles(historyEl)[1]);
  assert.equal(settled.length, 2);
  bubbles.showRecap("third");
  bubbles.markRecapStale();
  assert.equal(historyEl.querySelector(".bubble.recap summary").textContent, "recap · earlier");
});

test("warnings and notices go above +before+; steers into the running turn first", () => {
  const steered = [];
  const { historyEl, bubbles } = harness({ steer: (s) => (s.text === "in turn" ? steered.push(s) : false) });
  const first = bubbles.makeUserBubble("one");
  bubbles.showGuardrailWarning("broken", "guardrails", { before: first });
  bubbles.showHookNotice({ line: "note", level: "warn" }, { before: first });
  bubbles.showGuardrailWarning(null);
  bubbles.showSteers([{ text: "in turn" }, { source: "x", text: "between" }]);
  assert.deepEqual([...historyEl.children].map((el) => el.className), [
    "bubble guardrail-warning", "bubble hook-notice warn", "bubble user", "bubble steer-row",
  ]);
  assert.equal(steered.length, 1);
});

test("command and note bubbles; a command's is kept for its session and found by id", () => {
  const { historyEl, bubbles } = harness();
  bubbles.addCommandBubble({ label: null, line: "/stats", text: "ok", commandId: "c1" });
  bubbles.addNoteBubble({ label: "parent", content: "hi" });
  const cmd = bubbles.commandBubble("c1");
  assert.equal(cmd.dataset.keptFor, "s1");
  assert.equal(bubbles.commandBubble(null), null);
  assert.ok(historyEl.lastElementChild.classList.contains("note"));
});

test("an end line scrolls to the end unless the stage holds the turn", () => {
  const { historyEl, bubbles } = harness({ holds: true });
  bubbles.addEndBubble("Canceled", { stopped: true });
  assert.equal(historyEl.children.length, 1);
});

test("a recap's label carries when it was written, a stale one too; a gap's divider goes above the bubble it precedes", () => {
  const created = new Date(2026, 9, 24, 14, 32).toISOString();
  assert.match(markupOf(recapTemplate("did things", 0, created, new Date(2026, 9, 24, 23, 0).getTime())),
               /data-created-at="[^"]+".*<summary>recap · 14:32<\/summary>/);
  const { historyEl, bubbles } = harness();
  const first = bubbles.makeUserBubble("one");
  bubbles.showRecap("summary", 0, created);
  bubbles.markRecapStale();
  assert.match(historyEl.querySelector(".bubble.recap summary").textContent, /^recap · (14:32|Sat 24 Oct 14:32) · earlier$/);
  const gap = bubbles.addTimeGap("── 14:32 · 47 min later ──", { before: first });
  assert.equal(gap.nextElementSibling, first);
  assert.ok(gap.matches(".time-gap") && !gap.matches(".bubble"));
  // It is no turn prompt: the recap's place counts the same.
  assert.deepEqual(turnPromptBubbles(historyEl), [first]);
  assert.equal(bubbles.addTimeGap(null), null);
  bubbles.addTimeGap("── 15:00 · 20 min later ──");
  assert.ok(historyEl.lastElementChild.matches(".time-gap"));
  // A stale recap goes above the divider of the first turn it doesn't cover.
  bubbles.showRecap("older", 1, created);
  assert.equal(historyEl.querySelector(".bubble.recap").nextElementSibling, gap);
});

test("a recap shown after the snapshot's cards (the load's order): last after the end's notice; a stale one above a prompt's divider and its cards", () => {
  const { historyEl, bubbles } = harness();
  bubbles.makeUserBubble("one");
  const second = bubbles.makeUserBubble("two");
  const gap = bubbles.addTimeGap("── 14:32 · 47 min later ──", { before: second });
  // placeSnapshotCards: a card at the second prompt, one at the end.
  bubbles.showHookNotice({ line: "check-in: kept going" }, { before: second });
  bubbles.showHookNotice({ line: "check-in: the turn ended" });
  bubbles.showRecap("fresh");
  assert.ok(historyEl.lastElementChild.matches(".bubble.recap"));
  bubbles.showRecap("older", 1);
  const kinds = [".bubble.user", ".bubble.recap", ".time-gap", ".bubble.hook-notice", ".bubble.user", ".bubble.hook-notice"];
  assert.deepEqual([...historyEl.children].map((el, i) => el.matches(kinds[i])), kinds.map(() => true));
  assert.equal(historyEl.querySelector(".bubble.recap").nextElementSibling, gap);
});

test("a failed prompt is no turn prompt, drawn from the session or live: the store never counted it", () => {
  const { bubbles, historyEl } = harness();
  const first = bubbles.makeUserBubble("one");
  bubbles.makeUserBubble("reloaded", { state: "failed" }).dataset.failedTurn = "1";
  bubbles.makeUserBubble("live", { state: "failed", enqueuedId: "failed:1" });
  assert.deepEqual(turnPromptBubbles(historyEl), [first]);
});

test("a stale recap counts past a failed prompt", () => {
  const { bubbles, historyEl } = harness();
  bubbles.makeUserBubble("one");
  const second = bubbles.makeUserBubble("two");
  bubbles.makeUserBubble("gone", { state: "failed" });
  bubbles.showRecap("summary", 1);
  assert.ok(second.previousElementSibling === historyEl.querySelector(".bubble.recap"));
});
