// The one owner of what agents write to each other and of the background
// items (agent_runs.js): a report's and a peer answer's row (closed by
// default, opened by hand kept), the notes rows (quiet_notes.test.js runs
// its page specs against this owner too), and how they sit together.
import "./dom_shim.js";
import test from "node:test";
import assert from "node:assert/strict";

for (const k of ["MutationObserver", "localStorage"]) {
  if (!(k in globalThis)) globalThis[k] = window[k];
}

const { FOLD_PREFIX, answerKey, installAnswerFold, readFolded, readOpened } = await import("../../../lib/samagotchi/web/public/answer_fold.js");
const { reportLabel } = await import("../../../lib/samagotchi/web/public/agent_rows.js");
const { installAgentRuns } = await import("../../../lib/samagotchi/web/public/agent_runs.js");
const { revealInHistory } = await import("../../../lib/samagotchi/web/public/history_reveal.js");
const { elementOf, noteBubbleTemplate, userBubbleTemplate } = await import("../../../lib/samagotchi/web/public/turn_html.js");

const lines = (n, word = "line") => Array.from({ length: n }, (_, i) => `${word} ${i + 1}`).join("\n");
const tick = () => new Promise((resolve) => setTimeout(resolve, 0));

function clearFolds() {
  for (let i = localStorage.length - 1; i >= 0; i--) {
    const key = localStorage.key(i);
    if (key?.startsWith(FOLD_PREFIX)) localStorage.removeItem(key);
  }
}

// The page as app.js installs it: answer_fold.js for answers and prompts,
// this owner for the rest. +motion+: whether a click animates.
function page({ session = "s1", motion = () => false } = {}) {
  const history = document.createElement("div");
  document.body.append(history);
  installAnswerFold({ historyEl: history, sessionId: () => session, projectRoot: () => "/p", motion });
  const runs = installAgentRuns({ historyEl: history, sessionId: () => session, projectRoot: () => "/p", motion });
  return { history, runs };
}

const REPORT = `session: 6f2ec1d6-41b0-4c50-8fd8-83a43e56d0d9\nstatus: answered\n---\n## Rebase result\n${lines(40)}`;

// A report's bubble as the reload draws it: merged (its line key, steered)
// or opening its wake turn (its turn id).
function report(text = REPORT, { lineKey = null, turnId = null } = {}) {
  return elementOf(userBubbleTemplate({ content: text, source: "delegate_report", turn_id: turnId }, {
    label: "delegate report", state: lineKey ? "steered" : null, lineKey,
  }));
}

const BODY = "1. **The route** misses a 404.\n2. `item_id` isn't checked.";
const peer = ({ serial = 4, turnStart = false } = {}) => elementOf(noteBubbleTemplate({
  content: `[PEER MESSAGE from Claude]\n${BODY}\n[END PEER MESSAGE]`, label: "note from claude", turn_start: turnStart,
  turn_id: turnStart ? "T7" : undefined, at: "2026-11-28T10:00:00Z",
  peer: { peer: "claude", label: "Claude", summary: "phase A: VERDICT CHANGES", serial, verdict: "CHANGES", box: "inbox", inline: true },
}));
const LINE = (text, warn = false) => `<div class="bubble hook-notice${warn ? " warn" : ""}">${text}</div>`;
const fragment = (markup) => {
  const el = document.createElement("div");
  el.innerHTML = markup;
  return [...el.children];
};

test("reportLabel: the origin label and the first heading or line after the session/status/--- header", () => {
  assert.equal(reportLabel(REPORT, "delegate report"), "delegate report · Rebase result");
  assert.equal(reportLabel("session: x\nstatus: question\nThe child asks: which branch?", "delegate report"),
               "delegate report · The child asks: which branch?");
  assert.equal(reportLabel("session: x\nstatus: answered\n---\n", ""), "");
});


test("answerKey: a merged report's line key, a wake turn's report its turn id and :prompt; an answer's stays its own", () => {
  assert.equal(answerKey(report(REPORT, { lineKey: "T1:input:4" })), "T1:input:4");
  assert.equal(answerKey(report(REPORT, { turnId: "T2" })), "T2:prompt");
  assert.equal(answerKey(report(REPORT)), null);
});


test("the page: a report folds by default, a short one too (a report row, the label); a click unfolds it, kept in `open`, a reload keeps it open", async () => {
  clearFolds();
  const first = page();
  const merged = report(REPORT, { lineKey: "T1:input:4" });
  const short = report("session: x\nstatus: answered\n---\nDone.", { lineKey: "T1:input:9" });
  first.history.append(merged, short);
  await tick();
  const row = merged.previousElementSibling;
  assert.equal(first.history.querySelectorAll(".answer-fold").length, 2, "no length exception for a report");
  assert.ok(merged.classList.contains("folded"));
  assert.ok(short.classList.contains("folded"));
  assert.equal(short.previousElementSibling.textContent, "delegate report · Done.\u00a0· 4 lines");
  assert.ok(row.matches(".answer-fold.report.steered.folded"));
  assert.equal(row.title, "Show the report");
  assert.equal(row.textContent, "delegate report · Rebase result · 44 lines");
  row.click();
  assert.ok(!merged.classList.contains("folded"));
  assert.equal(row.title, "Fold the report");
  assert.equal(row.textContent, "44 lines");
  assert.deepEqual(readOpened("s1"), ["T1:input:4"]);
  assert.deepEqual(readFolded("s1"), []);
  first.history.remove();

  const again = page();
  const reloaded = report(REPORT, { lineKey: "T1:input:4" });
  const wake = report(REPORT, { turnId: "T2" });
  again.history.append(reloaded, wake);
  await tick();
  assert.ok(!reloaded.classList.contains("folded"));
  assert.ok(wake.classList.contains("folded"));
  assert.ok(!wake.previousElementSibling.classList.contains("steered"));
  again.history.remove();
  clearFolds();
});


