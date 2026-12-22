import "./dom_shim.js";
import test from "node:test";
import assert from "node:assert/strict";
import {
  chipLabelText, FLASH_MARKS, flashOf, foldedRowText, frameTarget, handOffDue, handOffOrder, placeKind, QUEUED_CHILDREN, QUEUED_ROWS, headlineOf, inUseFrom, isPlain, liveSlots, MARKS, miniToolText, phaseLabel, placeFor, stageCollapsed, stepSlotText, stepsText, toolKind, trailFlashText, trailItemText, trailMark, trailTone,
} from "../../../lib/samagotchi/web/public/stage_model.js";
import { newTurn, takeAnswer } from "../../../lib/samagotchi/web/public/turn_model.js";
import * as model from "../../../lib/samagotchi/web/public/turn_model.js";
import { applyEvent } from "./turn_feed.js";

function turnOf(...events) {
  const turn = newTurn();
  applyEvent(turn, { type: "turn_started" });
  for (const e of events) applyEvent(turn, e);
  return turn;
}
const started = (it, ci, tool, title) => ({ type: "tool_call_started", iteration: it, call_index: ci, tool, params: `p${ci}`, ...(title ? { title } : {}) });
const done = (it, ci, tool, status = "ok") => ({ type: "tool_call_completed", iteration: it, call_index: ci, tool, output: "x", activity: { status } });

test("toolKind: read-like, edit, exec, other", () => {
  for (const t of ["read", "memory_read", "web_fetch", "task_get", "task_list", "list_sessions"]) assert.equal(toolKind(t), "read");
  for (const t of ["edit", "write", "memory_write"]) assert.equal(toolKind(t), "edit");
  for (const t of ["execute", "task_create", "task_wait", "task_stop", "delegate", "delegate_result"]) assert.equal(toolKind(t), "exec");
  assert.equal(toolKind("mcp_chrome_screenshot"), "other");
  assert.equal(toolKind(undefined), "other");
});

test("liveSlots: thinking first, headline from the thinking sentence, no tool yet", () => {
  const turn = turnOf({ type: "generation_chunk", iteration: 1, thinking: "Hmm. Let me see", text: "" });
  const slots = liveSlots(turn, { thinking: "Hmm." });
  assert.equal(slots.phase, "thinking");
  assert.equal(slots.step, 1);
  assert.deepEqual(slots.headline, { text: "Hmm.", thinking: true });
  assert.equal(slots.tool, null);
  assert.deepEqual(slots.trail, []);
  assert.deepEqual(slots.ticks, []);
});

test("liveSlots: narration wins the headline; a running tool is the tool row; the phase says so", () => {
  const turn = turnOf(
    { type: "generation_chunk", iteration: 1, thinking: "t.", text: "Let me look." },
    { type: "generation_completed" },
    started(1, 1, "execute", "rspec a"),
  );
  const slots = liveSlots(turn, { narration: "Let me look.", thinking: "t." });
  assert.equal(slots.phase, "running a tool");
  assert.deepEqual(slots.headline, { text: "Let me look.", thinking: false });
  assert.deepEqual(slots.tool, { name: "execute", title: "rspec a", kind: "exec" });
  assert.deepEqual(slots.ticks, [{ kind: "exec", status: "running", step: 0 }]);
});

test("trailItemText: the shown text and the hover — the command when there is one, else the whole line", () => {
  assert.deepEqual(trailItemText({ name: "read", title: "lib/a.rb", status: "ok" }),
    { text: "✓ read lib/a.rb", hover: "✓ read lib/a.rb" });
  assert.deepEqual(trailItemText({ name: "execute", title: "rspec", status: "ok", command: "cd x && rspec" }),
    { text: "✓ execute rspec", hover: "cd x && rspec" });
  assert.deepEqual(trailItemText({ name: "edit", title: "b.rb", status: "error" }),
    { text: "✕ edit b.rb", hover: "✕ edit b.rb" });
  assert.deepEqual(trailItemText({ name: "task_wait", title: "t1", status: "stopped" }),
    { text: "■ task_wait t1", hover: "■ task_wait t1" });
  // No title: the mark and the name only.
  assert.deepEqual(trailItemText({ name: "mcp_x", status: "ok" }), { text: "✓ mcp_x", hover: "✓ mcp_x" });
});

