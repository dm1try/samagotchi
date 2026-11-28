// The rows of what agents write to each other (agent_rows.js): its words,
// and its import cycle with answer_fold.js loading in either order.
import "./dom_shim.js";
import test from "node:test";
import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import path from "node:path";
import { fileURLToPath } from "node:url";

const here = path.dirname(fileURLToPath(import.meta.url));
const lib = path.join(here, "../../../lib/samagotchi/web/public");

const rows = await import("../../../lib/samagotchi/web/public/agent_rows.js");
const fold = await import("../../../lib/samagotchi/web/public/answer_fold.js");

// A fresh node that imports +first+, then +second+, and prints both
// modules' export counts: a top-level use of the other side's binding throws
// in one of the two orders.
function loadInOrder(first, second) {
  const code = `await import(${JSON.stringify(path.join(here, "dom_shim.js"))});
    const a = await import(${JSON.stringify(path.join(lib, first))});
    const b = await import(${JSON.stringify(path.join(lib, second))});
    console.log(Object.keys(a).length > 0 && Object.keys(b).length > 0 ? "loaded" : "empty");`;
  return execFileSync(process.execPath, ["--input-type=module", "-e", code], { encoding: "utf8" }).trim();
}

test("agent_rows.js and answer_fold.js load in either order (the reportLabel re-export is an import cycle)", () => {
  assert.equal(loadInOrder("agent_rows.js", "answer_fold.js"), "loaded");
  assert.equal(loadInOrder("answer_fold.js", "agent_rows.js"), "loaded");
});

test("reportLabel: the same function from both modules (answer_fold.js keeps it for a cached importer)", () => {
  assert.equal(fold.reportLabel, rows.reportLabel);
  assert.equal(rows.reportLabel("session: ab12\nstatus: done\n---\n# Added the guard\nmore", "delegate report"),
               "delegate report · Added the guard");
});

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