test("the page: something placed before a report that opens its turn goes above its row; a jump into a folded report unfolds it", async () => {
  clearFolds();
  const { history } = page();
  const wake = report(REPORT, { turnId: "T2" });
  history.append(wake);
  await tick();
  const row = wake.previousElementSibling;
  const card = document.createElement("div");
  card.className = "bubble plugin-card";
  history.insertBefore(card, wake);
  await tick();
  assert.ok(card.nextElementSibling === row && row.nextElementSibling === wake);
  const line = wake.querySelector(".user-message");
  revealInHistory(line);
  await tick();
  assert.ok(!wake.classList.contains("folded"));
  assert.equal(row.getAttribute("aria-expanded"), "true");
  assert.deepEqual(readOpened("s1"), [], "a jump's unfold isn't saved");
  history.remove();
  clearFolds();
});

test("one owner, one row per item: a report and a peer answer each have their row, and they split the notes around them", async () => {
  clearFolds();
  const { history } = page();
  const answer = Object.assign(document.createElement("div"), { className: "bubble output", textContent: "Done." });
  const merged = report("Added the guard.", { lineKey: "T1:input:4" });
  const answered = peer();
  history.append(answer, ...fragment(LINE("a: 1") + LINE("b: 2", true)), merged, ...fragment(LINE("c: 3")), answered, ...fragment(LINE("d: 4")));
  await tick();
  const kinds = [...history.children].map((el) => (el.matches(".quiet-notes") ? `notes:${el.textContent.replace(/\s+/g, " ").trim()}`
    : el.matches(".answer-fold.agent-row") ? `row:${el.classList.contains("peer") ? "peer" : "report"}` : null)).filter(Boolean);
  assert.deepEqual(kinds, ["notes:2 notes· a, b⚠ 1", "row:report", "notes:1 note· c", "row:peer", "notes:1 note· d"]);
  assert.ok(merged.classList.contains("folded") && answered.classList.contains("folded"));
  assert.ok(answered.classList.contains("under-row"));
  assert.equal(history.querySelectorAll(".quiet-hidden").length, 4);
  history.remove();
});

test("a row's tap animates the bubble's height when motion is allowed; without, it lands at once", async () => {
  clearFolds();
  const seen = [];
  const { history } = page({ motion: (el) => (seen.push(el), true) });
  const merged = report("Added the guard.", { lineKey: "T1:input:4" });
  history.append(merged);
  await tick();
  const animated = [];
  merged.animate = (frames) => {
    animated.push(frames.map((f) => f.height));
    return { finished: Promise.resolve(), cancel() {} };
  };
  merged.previousElementSibling.click();
  assert.ok(seen.length === 1 && seen[0] === merged, "motion is asked of the bubble");
  assert.ok(!merged.classList.contains("folded"), "an open lands at once, then grows");
  assert.equal(animated.length, 1);
  merged.previousElementSibling.click();
  assert.ok(!merged.classList.contains("folded"), "a close shrinks first");
  await tick();
  assert.ok(merged.classList.contains("folded"));
  assert.equal(animated.length, 2);
  history.remove();
  clearFolds();
});

test("no self-feeding: a settle with nothing new writes nothing; a row's own redraw is not a settle", async () => {
  clearFolds();
  const { history, runs } = page();
  history.append(...fragment(LINE("a: 1")), report("Added the guard.", { lineKey: "T1:input:4" }), peer(), ...fragment(LINE("b: 2")));
  await tick();
  const seen = [];
  const watch = new MutationObserver((records) => seen.push(...records));
  watch.observe(history, { childList: true, subtree: true, attributes: true, characterData: true });
  runs.settle();
  await tick();
  watch.disconnect();
  assert.deepEqual(seen.map((r) => `${r.type}:${r.target.className}`), []);
  history.remove();
});

test("a bubble that no longer takes part (its key gone) loses its row and shows", async () => {
  clearFolds();
  const { history } = page();
  const merged = report("Added the guard.", { lineKey: "T1:input:4" });
  history.append(merged);
  await tick();
  assert.ok(merged.classList.contains("folded"));
  merged.removeAttribute("data-line-key");
  await tick();
  assert.equal(history.querySelectorAll(".answer-fold").length, 0);
  assert.ok(!merged.classList.contains("folded"));
});