test("trailFlashText: the whole flash line, shown and hovered", () => {
  assert.deepEqual(trailFlashText({ kind: "warn", text: "rate limit soon" }, "⚠"),
    { text: "⚠ rate limit soon", hover: "⚠ rate limit soon" });
  assert.deepEqual(trailFlashText({ kind: "info", text: "memory saved" }, "ℹ"),
    { text: "ℹ memory saved", hover: "ℹ memory saved" });
});

test("liveSlots: the trail is the last three finished calls, newest last, a file's title without its dir", () => {
  const turn = turnOf(
    started(1, 1, "read", "lib/a.rb"), done(1, 1, "read"),
    started(1, 2, "edit", "lib/web/b.rb"), done(1, 2, "edit", "error"),
    { type: "generation_started", iteration: 2 },
    started(2, 1, "execute", "cd x && rspec spec/c_spec.rb"), done(2, 1, "execute"),
    started(2, 2, "mcp_x"), done(2, 2, "mcp_x"),
    started(2, 3, "read", "lib/d.rb"),
  );
  const slots = liveSlots(turn);
  assert.deepEqual(slots.trail, [
    { name: "edit", title: "b.rb", status: "error" },
    { name: "execute", title: "cd x && rspec spec/c_spec.rb", status: "ok" },
    { name: "mcp_x", title: "p2", status: "ok" },
  ]);
  assert.equal(slots.step, 2);
  assert.deepEqual(slots.ticks.map((t) => [t.kind, t.status, t.step]), [
    ["read", "ok", 0], ["edit", "error", 0], ["exec", "ok", 1], ["other", "ok", 1], ["read", "running", 1],
  ]);
  assert.deepEqual(slots.tool, { name: "read", title: "lib/d.rb", kind: "read" });
});

test("liveSlots: writing while the step's narration streams, waiting for you with a card, the end phases", () => {
  const writing = turnOf({ type: "generation_chunk", iteration: 1, thinking: "t", text: "Let me" });
  assert.equal(liveSlots(writing).phase, "writing");
  const plain = turnOf({ type: "generation_chunk", iteration: 1, text: "Hello" });
  assert.equal(liveSlots(plain).phase, "writing the answer");
  assert.equal(liveSlots(plain, { pending: true }).phase, "waiting for you");
  assert.equal(liveSlots(plain, { ended: "completed" }).phase, "answered");
  assert.equal(liveSlots(plain, { ended: "canceled" }).phase, "canceled");
  assert.equal(liveSlots(plain, { ended: "failed" }).phase, "failed");
  assert.equal(liveSlots(plain, { ended: "gone" }).phase, "failed");
  assert.deepEqual(liveSlots(newTurn()).headline, { text: "…", thinking: false });
});

test("liveSlots: the now row's quiet word while no call runs, none once the turn has ended", () => {
  const thinking = turnOf({ type: "generation_chunk", iteration: 1, thinking: "Hmm." });
  assert.equal(liveSlots(thinking).quiet, "thinking…");
  const writing = turnOf({ type: "generation_chunk", iteration: 1, thinking: "t", text: "Let me" });
  assert.equal(liveSlots(writing).quiet, "writing…");
  for (const ended of ["completed", "canceled", "failed"]) {
    assert.equal(liveSlots(thinking, { ended }).quiet, "", ended);
    assert.equal(liveSlots(writing, { ended }).quiet, "", ended);
  }
});

test("liveSlots: at the end an answer-only step is no step (as the block summary counts)", () => {
  const turn = turnOf(started(1, 1, "read"), done(1, 1, "read"), { type: "generation_started", iteration: 2 }, { type: "generation_chunk", iteration: 2, text: "Done." });
  assert.equal(liveSlots(turn).step, 2);
  applyEvent(turn, { type: "turn_completed" });
  takeAnswer(turn, turn.gens[1]);
  assert.equal(liveSlots(turn, { ended: "completed" }).step, 1);
});

