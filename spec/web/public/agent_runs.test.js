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
const { segments } = await import("../../../lib/samagotchi/web/public/agent_runs.js");
const { revealInHistory } = await import("../../../lib/samagotchi/web/public/history_reveal.js");
const { elementOf, noteBubbleTemplate, userBubbleTemplate } = await import("../../../lib/samagotchi/web/public/turn_html.js");
const { createBubbles } = await import("../../../lib/samagotchi/web/public/bubbles.js");
const { createShownTexts } = await import("../../../lib/samagotchi/web/public/shown_texts.js");
const { clientLabel } = await import("../../../lib/samagotchi/web/public/turn_events.js");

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

// A short merged report: two lines (one short line takes no row, opening_words.js takesRow).
const GUARD = "Added the guard.\nAnd its spec.";
const REPORT = `session: 6f2ec1d6-41b0-4c50-8fd8-83a43e56d0d9\nstatus: answered\n---\n## Rebase result\n${lines(40)}`;

// A report's bubble as the reload draws it: merged (its line key, steered)
// or opening its wake turn (its turn id).
function report(text = REPORT, { lineKey = null, turnId = null } = {}) {
  return elementOf(userBubbleTemplate({ content: text, source: "delegate_report", turn_id: turnId }, {
    label: "delegate report", state: lineKey ? "steered" : null, lineKey,
  }));
}

