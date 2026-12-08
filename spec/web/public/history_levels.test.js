// The inventory of every kind of direct child of #history (history_levels.js).
import "./dom_shim.js";
import test from "node:test";
import assert from "node:assert/strict";

for (const k of ["MutationObserver", "localStorage"]) {
  if (!(k in globalThis)) globalThis[k] = window[k];
}

const { LEVELS, levelOf, unlisted } = await import("../../../lib/samagotchi/web/public/history_levels.js");
const { FOLD_PREFIX, installAnswerFold } = await import("../../../lib/samagotchi/web/public/answer_fold.js");
const { installAgentRuns } = await import("../../../lib/samagotchi/web/public/agent_runs.js");
const { createQuestionCards } = await import("../../../lib/samagotchi/web/public/question_cards.js");
const { cardClass, cardTemplate } = await import("../../../lib/samagotchi/web/public/card.js");
const { html } = await import("../../../lib/samagotchi/web/public/vendor/lit-html.js");
const {
  emptyAnswerTemplate, elementOf, noteBubbleTemplate, steerRowTemplate, userBubbleTemplate,
} = await import("../../../lib/samagotchi/web/public/turn_html.js");
const {
  endBubbleTemplate, guardrailWarningTemplate, hintTemplate, hookNoticeTemplate, outputBubbleTemplate, recapTemplate,
} = await import("../../../lib/samagotchi/web/public/bubbles.js");

const tick = () => new Promise((resolve) => setTimeout(resolve, 0));
const lines = Array.from({ length: 26 }, (_, i) => `line ${i + 1}`).join("\n");

function history() {
  const el = document.createElement("div");
  el.id = "history";
  document.body.append(el);
  return el;
}