test("liveSlots: a completed turn with no answer (turn_summary.empty_answer) reads no answer, not answered", () => {
  const turn = turnOf({ type: "generation_chunk", iteration: 1, thinking: "Hmm." });
  applyEvent(turn, { type: "turn_completed" });
  assert.equal(liveSlots(turn, { ended: "completed", emptyAnswer: true }).phase, "no answer");
  assert.equal(liveSlots(turn, { ended: "completed" }).phase, "answered");
  // Only a completed turn: a canceled or failed one keeps its own word.
  assert.equal(liveSlots(turn, { ended: "canceled", emptyAnswer: true }).phase, "canceled");
  assert.equal(liveSlots(turn, { ended: "failed", emptyAnswer: true }).phase, "failed");
  // Not over yet: the flag means nothing.
  assert.equal(liveSlots(turn, { emptyAnswer: true }).phase, "thinking");
});

test("trailTone: error and blocked red, stopped amber, as their rows; ok and unknown none", () => {
  assert.equal(trailTone("error"), "error");
  assert.equal(trailTone("blocked"), "blocked");
  assert.equal(trailTone("stopped"), "stopped");
  assert.equal(trailTone("ok"), "");
  assert.equal(trailTone(undefined), "");
});

test("isPlain: one step, no thinking, no tool rows, not over", () => {
  assert.equal(isPlain(turnOf({ type: "generation_chunk", iteration: 1, text: "Hi" })), true);
  assert.equal(isPlain(turnOf()), true);
  assert.equal(isPlain(turnOf({ type: "generation_chunk", iteration: 1, thinking: "t", text: "" })), false);
  assert.equal(isPlain(turnOf(started(1, 1, "read"))), false);
  assert.equal(isPlain(turnOf({ type: "generation_chunk", iteration: 1, text: "a" }, { type: "generation_started", iteration: 2 }, { type: "generation_chunk", iteration: 2, text: "b" })), false);
  assert.equal(isPlain(null), false);
});

test("inUseFrom: pointer, focus, selection, or a touch/scroll in the last 4 s", () => {
  const base = { pointerIn: false, lastTouchMs: 0, focusInside: false, selectionInside: false, nowMs: 100000 };
  assert.equal(inUseFrom(base), false);
  assert.equal(inUseFrom({ ...base, pointerIn: true }), true);
  assert.equal(inUseFrom({ ...base, focusInside: true }), true);
  assert.equal(inUseFrom({ ...base, selectionInside: true }), true);
  assert.equal(inUseFrom({ ...base, lastTouchMs: 96001 }), true);
  assert.equal(inUseFrom({ ...base, lastTouchMs: 96000 }), false);
});

test("handOffDue: 1.5 s not in use after the end, nothing pending; in use resets the quiet clock", () => {
  const at = (nowMs, over = {}) => handOffDue({ ended: true, pending: false, inUse: false, quietSinceMs: null, nowMs, ...over });
  assert.deepEqual(at(1000), { due: false, quietSinceMs: 1000 });
  assert.deepEqual(at(2400, { quietSinceMs: 1000 }), { due: false, quietSinceMs: 1000 });
  assert.deepEqual(at(2500, { quietSinceMs: 1000 }), { due: true, quietSinceMs: 1000 });
  assert.deepEqual(at(2500, { quietSinceMs: 1000, inUse: true }), { due: false, quietSinceMs: null });
  assert.deepEqual(at(2500, { quietSinceMs: 1000, pending: true }), { due: false, quietSinceMs: null });
  assert.deepEqual(at(2500, { quietSinceMs: 1000, ended: false }), { due: false, quietSinceMs: null });
});

test("handOffOrder: prompt, block, extras in arrival order, answer, timing, end line, kept cards", () => {
  const order = handOffOrder({ prompt: "P", block: "B", extras: ["x1", "x2"], answer: ["think", "A"], timing: "T", end: "E", kept: ["k1"] });
  assert.deepEqual(order, ["P", "B", "x1", "x2", "think", "A", "T", "E", "k1"]);
  // A reminder turn has no prompt bubble; a plain answer no block.
  assert.deepEqual(handOffOrder({ prompt: null, block: null, extras: [], answer: ["A"], timing: "T" }), ["A", "T"]);
});

