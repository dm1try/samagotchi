// A peer's answer as a closed row (peer_row.js's words, answer_fold.js's
// fourth kind; agent_runs.js owns the row): the summary without its verdict, the length of the peer's
// own text, closed by default, opened by hand kept per session, a jump
// opens it, the arrival motion on the row.
import "./dom_shim.js";
import test from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";

for (const k of ["MutationObserver", "localStorage"]) {
  if (!(k in globalThis)) globalThis[k] = window[k];
}

const { peerRowWords, summaryWithoutVerdict } = await import("../../../lib/samagotchi/web/public/peer_row.js");
const { FOLD_PREFIX, answerKey, installAnswerFold, readOpened } = await import("../../../lib/samagotchi/web/public/answer_fold.js");
const { installAgentRuns } = await import("../../../lib/samagotchi/web/public/agent_runs.js");
const { revealInHistory } = await import("../../../lib/samagotchi/web/public/history_reveal.js");
const { elementOf, noteBubbleTemplate } = await import("../../../lib/samagotchi/web/public/turn_html.js");

const tick = () => new Promise((resolve) => setTimeout(resolve, 0));

function clearFolds() {
  for (let i = localStorage.length - 1; i >= 0; i--) {
    const key = localStorage.key(i);
    if (key?.startsWith(FOLD_PREFIX)) localStorage.removeItem(key);
  }
}

// One case table, two runners (spec/peer_note_spec.rb runs PeerNote.said over it): the port can't drift.
const SAID_CASES = JSON.parse(readFileSync(new URL("../../fixtures/peer_said_cases.json", import.meta.url), "utf8"));

test("summaryWithoutVerdict: the server's verdict mark goes, at the end, in the middle, tidied; another word or a template stays (the shared cases)", () => {
  for (const { summary, verdict, said } of SAID_CASES) assert.equal(summaryWithoutVerdict(summary, verdict), said, JSON.stringify(summary));
});

test("peerRowWords: the server's said wins over the summary; without it, the summary without its verdict", () => {
  assert.equal(peerRowWords({ verdict: "OK", summary: "phase A: VERDICT OK", said: "from the server" }).summary, "from the server");
  assert.equal(peerRowWords({ verdict: "OK", summary: "phase A: VERDICT OK" }).summary, "phase A");
  assert.equal(peerRowWords({ verdict: "OK", summary: "VERDICT OK", said: "", first: "Looks right." }).summary, "Looks right.");
});

test("peerRowWords: the name, the verdict as a lower-case word, the summary or the first line, the length or none", () => {
  assert.deepEqual(peerRowWords({ name: "Claude", verdict: "CHANGES", summary: "phase A: VERDICT CHANGES, 2 issues", first: "x", lines: 21 }),
                   { name: "Claude", verdict: "changes", summary: "phase A: 2 issues", size: "21 lines" });
  assert.deepEqual(peerRowWords({ name: "Codex", verdict: null, summary: "", first: "I read the diff.", lines: 1 }),
                   { name: "Codex", verdict: "", summary: "I read the diff.", size: "1 line" });
  assert.deepEqual(peerRowWords({ name: "Claude", verdict: "OK", summary: "VERDICT OK", first: "Looks right.", lines: null }),
                   { name: "Claude", verdict: "ok", summary: "Looks right.", size: "" });
});

const BODY = "1. **The route** misses a 404.\n2. `item_id` isn't checked.\n3. The reset path has no spec.";
const content = (body = BODY) => `Message #4 from your peer agent Claude …\n[PEER MESSAGE from Claude]\n${body}\n[END PEER MESSAGE]\nAnswer your user.`;
const note = ({ summary = "phase A: VERDICT CHANGES, 2 issues", verdict = "CHANGES", said, serial = 4, inline = true, turnStart = false, body = BODY } = {}) =>
  elementOf(noteBubbleTemplate({
    content: content(body), label: "note from claude", turn_start: turnStart, turn_id: turnStart ? "T7" : undefined,
    at: "2026-11-28T10:00:00Z",
    peer: { peer: "claude", label: "Claude", summary, serial, verdict, said, box: serial ? "inbox" : undefined, inline },
  }));

function page({ session = "s1" } = {}) {
  const history = document.createElement("div");
  document.body.append(history);
  installAnswerFold({ historyEl: history, sessionId: () => session, projectRoot: () => "/p", motion: () => false });
  installAgentRuns({ historyEl: history, sessionId: () => session, projectRoot: () => "/p", motion: () => false });
  return { history };
}

const parts = (row) => ["name", "verdict", "summary", "size"].map((p) => row.querySelector(`.answer-fold-${p}`).textContent);