const BODY = "1. **The route** misses a 404.\n2. `item_id` isn't checked.";
const peer = ({ serial = 4, turnStart = false, name = "claude", label = "Claude", verdict = "CHANGES", summary = "phase A: VERDICT CHANGES" } = {}) =>
  elementOf(noteBubbleTemplate({
    content: `[PEER MESSAGE from ${label}]\n${BODY}\n[END PEER MESSAGE]`, label: `note from ${name}`, turn_start: turnStart,
    turn_id: turnStart ? "T7" : undefined, at: "2026-11-28T10:00:00Z",
    peer: { peer: name, label, summary, serial, verdict, box: "inbox", inline: true },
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
  first.history.append(merged, ANSWER(), short);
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

test("a row's tap animates the bubble's height when motion is allowed; without, it lands at once", async () => {
  clearFolds();
  const seen = [];
  const { history } = page({ motion: (el) => (seen.push(el), true) });
  const merged = report(GUARD, { lineKey: "T1:input:4" });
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
  history.append(...fragment(LINE("a: 1")), report(GUARD, { lineKey: "T1:input:4" }), peer(), ...fragment(LINE("b: 2")));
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
  const merged = report(GUARD, { lineKey: "T1:input:4" });
  history.append(merged);
  await tick();
  assert.ok(merged.classList.contains("folded"));
  merged.removeAttribute("data-line-key");
  await tick();
  assert.equal(history.querySelectorAll(".answer-fold").length, 0);
  assert.ok(!merged.classList.contains("folded"));
});

// ---- The run line ----

const ANSWER = () => Object.assign(document.createElement("div"), { className: "bubble output", textContent: "Done." });
const lineOf = (h) => h.querySelector(":scope > .quiet-notes.agent-line");
const segs = (line) => [...line.querySelectorAll(":scope > .qn-seg")];
const segWords = (line) => segs(line).map((b) => b.textContent.replace(/\s+/g, " ").trim());
const shownKids = (h) => [...h.children].filter((el) => !el.classList.contains("quiet-hidden") && !el.classList.contains("folded"));

test("a run of reports, peer answers and notes is one closed line: a segment per kind, the warn count on the notes", async () => {
  clearFolds();
  const { history } = page();
  const answer = ANSWER();
  const merged = report(GUARD, { lineKey: "T1:input:4" });
  const answered = peer();
  history.append(answer, ...fragment(LINE("a: 1") + LINE("b: 2", true)), merged, ...fragment(LINE("c: 3")), answered, ...fragment(LINE("d: 4")));
  await tick();
  const line = lineOf(history);
  assert.ok(line && line.tagName === "DIV" && line.previousElementSibling === answer, "one line, right after the answer");
  assert.equal(history.querySelectorAll(":scope > .quiet-notes").length, 1);
  assert.deepEqual(segWords(line), ["1 report", "Claude: changes", "4 notes⚠ 1"]);
  assert.deepEqual(segs(line).map((b) => b.getAttribute("aria-expanded")), ["false", "false", "false"]);
  assert.ok(line.classList.contains("warn"));
  assert.ok(shownKids(history).length === 2 && shownKids(history)[1] === line, "only the answer and the line show");
  assert.equal(history.querySelector(".agent-row.in-line.report-row") !== null, true);
  history.remove();
});

test("segments: reports first, each peer by its first answer ('×N' for several, 'answered' without a verdict), then the notes", () => {
  const items = [peer({ serial: 1 }), ...fragment(LINE("a: 1", true)), peer({ serial: 2, verdict: "OK", summary: "fine" }),
    report("x\nx2", { lineKey: "K1" }), peer({ serial: 3, name: "codex", label: "Codex", verdict: null, summary: "read it" }),
    report("y\ny2", { lineKey: "K2" })];
  assert.deepEqual(segments(items).map((s) => [s.key, s.label, s.warn, s.items.length]), [
    ["report", "2 reports", 0, 2], ["peer:Claude", "Claude ×2", 0, 2], ["peer:Codex", "Codex answered", 0, 1], ["notes", "1 note", 1, 1]]);
  assert.deepEqual(segments([peer({ verdict: "OK", summary: "ok" })]).map((s) => s.label), ["Claude: ok"]);
});

test("a tap on a segment shows that kind's rows under the line, one segment at a time; a tap on a row opens its text", async () => {
  clearFolds();
  const { history } = page();
  const merged = report(GUARD, { lineKey: "T1:input:4" });
  const first = peer({ serial: 1 });
  const second = peer({ serial: 2, verdict: "OK", summary: "fine" });
  const notes = fragment(LINE("a: 1") + LINE("b: 2"));
  history.append(ANSWER(), merged, first, ...notes, second);
  await tick();
  const line = lineOf(history);
  assert.deepEqual(segWords(line), ["1 report", "Claude ×2", "2 notes"]);
  const [reportSeg, claudeSeg, notesSeg] = segs(line);
  claudeSeg.click();
  assert.equal(claudeSeg.getAttribute("aria-expanded"), "true");
  const rows = [first, second].map((el) => el.previousElementSibling);
  assert.ok(rows.every((r) => r.matches(".answer-fold.peer.in-line") && !r.classList.contains("quiet-hidden")), "both of Claude's rows show");
  assert.ok([first, second].every((el) => el.classList.contains("folded")), "the rows are closed: the text stays hidden");
  assert.ok(merged.previousElementSibling.classList.contains("quiet-hidden") && notes.every((n) => n.classList.contains("quiet-hidden")));
  rows[0].click();
  assert.ok(!first.classList.contains("folded") && !first.classList.contains("quiet-hidden"), "a row's tap opens its text");
  assert.deepEqual(readOpened("s1"), ["peer:claude#1"]);
  notesSeg.click();
  assert.equal(claudeSeg.getAttribute("aria-expanded"), "false");
  assert.equal(notesSeg.getAttribute("aria-expanded"), "true");
  assert.ok(rows.every((r) => r.classList.contains("quiet-hidden")) && first.classList.contains("quiet-hidden"), "one segment at a time");
  // The notes as the mock-up's compact rows, "a  1"; a tap on one shows the note under it.
  const noteRows = notes.map((n) => n.previousElementSibling);
  assert.ok(noteRows.every((r) => r.matches("button.answer-fold.compact.note-row.in-line.folded") && !r.classList.contains("quiet-hidden")));
  assert.deepEqual(noteRows.map((r) => [...r.children].map((c) => c.textContent)), [["a", "", "1", ""], ["b", "", "2", ""]]);
  assert.ok(notes.every((n) => n.classList.contains("quiet-hidden")), "the notes stay under their rows");
  noteRows[0].click();
  assert.ok(!notes[0].classList.contains("quiet-hidden") && notes[1].classList.contains("quiet-hidden"));
  assert.equal(noteRows[0].getAttribute("aria-expanded"), "true");
  notesSeg.click();
  assert.ok(segs(line).every((b) => b.getAttribute("aria-expanded") === "false"), "a second tap closes it");
  reportSeg.click();
  // A report under a line: the compact panel row, its child, its first line, its length.
  const reportRow = merged.previousElementSibling;
  assert.ok(!reportRow.classList.contains("quiet-hidden") && merged.classList.contains("folded"));
  assert.ok(reportRow.matches(".compact.report-row:not(.report)"));
  assert.deepEqual([...reportRow.children].map((c) => c.textContent), ["delegate report", "", "Added the guard.", "2 lines"]);
  history.remove();
  clearFolds();
});

test("what makes a line: a report or a peer answer alone keeps its row; notes alone are the notes row; one report and notes are a line", async () => {
  clearFolds();
  const shape = async (...els) => {
    const { history } = page();
    history.append(ANSWER(), ...els);
    await tick();
    const out = [...history.children].map((el) => (el.matches(".agent-line") ? `line:${segWords(el).join("|")}`
      : el.matches("button.quiet-notes") ? "notes-row" : el.matches(".note-row") ? null : el.matches(".agent-row") ? `row${el.classList.contains("in-line") ? ":in-line" : ""}${el.classList.contains("quiet-hidden") ? ":hidden" : ""}` : null)).filter(Boolean);
    history.remove();
    return out;
  };
  assert.deepEqual(await shape(report("x\nx2", { lineKey: "K1" })), ["row"]);
  assert.deepEqual(await shape(peer()), ["row"]);
  assert.deepEqual(await shape(...fragment(LINE("a: 1") + LINE("b: 2"))), ["notes-row"]);
  assert.deepEqual(await shape(report("x\nx2", { lineKey: "K1" }), ...fragment(LINE("a: 1"))), ["line:1 report|1 note", "row:in-line:hidden"]);
  assert.deepEqual(await shape(report("x\nx2", { lineKey: "K1" }), report("y\ny2", { lineKey: "K2" })), ["line:2 reports", "row:in-line:hidden", "row:in-line:hidden"]);
  // What ends a run: a typed prompt, chi's answer, a card, a time divider; the timing line passes through.
  for (const end of ['<div class="time-gap">── 14:32 ──</div>', '<div class="bubble plugin-card">card</div>', '<div class="bubble output">answer</div>']) {
    assert.deepEqual(await shape(peer({ serial: 1 }), ...fragment(end), peer({ serial: 2 })), ["row", "row"], end);
  }
  const { history } = page();
  const typed = Object.assign(document.createElement("div"), { className: "bubble user", textContent: "next" });
  typed.dataset.turnId = "T9";
  history.append(ANSWER(), peer({ serial: 1 }), typed, peer({ serial: 2 }));
  await tick();
  assert.equal(history.querySelectorAll(".agent-line").length, 0, "a typed prompt ends the run");
  history.remove();
  assert.deepEqual(await shape(peer({ serial: 1 }), ...fragment('<div class="turn-timing">turn 1 · 3 s</div>'), peer({ serial: 2 })),
                   ["line:Claude ×2", "row:in-line:hidden", "row:in-line:hidden"]);
});

test("live: a notes row that a report joins becomes the line, its open notes and its focus kept; the run's arrival plays on the line", async () => {
  clearFolds();
  const { history } = page();
  history.append(ANSWER(), ...fragment(LINE("a: 1")));
  await tick();
  const row = history.querySelector("button.quiet-notes");
  row.focus();
  row.click();
  assert.equal(document.activeElement, row);
  const merged = report(GUARD, { lineKey: "T1:input:4" });
  history.append(merged);
  merged.classList.add("ts-arrive");
  await tick();
  await tick();
  const line = lineOf(history);
  assert.ok(line && !row.isConnected);
  const notesSeg = line.querySelector('[data-seg="notes"]');
  assert.equal(notesSeg.getAttribute("aria-expanded"), "true", "the notes stay open");
  assert.equal(document.activeElement, notesSeg, "the focus moves to the notes segment");
  assert.ok(merged.previousElementSibling.classList.contains("quiet-hidden"));
  assert.ok(!merged.classList.contains("ts-arrive") && !merged.previousElementSibling.classList.contains("ts-arrive"), "no hidden arrival");
  history.remove();

  const fresh = page().history;
  const late = peer();
  fresh.append(ANSWER(), ...fragment(LINE("a: 1")));
  fresh.lastElementChild.classList.add("ts-arrive");
  fresh.append(late);
  late.classList.add("ts-arrive");
  await tick();
  assert.ok(lineOf(fresh).classList.contains("ts-arrive"), "a new line takes its items' arrival");
  fresh.remove();
});

test("a jump into an item behind a closed line opens its segment and the item, nothing saved; a reload draws the line closed", async () => {
  clearFolds();
  const { history } = page();
  const answered = peer();
  const merged = report(GUARD, { lineKey: "T1:input:4" });
  history.append(ANSWER(), merged, ...fragment(LINE("a: 1")), answered);
  await tick();
  revealInHistory(answered.querySelector(".peer-text"));
  await tick();
  const line = lineOf(history);
  assert.equal(line.querySelector('[data-seg="peer:Claude"]').getAttribute("aria-expanded"), "true");
  assert.ok(!answered.classList.contains("folded") && !answered.classList.contains("quiet-hidden"));
  assert.equal(answered.previousElementSibling.getAttribute("aria-expanded"), "true", "the row follows");
  assert.deepEqual(readOpened("s1"), [], "a jump's open isn't saved");
  // A note behind the line: the notes segment opens.
  revealInHistory(history.querySelector(".hook-notice"));
  assert.equal(line.querySelector('[data-seg="notes"]').getAttribute("aria-expanded"), "true");
  // Opened by hand, then a reload: hidden behind the closed line until its segment opens.
  line.querySelector('[data-seg="report"]').click();
  merged.previousElementSibling.click();
  assert.deepEqual(readOpened("s1"), ["T1:input:4"]);
  history.remove();
  const again = page().history;
  const reloaded = report(GUARD, { lineKey: "T1:input:4" });
  again.append(ANSWER(), reloaded, ...fragment(LINE("a: 1")), peer());
  await tick();
  const closed = lineOf(again);
  assert.ok(segs(closed).every((b) => b.getAttribute("aria-expanded") === "false"), "the line starts closed");
  assert.ok(reloaded.classList.contains("quiet-hidden") && !reloaded.classList.contains("folded"));
  closed.querySelector('[data-seg="report"]').click();
  assert.ok(!reloaded.classList.contains("quiet-hidden") && !reloaded.classList.contains("folded"), "open once its segment is");
  again.remove();
  clearFolds();
});

test("no self-feeding with a line: a settle that changes nothing writes nothing, open or closed", async () => {
  clearFolds();
  const { history, runs } = page();
  history.append(ANSWER(), ...fragment(LINE("a: 1", true)), report("x\nx2", { lineKey: "K1" }), peer(), ...fragment(LINE("b: 2")));
  await tick();
  for (const open of [false, true]) {
    if (open) lineOf(history).querySelector('[data-seg="peer:Claude"]').click();
    await tick();
    const seen = [];
    const watch = new MutationObserver((records) => seen.push(...records));
    watch.observe(history, { childList: true, subtree: true, attributes: true, characterData: true });
    runs.settle();
    await tick();
    watch.disconnect();
    assert.equal(seen.length, 0, open ? "open" : "closed");
  }
  history.remove();
});

test("a report's row is the panel row in a line and Build 1's own row alone; the child's session names it", async () => {
  clearFolds();
  const { history } = page();
  const text = "session: ab12cd34-0000\nstatus: answered\n---\nThe guard is in.\nmore";
  const merged = report(text, { lineKey: "K1" });
  history.append(ANSWER(), merged);
  await tick();
  const row = merged.previousElementSibling;
  assert.ok(row.matches(".answer-fold.report:not(.compact)"));
  history.append(...fragment(LINE("a: 1")));
  await tick();
  assert.ok(row.matches(".compact.report-row.in-line:not(.report)"));
  assert.deepEqual([...row.children].map((c) => c.textContent), ["child ab12cd", "", "The guard is in.", "5 lines"]);
  history.lastElementChild.remove();
  history.lastElementChild.remove();
  await tick();
  assert.ok(row.matches(".answer-fold.report:not(.compact):not(.in-line)"), "alone again: Build 1's row");
  history.remove();
});

// An agent's opening as the reload draws it (MessageDisplay's agent: true):
// the driver's or a visitor's, its origin label the bubble's.
function agentOpening(text, { turnId = "T5", label = "agent claude", agent = true } = {}) {
  return elementOf(userBubbleTemplate({ content: text, turn_id: turnId, agent }, { label }));
}

test("an agent's opening is a report's row: closed by default, its origin label and first line, opened kept by `<turn>:prompt`", async () => {
  clearFolds();
  const first = page();
  const text = `Fix the flaky spec\n${lines(40)}`;
  const opening = agentOpening(text);
  first.history.append(opening, ANSWER());
  await tick();
  const row = opening.previousElementSibling;
  assert.equal(first.history.querySelectorAll(".answer-fold").length, 1, "one row: the agent's, no prompt row too");
  assert.ok(opening.classList.contains("folded"));
  assert.ok(row.matches(".answer-fold.agent-row.report.folded:not(.prompt)"));
  assert.equal(row.textContent, "agent claude · Fix the flaky spec\u00a0· 41 lines");
  assert.equal(answerKey(opening), "T5:prompt");
  row.click();
  assert.ok(!opening.classList.contains("folded"));
  assert.deepEqual(readOpened("s1"), ["T5:prompt"]);
  first.history.remove();

  const again = page();
  const reloaded = agentOpening(text);
  const short = agentOpening("session: ab12cd34\nwhat broke?", { turnId: "T6", label: "session ab12cd34" });
  again.history.append(reloaded, ANSWER(), short);
  await tick();
  assert.ok(!reloaded.classList.contains("folded"), "opened stays open over a reload");
  assert.ok(short.classList.contains("folded"), "a short one closes too");
  assert.equal(short.previousElementSibling.textContent, "session ab12cd34 · session: ab12cd34\u00a0· 2 lines",
               "no delegate report header strip: its first line as sent");
  again.history.remove();
  clearFolds();
});

test("an agent's opening joins a run line as its segment, '<origin label>: <first line>' (a 'session:' line in its body names nothing)", async () => {
  clearFolds();
  const { history } = page();
  const opening = agentOpening("session: zz99\nlook at this\nmore", { label: "agent codex" });
  history.append(ANSWER(), opening, ...fragment(LINE("a: 1")));
  await tick();
  const line = history.querySelector(".agent-line");
  assert.ok(line, "a line");
  assert.deepEqual(segWords(line), ["agent codex: session: zz99", "1 note"]);
  assert.ok(line.querySelector('[data-seg="report"]').matches(".seg-report.seg-said"), "its words give way first");
  const row = opening.previousElementSibling;
  assert.ok(row.matches(".compact.report-row.in-line"));
  assert.deepEqual([...row.children].map((c) => c.textContent), ["agent codex", "", "session: zz99", "3 lines"]);
  history.remove();
  clearFolds();
});

test("live and reload draw an agent's opening the same row: the live bubble from its turn_started, the reload's from its saved mark", async () => {
  clearFolds();
  const text = `Fix the flaky spec\n${lines(30)}`;
  const live = page();
  const bubbles = createBubbles({
    historyEl: live.history, appendToHistory: (el) => live.history.appendChild(el), isNearBottom: () => true,
    turnDom: { holds: () => false, steer: () => false, settleFold: () => {} },
    findInTurnRoots: (selector) => [...live.history.querySelectorAll(selector)], shownTexts: createShownTexts(),
    liveTurn: { unmatchedMerge: false, wakeStart: false, timing: { el: null } }, selected: () => "s1", clientId: "me",
  });
  bubbles.applyPromptOps({ type: "turn_enqueued", enqueued_id: "e1", prompt: text, client_id: "agent:claude" });
  const bubble = bubbles.applyPromptOps({ type: "turn_started", prompt: text, turn_id: "T5", agent: true, origin: { enqueued_id: "e1", client_id: "agent:claude" } });
  await tick();
  const liveRow = bubble.previousElementSibling;
  assert.ok(liveRow.matches(".answer-fold.agent-row.report.folded"));
  assert.equal(live.history.querySelectorAll(".answer-fold").length, 1);
  live.history.remove();

  const reload = page();
  const saved = agentOpening(text, { label: clientLabel("agent:claude") });
  reload.history.append(saved);
  await tick();
  assert.equal(saved.previousElementSibling.textContent, liveRow.textContent);
  assert.equal(saved.previousElementSibling.className, liveRow.className);
  reload.history.remove();
  clearFolds();
});

test("not an agent item: the owner's prompt (a short one no row, a long one the open prompt row) and a merged agent line", async () => {
  clearFolds();
  const { history } = page();
  const owner = agentOpening("short", { agent: false, label: null, turnId: "T8" });
  const long = agentOpening(lines(40), { agent: false, label: null, turnId: "T9" });
  const steer = elementOf(userBubbleTemplate({ content: lines(40), source: "agent:codex" }, { label: "agent codex", state: "steered" }));
  history.append(owner, ANSWER(), long, ANSWER(), steer);
  await tick();
  assert.ok(!owner.previousElementSibling?.matches?.(".answer-fold"));
  assert.ok(long.previousElementSibling.matches(".answer-fold.prompt:not(.agent-row)"));
  assert.ok(!long.classList.contains("folded"));
  assert.ok(!steer.previousElementSibling?.matches?.(".answer-fold"), "a merged line: no turn id, no row");
  history.remove();
  clearFolds();
});

test("one segment per peer by the name it shows: an older answer with no data-peer-name joins the same segment", async () => {
  const older = peer({ serial: 2 });
  older.removeAttribute("data-peer-name");
  assert.deepEqual(segments([peer({ serial: 1, verdict: "OK", summary: "ok" }), older]).map((s) => s.label), ["Claude ×2"]);
});

test("the line is a labelled group; a tap on another segment moves the focus off a row it hides", async () => {
  clearFolds();
  const { history } = page();
  history.append(ANSWER(), report("x\nx2", { lineKey: "K1" }), peer());
  await tick();
  const line = lineOf(history);
  assert.equal(line.getAttribute("role"), "group");
  assert.equal(line.getAttribute("aria-label"), "agent run");
  const peerSeg = line.querySelector('[data-seg="peer:Claude"]');
  peerSeg.click();
  const row = history.querySelector(".answer-fold.peer");
  row.focus();
  const reportSeg = line.querySelector('[data-seg="report"]');
  reportSeg.click();
  assert.ok(document.activeElement === reportSeg, "the focus goes to the tapped segment");
  history.remove();
});

test("a settle redraws no row whose item didn't change; a text change inside one redraws its row", async () => {
  clearFolds();
  const { history, runs } = page();
  const merged = report(GUARD, { lineKey: "K1" });
  history.append(ANSWER(), merged);
  await tick();
  const row = merged.previousElementSibling;
  const label = row.querySelector(".answer-fold-label");
  label.textContent = "stale";
  runs.settle();
  assert.equal(label.textContent, "stale", "an unchanged item's row isn't drawn again");
  merged.querySelector(".origin-label").append(" (late)");
  await tick();
  assert.match(row.textContent, /delegate report \(late\)/);
  history.remove();
});


// The fold rule (docs/internals/web-frontend.md, How each kind starts): a
// closed item of one short line is as short as its row, so it gets none.
test("a report or a closed opening of one short line takes no row: it shows as it is and ends a run", async () => {
  clearFolds();
  const { history } = page();
  const done = agentOpening("done, tests green", { turnId: "T1", label: "agent codex" });
  const merged = report("Added the guard.", { lineKey: "T2:input:3" });
  const long = agentOpening(`One long line ${"x".repeat(200)}`, { turnId: "T3", label: "schedule" });
  const notes = fragment(LINE("a: 1"));
  history.append(ANSWER(), done, ...notes, ANSWER(), merged, ANSWER(), long);
  await tick();
  for (const el of [done, merged]) {
    assert.ok(!el.previousElementSibling?.matches?.(".answer-fold"), "no row");
    assert.ok(!el.classList.contains("folded") && !el.classList.contains("quiet-hidden"), "shown open");
  }
  assert.ok(!history.querySelector(".agent-line"), "it ends the run: the note after it is its own notes row");
  assert.ok(notes[0].previousElementSibling.matches(".quiet-notes:not(.agent-line)"));
  assert.ok(long.previousElementSibling.matches(".answer-fold.agent-row.report.folded"), "a long one-line keeps its row");
  history.remove();
  clearFolds();
});

test("a closed opening's text that arrives after its bubble: it takes its row then", async () => {
  clearFolds();
  const { history } = page();
  const opening = agentOpening("Read the CI log", { turnId: "T1", label: "schedule" });
  history.append(ANSWER(), opening);
  await tick();
  assert.ok(!opening.previousElementSibling?.matches?.(".answer-fold"), "one line: no row yet");
  opening.removeAttribute("data-copy-source");
  opening.querySelector(".user-message").textContent = `Read the CI log\n${lines(5)}`;
  await tick();
  assert.ok(opening.previousElementSibling.matches(".answer-fold.agent-row.report.folded"));
  assert.ok(opening.classList.contains("folded"));
  history.remove();
  clearFolds();
});

test("a closed opening's row and segment words: a quote or code first is skipped; none left, the sender and size alone", async () => {
  clearFolds();
  const { history } = page();
  const quoted = agentOpening("> Error: page.waitForResponse: Timeout\n> at stage.spec.js:412\n\nsame bug as yesterday?",
    { turnId: "T1", label: "chi send" });
  const code = agentOpening("```\nnpm run e2e\n```", { turnId: "T2", label: "chi send" });
  history.append(ANSWER(), quoted, ANSWER(), code, ANSWER());
  await tick();
  assert.equal(quoted.previousElementSibling.textContent, "chi send · same bug as yesterday?\u00a0· 4 lines");
  assert.equal(code.previousElementSibling.textContent, "chi send\u00a0· 3 lines");
  // In a line: the compact row's summary, the segment's words.
  const notes = fragment(LINE("a: 1"));
  quoted.after(...notes);
  await tick();
  const line = lineOf(history);
  assert.deepEqual(segWords(line), ["chi send: same bug as yesterday?", "1 note"]);
  assert.deepEqual([...quoted.previousElementSibling.children].map((c) => c.textContent),
    ["chi send", "", "same bug as yesterday?", "4 lines"]);
  history.remove();
  clearFolds();
});

test("segments: one opening says its sender and first line, several openings 'N messages', reports alone 'N reports'", () => {
  const schedule = agentOpening("Read the CI log for main.\nSkip known flakes.", { turnId: "T1", label: "schedule" });
  const codex = agentOpening("Review the diff\nplease", { turnId: "T2", label: "agent codex" });
  const words = (items) => segments(items).map((s) => [s.label, !!s.said]);
  assert.deepEqual(words([schedule]), [["schedule: Read the CI log for main.", true]]);
  assert.deepEqual(words([schedule, codex]), [["2 messages", false]]);
  assert.deepEqual(words([report(GUARD, { lineKey: "K1" }), codex]), [["2 messages", false]]);
  assert.deepEqual(words([report(GUARD, { lineKey: "K1" })]), [["1 report", false]]);
  assert.deepEqual(words([report(GUARD, { lineKey: "K1" }), report(GUARD, { lineKey: "K2" })]), [["2 reports", false]]);
});