test("placeFor: a turn opened in the history takes its rows there; a card that waits and a queued line stay with the stage", () => {
  assert.equal(placeFor({ live: true, handingOff: false, kind: "row", opened: true }), "opened");
  assert.equal(placeFor({ live: true, handingOff: false, kind: "waits", opened: true }), "stage");
  assert.equal(placeFor({ live: true, handingOff: false, kind: "queued", opened: true }), "queued");
  assert.equal(placeFor({ live: true, handingOff: false, kind: "recap", opened: true }), "history");
  assert.equal(placeFor({ live: true, handingOff: true, kind: "row", opened: true }), "history");
});

test("placeFor: the stage's extras while a turn is live, else the history; the recap always the history", () => {
  assert.equal(placeFor({ live: true, handingOff: false, kind: "card" }), "stage");
  assert.equal(placeFor({ live: true, handingOff: false, kind: "row", opened: false }), "stage");
  assert.equal(placeFor({ live: true, handingOff: true, kind: "card" }), "history");
  assert.equal(placeFor({ live: false, handingOff: false, kind: "command" }), "history");
  assert.equal(placeFor({ live: true, handingOff: false, kind: "recap" }), "history");
});

test("placeFor: a line queued for after the turn goes after the running turn (the stage's queued slot), not into it", () => {
  assert.equal(placeFor({ live: true, handingOff: false, kind: "queued" }), "queued");
  // No turn in the stage (between turns): the history's end, after the turn.
  assert.equal(placeFor({ live: false, handingOff: false, kind: "queued" }), "history");
  assert.equal(placeFor({ live: true, handingOff: true, kind: "queued" }), "history");
});

test("placeKind: a queued prompt (delivery queue) and a queued command are queued; a recap a recap; the rest rows", () => {
  const el = (selectors) => ({ matches: (sel) => selectors.some((s) => sel.split(", ").includes(s)) });
  assert.equal(placeKind(el(['.bubble.user.queued[data-delivery="queue"]'])), "queued");
  assert.equal(placeKind(el([".bubble.command.queued"])), "queued");
  assert.equal(placeKind(el([".bubble.command.running"])), "queued");
  assert.equal(placeKind(el([".bubble.recap"])), "recap");
  assert.equal(placeKind(el([])), "row");
  assert.equal(placeKind({}), "row");
});

test("placeKind: a card that waits (pending question, continue offer, asking card, warning) waits; an answered one is a row; an opened turn keeps the waiting ones in the stage", () => {
  document.body.innerHTML = `
    <details class="bubble question" id="q"></details>
    <details class="bubble question answered" id="qa"></details>
    <details class="bubble question cancelled" id="qc"></details>
    <div class="bubble continue" id="c"></div>
    <div class="plugin-card" data-in-turn="1" id="ask"><button class="card-action">Nudge</button></div>
    <div class="plugin-card" data-in-turn="1" id="asked"></div>
    <div class="plugin-card warn" id="warn"></div>
    <div class="bubble note" id="note"></div>`;
  const kind = (id) => placeKind(document.getElementById(id));
  assert.deepEqual(["q", "c", "ask", "warn"].map(kind), ["waits", "waits", "waits", "waits"]);
  assert.deepEqual(["qa", "qc", "asked", "note"].map(kind), ["row", "row", "row", "row"]);
  const where = (id) => placeFor({ live: true, handingOff: false, kind: kind(id), opened: true });
  assert.equal(where("q"), "stage");
  assert.equal(where("warn"), "stage");
  assert.equal(where("qa"), "opened");
  assert.equal(where("note"), "opened");
});

test("handOffOrder: the lines queued for after the turn come last, after its end", () => {
  const order = handOffOrder({ prompt: "P", block: "B", extras: ["x"], answer: ["A"], timing: "T", end: "E", kept: ["k"], queued: ["q1", "q2"] });
  assert.deepEqual(order, ["P", "B", "x", "A", "T", "E", "k", "q1", "q2"]);
});