test("the page: the row's summary is the server's said when the note has one (PeerNote.said), else made from the summary", async () => {
  clearFolds();
  const { history } = page();
  const el = note({ said: "phase A (the server's)" });
  history.append(el);
  await tick();
  assert.deepEqual(parts(el.previousElementSibling), ["Claude", "changes", "phase A (the server's)", "3 lines"]);
  history.remove();
});

test("answerKey: a peer answer's name and serial, else its wake turn's opening id, else none", () => {
  assert.equal(answerKey(note()), "peer:claude#4");
  assert.equal(answerKey(note({ serial: null, turnStart: true })), "peer@T7");
  assert.equal(answerKey(note({ serial: null })), null);
});

test("the page: a peer answer, short too, is a closed row before its bubble; a tap opens it (kept in `open`), a second closes it", async () => {
  clearFolds();
  const { history } = page();
  const el = note();
  history.append(el);
  await tick();
  const row = el.previousElementSibling;
  assert.ok(row.matches("button.answer-fold.peer.folded"));
  assert.ok(el.classList.contains("folded"));
  assert.equal(row.getAttribute("aria-expanded"), "false");
  assert.equal(row.title, "Show the answer");
  assert.deepEqual(parts(row), ["Claude", "changes", "phase A: 2 issues", "3 lines"]);
  row.click();
  assert.ok(!el.classList.contains("folded"));
  assert.equal(row.getAttribute("aria-expanded"), "true");
  assert.deepEqual(parts(row), ["Claude", "changes", "phase A: 2 issues", "3 lines"], "open, the same line is the top edge");
  assert.ok(el.classList.contains("under-row"), "under its row: CSS drops the bubble's own head and summary");
  assert.deepEqual(readOpened("s1"), ["peer:claude#4"]);
  row.click();
  assert.ok(el.classList.contains("folded"));
  assert.deepEqual(readOpened("s1"), []);
  row.click();
  history.remove();

  // A reload draws it open (opened by hand); another session's stays closed.
  const again = page();
  const reloaded = note();
  again.history.append(reloaded);
  await tick();
  assert.ok(!reloaded.classList.contains("folded"));
  again.history.remove();
  const other = page({ session: "s2" });
  const there = note();
  other.history.append(there);
  await tick();
  assert.ok(there.classList.contains("folded"));
  other.history.remove();
  clearFolds();
});

test("the page: no summary, the first line of the peer's text; no text, no length; no verdict, no word; no key, no row", async () => {
  clearFolds();
  const { history } = page();
  const bare = note({ summary: "", verdict: null, serial: 5 });
  const held = note({ summary: "phase B", verdict: null, serial: 6, inline: false });
  const keyless = note({ serial: null });
  history.append(bare, held, keyless);
  await tick();
  assert.deepEqual(parts(bare.previousElementSibling), ["Claude", "", "The route misses a 404.", "3 lines"]);
  assert.deepEqual(parts(held.previousElementSibling), ["Claude", "", "phase B", ""]);
  assert.ok(!keyless.previousElementSibling?.matches(".answer-fold"));
  assert.ok(!keyless.classList.contains("folded"));
  history.remove();
  clearFolds();
});

test("the page: a jump into a closed peer answer opens it, not saved; its arrival plays on the row, not the hidden bubble", async () => {
  clearFolds();
  const { history } = page();
  const el = note({ turnStart: true });
  history.appendChild(el);
  el.classList.add("ts-arrive");
  await tick();
  const row = el.previousElementSibling;
  assert.ok(row.classList.contains("ts-arrive"));
  assert.ok(!el.classList.contains("ts-arrive"));
  revealInHistory(el.querySelector(".peer-text"));
  await tick();
  assert.ok(!el.classList.contains("folded"));
  assert.equal(row.getAttribute("aria-expanded"), "true");
  assert.deepEqual(readOpened("s1"), [], "a jump's open isn't saved");
  history.remove();
  clearFolds();
});

test("the page: one in the stage has no row; it gets its row, closed, when it moves into the history", async () => {
  clearFolds();
  const { history } = page();
  const stage = document.createElement("div");
  history.append(stage);
  const el = note({ turnStart: true });
  stage.append(el);
  await tick();
  assert.ok(!el.classList.contains("folded"));
  assert.ok(!el.classList.contains("under-row"), "in the stage it draws as it is");
  assert.equal(history.querySelectorAll(".answer-fold").length, 0);
  history.append(el);
  await tick();
  assert.ok(el.previousElementSibling.matches(".answer-fold.peer.folded"));
  history.remove();
  clearFolds();
});