test("the levels table is frozen and every row has a level and reason", () => {
  assert.ok(Object.isFrozen(LEVELS));
  for (const row of LEVELS) {
    assert.ok(Object.isFrozen(row));
    assert.ok(["quiet", "row", "long", "own", "open", "structure"].includes(row.level));
    assert.ok(row.selector.trim());
    assert.ok(row.why.trim());
    if (row.level === "open") {
      assert.match(row.why, /^[A-Z].*[.!?]$/);
      assert.doesNotMatch(row.why, /todo/i);
    }
  }
  assert.match(LEVELS.find((row) => row.level === "row").why, /didn't type/);
  assert.match(LEVELS.find((row) => row.level === "long").why, /owner typed/);
  assert.match(LEVELS.find((row) => row.selector.includes(".bubble.user.steered")).why, /skipped 2026-12-08/);
  // levelOf takes the first match: the owner's steered line is a `long` prompt's selector too.
  const order = LEVELS.map((row) => row.level);
  assert.ok(order.indexOf("long") < order.indexOf("open"));
});

test("page templates start each listed conversation kind at its intended level", async () => {
  const continueHistory = history();
  const questionCards = createQuestionCards({
    sessionId: () => "history-levels", clientId: "web:me", place: (card) => continueHistory.append(card),
    isNearBottom: () => false, scrollToEnd() {}, removeHintIfEmpty() {},
    api: { sendCommand: async () => ({}) },
  });
  questionCards.renderContinue({});
  const pendingContinue = continueHistory.firstElementChild.cloneNode(true);
  questionCards.resolveContinue({ decision: "resume", client_id: "web:me" });
  const resolvedContinue = continueHistory.firstElementChild;

  const peer = noteBubbleTemplate({
    content: "[PEER MESSAGE from Claude]\nReview text\n[END PEER MESSAGE]",
    label: "note from claude",
    peer: { peer: "claude", label: "Claude", summary: "Review", serial: 1, verdict: "OK" },
  });
  const plugin = html`<div class=${cardClass({ title: "Card", body: "details" })}>${cardTemplate({ title: "Card", body: "details" })}</div>`;
  const samples = [
    ["quiet", noteBubbleTemplate({ content: "plain note", label: "note from context" })],
    ["quiet", noteBubbleTemplate({ content: "wake note", label: "note from context", turn_start: true, turn_id: "T1" })],
    ["quiet", Object.assign(document.createElement("div"), { className: "bubble note objectives-entry" })],
    ["quiet", hookNoticeTemplate({ line: "skills: done" })],
    ["quiet", hookNoticeTemplate({ line: "skills: warning", level: "warn" })],
    ["quiet", steerRowTemplate({ source: "plugin", text: "nudge" }, { bubble: true })],
    ["row", peer],
    ["row", userBubbleTemplate({ content: "delegate report", source: "delegate_report", turn_id: "T2" }, { label: "delegate report" })],
    ["row", userBubbleTemplate({ content: "agent opening", source: "agent:claude", agent: true, turn_id: "T3" }, { label: "agent" })],
    ["long", userBubbleTemplate({ content: "typed prompt", turn_id: "T4" })],
    ["long", outputBubbleTemplate("answer")],
    ["own", recapTemplate("recap")],
    ["own", pendingContinue],
    ["own", resolvedContinue],
    ["own", plugin],
    ["open", userBubbleTemplate({ content: "steered", source: "web:tab", turn_id: "T5" }, { state: "steered" })],
    ["open", elementOf(endBubbleTemplate("stopped", { stopped: true }))],
    ["open", elementOf(guardrailWarningTemplate("refused"))],
    ["open", elementOf(emptyAnswerTemplate({}))],
    ["open", hookNoticeTemplate({ line: "model switched", cls: "model-mark" })],
    ["open", elementOf(hintTemplate("Loading…"))],
    ["open", Object.assign(document.createElement("aside"), { className: "verify-verdict confirmed" })],
    ["open", Object.assign(document.createElement("div"), { className: "bubble said pending" })],
    ["open", Object.assign(document.createElement("div"), { className: "bubble command" })],
    ["structure", Object.assign(document.createElement("div"), { className: "time-gap open" })],
    ["structure", Object.assign(document.createElement("div"), { className: "agent-line folded" })],
    ["structure", Object.assign(document.createElement("div"), { className: "obj-moves" })],
    ["structure", (() => {
      const el = document.createElement("div");
      el.dataset.questionSlot = "";
      return el;
    })()],
  ];
  for (const [level, sample] of samples) {
    const el = sample?.nodeType === 1 ? sample : elementOf(sample);
    assert.equal(levelOf(el), level, el.className);
  }
  continueHistory.remove();

  const h = history();
  const answer = elementOf(outputBubbleTemplate(lines));
  answer.dataset.answerTurn = "T6";
  const prompt = elementOf(userBubbleTemplate({ content: lines, turn_id: "T7" }));
  const sourced = elementOf(userBubbleTemplate({ content: lines, source: "web:tab", turn_id: "T8" }));
  h.append(answer, prompt, sourced);
  installAnswerFold({ historyEl: h, sessionId: () => "history-levels", motion: () => false });
  await tick();
  assert.equal(h.querySelectorAll(".answer-fold").length, 2, "only answers and unsourced typed prompts get fold rows");
  assert.equal(levelOf(answer), "long");
  assert.equal(levelOf(prompt), "long");
  assert.equal(levelOf(sourced), "open");
  h.remove();
  localStorage.removeItem(`${FOLD_PREFIX}history-levels`);

  const runs = history();
  const steps = document.createElement("details");
  steps.className = "turn-work done";
  steps.dataset.end = "completed";
  steps.dataset.calls = "1";
  const report = elementOf(userBubbleTemplate({ content: "session: c1\nreport", source: "delegate_report", turn_id: "T9" },
    { label: "delegate report" }));
  runs.append(steps, report);
  installAgentRuns({ historyEl: runs, sessionId: () => "history-levels", motion: () => false });
  await tick();
  assert.equal(levelOf(steps), "own");
  assert.ok(steps.classList.contains("in-line"), "the completed calls block participates in a run with a report");
  const failed = document.createElement("details");
  failed.className = "turn-work done";
  failed.dataset.end = "failed";
  failed.dataset.calls = "1";
  const failedReport = elementOf(userBubbleTemplate({ content: "session: c2\nfailed report", source: "delegate_report", turn_id: "T10" },
    { label: "delegate report" }));
  runs.replaceChildren(failed, failedReport);
  await tick();
  assert.equal(levelOf(failed), "own");
  assert.ok(!failed.classList.contains("in-line"), "failed steps do not join the calls segment");
  runs.remove();
});

test("unlisted returns unknown child classes without transient view-state classes", () => {
  const h = history();
  h.innerHTML = '<div class="mystery folded streaming"></div><div class="quiet-notes open"></div>';
  assert.deepEqual(unlisted(h), ["mystery"]);
  const plain = document.createElement("section");
  h.append(plain);
  assert.deepEqual(unlisted(h), ["mystery", "section"]);
  h.remove();
});