test("headlineOf: the newest sentence as plain text, syntax-only lines skipped", () => {
  const table = "## Plan\n\n| file | change |\n|---|---|\n";
  assert.equal(headlineOf(table, false), "file · change");
  assert.equal(headlineOf("Fixed it.\n```js\n", false), "Fixed it.");
  assert.equal(headlineOf("# Heading only", true), "Heading only");
  assert.equal(headlineOf("**Done**. Next: **more", false), "Done.");
  assert.equal(headlineOf("", false), "");
});

test("headlineOf: a line of code inside a fence is no headline, open or closed", () => {
  assert.equal(headlineOf("Here is the fix.\n```ruby\nputs value.inspect\n", false), "Here is the fix.");
  assert.equal(headlineOf("Here is the fix.\n```ruby\nputs value.inspect\nexit 1", true), "Here is the fix.");
  assert.equal(headlineOf("Here is the fix.\n```\nfoo. bar.\n```\n", false), "Here is the fix.");
  assert.equal(headlineOf("Before.\n~~~\ncode\n~~~\nAfter the block.\n", false), "After the block.");
  assert.equal(headlineOf("Before.\n```\ncode\n```\nand after", true), "and after");
});

test("flashOf: a hook's notice (warn or info) and a plugin's nudge flash; chi's asking-again row does not", () => {
  assert.deepEqual(flashOf("notice", { hook: "plugin.rb (bundle loop-guard)", text: "thinking repeats itself", level: "warn" }),
    { kind: "warn", text: "loop-guard: thinking repeats itself" });
  assert.deepEqual(flashOf("notice", { hook: "plugin.rb (bundle check-in)", text: "5 tool calls in this turn, no answer yet", level: "info" }),
    { kind: "info", text: "check-in: 5 tool calls in this turn, no answer yet" });
  assert.equal(flashOf("notice", { line: "↻ empty answer, asking again (1/1)" }), null);
  assert.deepEqual(flashOf("steer", { source: "check-in", text: "You've made 3 tool calls" }), { kind: "steer", text: "check-in nudged the model" });
  assert.deepEqual(flashOf("steer", {}), { kind: "steer", text: "nudged the model" });
});

test("flashOf: the applied LLM context edit's ✂ row flashes (its cls, the line without the ✂)", () => {
  assert.deepEqual(flashOf("notice", { line: "✂ forgot 2 outputs · frees ~4.1k tokens", cls: "llm-context", title: "the outputs" }),
    { kind: "edit", text: "forgot 2 outputs · frees ~4.1k tokens" });
  assert.deepEqual(flashOf("notice", { line: "✂ LLM context edited", cls: "llm-context", title: "x" }),
    { kind: "edit", text: "LLM context edited" });
  assert.deepEqual(flashOf("notice", { line: "context trimmed", cls: "llm-context" }),
    { kind: "edit", text: "context trimmed" });
  assert.equal(flashOf("notice", { line: "some other row", cls: "hook-notice" }), null);
});

test("flashOf: the steer-cut row (a message cut in on a thinking-only generation) flashes, its line without the leading ↪", () => {
  assert.deepEqual(flashOf("notice", { line: "↪ cut in for your message", cls: "steer-cut" }), { kind: "steer", text: "cut in for your message" });
  assert.deepEqual(flashOf("notice", { line: "↪ cut in for a message sent with chi send", cls: "steer-cut" }), { kind: "steer", text: "cut in for a message sent with chi send" });
  assert.deepEqual(flashOf("notice", { line: "cut in", cls: "steer-cut" }), { kind: "steer", text: "cut in" });
  assert.equal(flashOf("notice", { line: "", cls: "steer-cut" }), null);
});

test("liveSlots: the running tool and the trail carry a call's full command (for the hover), only when it has one", () => {
  const command = "cd /p && rg -n foo lib |\n  head -5";
  const turn = turnOf(
    { ...started(1, 1, "execute", "rg -n foo lib | head -5"), view: { command } }, done(1, 1, "execute"),
    started(1, 2, "read", "lib/a.rb"), done(1, 2, "read"),
    { ...started(1, 3, "task_create", "npm test"), view: { command: "npm test", cwd: "web" } },
  );
  const slots = liveSlots(turn);
  assert.deepEqual(slots.trail, [
    { name: "execute", title: "rg -n foo lib | head -5", status: "ok", command },
    { name: "read", title: "a.rb", status: "ok" },
  ]);
  assert.deepEqual(slots.tool, { name: "task_create", title: "npm test", kind: "exec", command: "npm test" });
});

