import test from "node:test";
import assert from "node:assert/strict";
import {
  ageWord, groupsOf, lineParts, rowLines, sameBreak, settled, sinceText, startsFolded, waitsCount, without,
} from "../../../lib/samagotchi/web/public/away_model.js";

const row = (over = {}) => ({ id: "a", group: "finished", name: "Receipt layout", state: "finished", kind: null, text: "It fits.", age_s: 3600,
  draft: false, wrote: null, ...over });
const list = (rows, over = {}) => ({ since_s: 7200, fixed: true, opened: 0, more: 0, rows,
  counts: { need: rows.filter((r) => r.group === "need").length, finished: rows.filter((r) => r.group === "finished").length }, ...over });
const said = (r, draft) => rowLines(r, draft).map((l) => [l.who, l.text].filter(Boolean).join(" "));

test("a row's words by group and state", () => {
  const need = (kind, text) => said(row({ group: "need", state: "waiting", kind, text }));
  assert.deepEqual(need("question", "Which reader do we test first?"), ["Which reader do we test first?"]);
  assert.deepEqual(need("approval", "approve: execute `rake labels:clear SHOP=demo`"), ["Allow: rake labels:clear SHOP=demo"]);
  assert.deepEqual(need("approval", "approve: publish the page"), ["Allow: publish the page"]);
  assert.deepEqual(need("card", null), ["waiting for you"]);

  assert.deepEqual(said(row()), ["It fits."]);
  assert.deepEqual(said(row({ text: null })), ["finished"]);
  assert.deepEqual(said(row({ state: "failed", text: "server error" })), ["failed: server error"]);
  assert.deepEqual(said(row({ state: "failed", text: null })), ["failed"]);
  assert.deepEqual(said(row({ state: "stopped", text: "loop-guard" })), ["stopped by loop-guard"]);

  const run = (over) => said(row({ group: "running", ...over }));
  assert.deepEqual(run({ state: "running", text: "running specs" }), ["running specs"]);
  assert.deepEqual(run({ state: "running", text: null }), ["working"]);
  assert.deepEqual(run({}), ["Finished: It fits."], "it ended while the list is up: said, not moved");
  assert.deepEqual(run({ state: "failed", text: null }), ["failed"]);
});

test("in the middle of: the owner's own line, then the unsent text, else how it stands now", () => {
  const middle = (over, draft) => said(row({ group: "middle", wrote: { text: "Make it skip.", age_s: 7000 }, ...over }), draft);
  assert.deepEqual(middle({ state: "idle", text: null }), ["You wrote: Make it skip."]);
  assert.deepEqual(middle({}), ["You wrote: Make it skip.", "Finished: It fits."]);
  assert.deepEqual(middle({ state: "running", text: "running specs" }), ["You wrote: Make it skip.", "Still running: running specs"]);
  assert.deepEqual(middle({ state: "running", text: null }), ["You wrote: Make it skip.", "Still running"]);
  assert.deepEqual(middle({ draft: true }, { text: " And show\na note ", here: true }), ["You wrote: Make it skip.", "Not sent yet: And show a note"]);
  assert.deepEqual(middle({ draft: true }, { text: "", here: true }), ["You wrote: Make it skip.", "Not sent yet: an image"]);
  assert.deepEqual(middle({ draft: true }), ["You wrote: Make it skip.", "Not sent yet: on another device"]);
  assert.deepEqual(middle({ draft: true }, { gone: true }), ["You wrote: Make it skip.", "Finished: It fits."], "sent or deleted here since");
  assert.deepEqual(middle({ wrote: null }), ["Finished: It fits."]);
  assert.deepEqual(middle({ wrote: null, state: "idle", text: null }), [""], "a row has a line, and keeps its height");
  assert.deepEqual(said(row({ group: "need", state: "waiting", text: "Which?", draft: true }), { text: "the B7", here: true }),
    ["Which?", "Not sent yet: the B7"]);
});

