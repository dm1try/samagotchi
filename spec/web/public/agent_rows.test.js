// The rows of what agents write to each other (agent_rows.js): its words.
import "./dom_shim.js";
import test from "node:test";
import assert from "node:assert/strict";

const rows = await import("../../../lib/samagotchi/web/public/agent_rows.js");

test("makeAgentRow / drawAgentRow: a report's label and size, a peer's four parts, folded from the bubble's class", () => {
  const report = document.createElement("div");
  report.className = "bubble user folded";
  report.dataset.source = "delegate_report";
  report.textContent = "Added the guard\nline 2";
  const row = rows.makeAgentRow(document, report);
  rows.drawAgentRow(row, report);
  assert.ok(row.matches("button.answer-fold.report.folded"));
  assert.equal(row.getAttribute("aria-expanded"), "false");
  assert.deepEqual([...row.children].map((s) => s.textContent), ["Added the guard", " · 2 lines"]);

  const peer = document.createElement("div");
  peer.className = "bubble note peer-answer";
  peer.innerHTML = '<div class="peer-head"><span class="peer-who">Claude answered</span><span class="peer-verdict changes">CHANGES</span></div>'
    + '<div class="note-text">phase A: VERDICT CHANGES, 2 issues</div><div class="peer-text" data-peer-md="a\nb">a b</div>';
  const prow = rows.makeAgentRow(document, peer);
  rows.drawAgentRow(prow, peer);
  assert.ok(prow.matches("button.answer-fold.peer:not(.folded)"));
  assert.deepEqual([...prow.children].map((s) => s.textContent), ["Claude", "changes", "phase A: 2 issues", "2 lines"]);
  assert.equal(rows.peerName(peer), "Claude");
  assert.equal(rows.peerVerdict(peer), "CHANGES");
});