test("liveSlots: a running task_wait's tool slot carries its task id (the stop-task button)", () => {
  const turn = turnOf({ ...started(1, 1, "task_wait"), params: 'id="20261004120000-0a1b2c3d"', view: { task_id: "20261004120000-0a1b2c3d" } });
  assert.deepEqual(liveSlots(turn).tool,
    { name: "task_wait", title: 'id="20261004120000-0a1b2c3d"', kind: "exec", taskId: "20261004120000-0a1b2c3d", key: "1:1" });
});

test("liveSlots: a task_wait titled by its task's command keeps its id line (the params) for the hover", () => {
  const turn = turnOf(
    { ...started(1, 1, "task_get", "npm test"), params: 'id="t1"' }, done(1, 1, "task_get"),
    { ...started(1, 2, "task_wait", "npm test · up to 600s"), params: 'id="t1" timeout="600"', view: { task_id: "t1" } },
  );
  const slots = liveSlots(turn);
  assert.deepEqual(slots.trail, [{ name: "task_get", title: "npm test", status: "ok", command: 'id="t1"' }]);
  assert.deepEqual(slots.tool,
    { name: "task_wait", title: "npm test · up to 600s", kind: "exec", command: 'id="t1" timeout="600"', taskId: "t1", key: "1:2" });
});

test("trailMark: a call a Stop cut is ■, not a failure's ✕", () => {
  assert.equal(trailMark("ok"), "✓");
  assert.equal(trailMark("error"), "✕");
  assert.equal(trailMark("blocked"), "✕");
  assert.equal(trailMark("stopped"), "■");
});

// The reply that asked: a question or an approval blocks its call, whose
// row runs in the last gen while the card waits.
const ASKED = "I found two config files: dev.yml uses 3000.\nprod.yml uses 8080. They disagree.";
const askingTurn = () => turnOf(
  { type: "generation_chunk", iteration: 1, thinking: "t.", text: `${ASKED}\n\n` },
  { type: "generation_completed" },
  started(1, 1, "ask_user_question", "Which one?"),
);

// The reply that asked is the lead-in bubble's text now (stage_asking.js,
// turn_model.js askingText/askingRefs); the live slots have no asking text.
test("askingText: a blocking card's asking reply, whole (newlines kept, trimmed); the live slots just wait", () => {
  assert.equal(model.askingText(askingTurn()), ASKED);
  const slots = liveSlots(askingTurn(), { narration: "They disagree.", pending: true });
  assert.equal(slots.phase, "waiting for you");
  assert.equal("asking" in slots, false);
  const ended = askingTurn();
  applyEvent(ended, { type: "turn_completed" });
  assert.equal(model.askingText(ended), "", "none once the turn has ended");
});

test("askingRefs: a question's refs on the asking step, only while its text asks", () => {
  const refs = [{ match: "dev.yml", kind: "issue", target: { id: "dev.yml" } }];
  const turn = askingTurn();
  assert.equal(model.askingRefs(turn), null);
  assert.ok(model.questionRefs(turn, refs));
  assert.deepEqual(model.askingRefs(turn), refs);
  // An empty or a non-array list keeps what the step has.
  model.questionRefs(turn, []);
  model.questionRefs(turn, "x");
  assert.deepEqual(model.askingRefs(turn), refs);
  applyEvent(turn, { type: "turn_completed" });
  assert.equal(model.askingRefs(turn), null);
  assert.equal(model.questionRefs(turn, refs), null);
});

test("askingText: a thinking-only asking step has no earlier step's text; the headline stays its thinking sentence", () => {
  const turn = turnOf(
    { type: "generation_chunk", iteration: 1, text: "Earlier narration." },
    { type: "generation_completed" },
    started(1, 1, "read"), done(1, 1, "read"),
    { type: "generation_started", iteration: 2 },
    { type: "generation_chunk", iteration: 2, thinking: "Ask them." },
    { type: "generation_completed" },
    started(2, 1, "ask_user_question"),
  );
  assert.equal(model.askingText(turn), "");
  const slots = liveSlots(turn, { thinking: "Ask them.", pending: true });
  assert.deepEqual(slots.headline, { text: "Ask them.", thinking: true });
  assert.equal(slots.phase, "waiting for you");
});