test("ages in one short word; yesterday and before by the day", () => {
  const now = new Date(2026, 11, 22, 9, 30).getTime();
  const H = 3600;
  assert.deepEqual([20, 60, 25 * 60, H, 7 * H, 9 * H, 14 * H, 40 * H, 80 * H].map((s) => ageWord(s, now)),
    ["now", "1m", "25m", "1h", "7h", "9h", "yesterday", "2d", "3d"]);
  assert.equal(ageWord(null, now), "");
  assert.deepEqual([50 * 60, 110 * 60, 3 * H, 10 * H].map((s) => sinceText(s, now)), ["50 min", "1 h 50 min", "3 h", "10 h"]);
  assert.equal(sinceText(13 * H + 50 * 60, now), "since yesterday, 19:40");
  assert.equal(sinceText(62 * H, now), "since Sat, 19:30");
  assert.equal(sinceText(12 * 24 * H, now), "since 10 Dec, 09:30");
});

test("the folded line counts what needs you and what finished, the rest is no count", () => {
  assert.deepEqual(lineParts({ need: 2, finished: 0 }), [{ text: "2 need you", need: true }]);
  assert.deepEqual(lineParts({ need: 1, finished: 7 }), [{ text: "1 needs you", need: true }, { text: "7 finished", need: false }]);
  assert.deepEqual(lineParts({ need: 0, finished: 0 }), [{ text: "all seen", need: false }]);
  assert.equal(waitsCount(list([row(), row({ id: "b", group: "running" })])), 1);
  assert.equal(waitsCount({ ...list([row({ id: "b", group: "running" })], { more: 2 }), counts: { need: 0, finished: 2 } }), 0, "those without a row keep no list, as on chi web");
});

test("the groups in their order, only those with a row", () => {
  const rows = [row({ id: "n", group: "need" }), row({ id: "m", group: "middle" }), row({ id: "r", group: "running" })];
  assert.deepEqual(groupsOf(rows).map((g) => [g.title, g.rows.length]), [["Needs you", 1], ["You were in the middle of", 1], ["Still running", 1]]);
});

test("an opened session's rows leave at once, but one that still waits", () => {
  const before = list([row({ id: "n", group: "need" }), row({ id: "a" }), row({ id: "b" })]);
  const after = without(before, "a");
  assert.deepEqual([after.rows.map((r) => r.id), after.counts, after.opened], [["n", "b"], { need: 1, finished: 1 }, 1]);
  assert.deepEqual(without(before, "n"), { ...before, opened: 1 });
});

test("once the list is fixed the rows on screen keep their places and none comes", () => {
  const shown = [row({ id: "r", group: "running", state: "running" }), row({ id: "a" })];
  const next = [row({ id: "late" }), row({ id: "r", text: "Done." }), row({ id: "a", age_s: 3700 })];
  assert.deepEqual(settled(shown, next).map((r) => [r.id, r.group, r.age_s]), [["r", "running", 3600], ["a", "finished", 3700]]);
});

test("the same break by its start, though every answer counts its seconds anew", () => {
  assert.equal(sameBreak(1_000_000, 1_002_000), true);
  assert.equal(sameBreak(1_000_000, 1_000_000 + 45 * 60 * 1000), false);
  assert.equal(sameBreak(null, 1), false);
});

test("a list starts as one line: opened from already, worked here since the return, or scrolled up", () => {
  const starts = (over) => startsFolded({ opened: 0, sinceMs: 7200_000, workedAgo: null, atEnd: true, ...over });
  assert.equal(starts({}), false);
  assert.equal(starts({ opened: 1 }), true);
  assert.equal(starts({ workedAgo: 500 }), true);
  assert.equal(starts({ workedAgo: 7200_000 }), false, "the last thing done before the break");
  assert.equal(starts({ workedAgo: 9_000_000 }), false);
  assert.equal(starts({ atEnd: false }), true);
});