test("askingText: a hook's question with no running row in the last gen (asked before its call, or between steps) has none", () => {
  const before = turnOf({ type: "generation_chunk", iteration: 1, text: "Let me edit it." }, { type: "generation_completed" });
  assert.equal(model.askingText(before), "");
  const after = turnOf(
    { type: "generation_chunk", iteration: 1, text: "Reading." }, { type: "generation_completed" },
    started(1, 1, "read"), done(1, 1, "read"),
  );
  assert.equal(model.askingText(after), "");
  assert.equal(liveSlots(after, { pending: true }).phase, "waiting for you");
});

test("frameTarget: grow-only while holding a turn", () => {
  const frame = { holding: true, collapsed: false, cap: 400 };
  assert.equal(frameTarget({ ...frame, natural: 200, held: null }), 200);
  assert.equal(frameTarget({ ...frame, natural: 260, held: 200 }), 260);
  // A smaller content keeps the held height.
  assert.equal(frameTarget({ ...frame, natural: 120, held: 260 }), 260);
});

test("frameTarget: the cap clamps, and a cap that rises again doesn't bring the old height back", () => {
  const frame = { holding: true, collapsed: false };
  assert.equal(frameTarget({ ...frame, natural: 500, held: null, cap: 400 }), 400);
  const clamped = frameTarget({ ...frame, natural: 300, held: 360, cap: 250 });
  assert.equal(clamped, 250);
  assert.equal(frameTarget({ ...frame, natural: 200, held: clamped, cap: 400 }), 250);
  // New content grows it again.
  assert.equal(frameTarget({ ...frame, natural: 320, held: clamped, cap: 400 }), 320);
});

test("frameTarget: collapsed or not holding a turn: the content's own height (null)", () => {
  assert.equal(frameTarget({ natural: 200, held: 300, cap: 400, holding: true, collapsed: true }), null);
  assert.equal(frameTarget({ natural: 200, held: 300, cap: 400, holding: false, collapsed: false }), null);
});

test("QUEUED_CHILDREN: each queued row selector, among a parent's own children", () => {
  assert.equal(QUEUED_ROWS.split(", ").length, 3);
  assert.equal(QUEUED_CHILDREN, ':scope > .bubble.user.queued[data-delivery="queue"], :scope > .bubble.command.queued, :scope > .bubble.command.running');
});

test("stepsText: one step, many steps", () => {
  assert.equal(stepsText(1), "1 step");
  assert.equal(stepsText(0), "0 steps");
  assert.equal(stepsText(3), "3 steps");
});

test("chipLabelText: steps and calls, the time only when given", () => {
  assert.equal(chipLabelText({ steps: 1, calls: 1 }), "1 step · 1 tool call");
  assert.equal(chipLabelText({ steps: 2, calls: 0, elapsed: "" }), "2 steps · 0 tool calls");
  assert.equal(chipLabelText({ steps: 3, calls: 5, elapsed: "4.2s" }), "3 steps · 5 tool calls · 4.2s");
});

test("stepSlotText: the step it is on while running; the count at the end unless the chip shows", () => {
  assert.equal(stepSlotText({ step: 2, ended: false, chipHidden: false }), "step 2");
  assert.equal(stepSlotText({ step: 1, ended: true, chipHidden: true }), "1 step");
  assert.equal(stepSlotText({ step: 3, ended: true, chipHidden: false }), "");
});

test("miniToolText: the running call only on a collapsed stage, its command as the hover", () => {
  const tool = { name: "execute", title: "ls +1", command: "ls && pwd" };
  assert.deepEqual(miniToolText({ collapsed: true, tool }), { text: "execute ls +1", title: "ls && pwd" });
  assert.deepEqual(miniToolText({ collapsed: true, tool: { name: "read", title: "a.rb" } }), { text: "read a.rb", title: "" });
  assert.deepEqual(miniToolText({ collapsed: false, tool }), { text: "", title: "" });
  assert.deepEqual(miniToolText({ collapsed: true, tool: null }), { text: "", title: "" });
});

test("stageCollapsed: the user's choice, unless a ref's show-in-turn opened the stage", () => {
  assert.equal(stageCollapsed({ choice: true, revealed: false }), true);
  assert.equal(stageCollapsed({ choice: false, revealed: false }), false);
  assert.equal(stageCollapsed({ choice: true, revealed: true }), false);
  assert.equal(stageCollapsed({ choice: false, revealed: true }), false);
});

test("stageCollapsed: in the asking form only the fold of that card, whatever the choice", () => {
  const card = {};
  assert.equal(stageCollapsed({ choice: true, revealed: false, asking: card, askingFold: null }), false);
  assert.equal(stageCollapsed({ choice: false, revealed: true, asking: card, askingFold: card }), true);
  assert.equal(stageCollapsed({ choice: true, revealed: false, asking: card, askingFold: {} }), false, "an old fold never matches");
  assert.equal(stageCollapsed({ choice: true, revealed: false, asking: null, askingFold: card }), true, "the form ended: the choice");
});

test("foldedRowText: the waiting question's first line folded, else the running call, else nothing", () => {
  const tool = { name: "ask_user_question", title: 'question="Which?"', command: "" };
  assert.deepEqual(foldedRowText({ collapsed: true, question: " Which file first?\nREADME or CHANGELOG ", tool }),
    { text: "Which file first?", title: "Which file first?\nREADME or CHANGELOG", question: true });
  assert.deepEqual(foldedRowText({ collapsed: true, question: "", tool }), { text: 'ask_user_question question="Which?"', title: "", question: false });
  assert.deepEqual(foldedRowText({ collapsed: false, question: "Which?", tool }), { text: "", title: "", question: false });
  assert.deepEqual(foldedRowText({ collapsed: true }), { text: "", title: "", question: false });
});

test("MARKS and FLASH_MARKS: an ended phase's mark, a flash's mark", () => {
  assert.equal(MARKS.answered, "✓");
  assert.equal(MARKS["no answer"], "∅");
  assert.equal(MARKS["running a tool"], undefined);
  assert.equal(trailFlashText({ text: "careful" }, FLASH_MARKS.warn).text, "⚠ careful");
  assert.equal(FLASH_MARKS.steer, "↪");
});

test("foldedRowText: with check-in docked (running) the row says the running call unfolded too; folded, its title", () => {
  const tool = { name: "read", title: "tmp/ci.log" };
  assert.deepEqual(foldedRowText({ collapsed: false, question: "50 tool calls", tool, running: true }), { text: "read tmp/ci.log", title: "", question: false });
  assert.deepEqual(foldedRowText({ collapsed: true, question: "50 tool calls", tool, running: true }), { text: "50 tool calls", title: "50 tool calls", question: true });
  assert.deepEqual(foldedRowText({ collapsed: false, question: "", tool: null, running: true }), { text: "", title: "", question: false });
});

test("foldedRowText: check-in's running call gets its live clock in the row", () => {
  const tool = { name: "execute", title: "sleep 40", startedAt: 0 };
  assert.deepEqual(foldedRowText({ collapsed: false, tool, running: true, now: 12_000 }),
    { text: "execute sleep 40", title: "", question: false, clock: "0:12" });
  assert.deepEqual(foldedRowText({ collapsed: false, tool: { name: "execute", title: "sleep 40" }, running: true }),
    { text: "execute sleep 40", title: "", question: false });
});

test("phaseLabel: writing while check-in is docked and the step's text streams; else the phase's own word", () => {
  assert.equal(phaseLabel({ phase: "waiting for you", asksFront: true, streaming: "writing" }), "writing");
  assert.equal(phaseLabel({ phase: "waiting for you", asksFront: true, streaming: "writing the answer" }), "writing");
  assert.equal(phaseLabel({ phase: "waiting for you", asksFront: true, streaming: "running a tool" }), "waiting for you");
  assert.equal(phaseLabel({ phase: "waiting for you", asksFront: false, streaming: "writing" }), "waiting for you");
  assert.equal(phaseLabel({ phase: "thinking" }), "thinking");
});
