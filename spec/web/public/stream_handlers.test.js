import "./dom_shim.js";
import test from "node:test";
import assert from "node:assert/strict";
import { createStreamHandlers } from "../../../lib/samagotchi/web/public/stream_handlers.js";
import { createGapClock } from "../../../lib/samagotchi/web/public/time_gaps.js";
import { createSessionStore } from "../../../lib/samagotchi/web/public/session_store.js";
import { elementOf, noteBubbleTemplate } from "../../../lib/samagotchi/web/public/turn_html.js";

const ME = "tab-me";

// A page with recording hooks: every hook and view method pushes its name
// and arguments onto +calls+; the open session and its fields can change
// between events (page.open), as a session switch does.
function fakePage({ selected = "s1", running = false, read = null, notice = true } = {}) {
  const calls = [];
  const rec = (name, ret) => (...args) => {
    calls.push([name, ...args]);
    return typeof ret === "function" ? ret(...args) : ret;
  };
  // The page's session store; page.current reads it, and setting it is a
  // session switch (forgetSession's replaceCurrent).
  const store = createSessionStore({
    initial: { model: "qwen", ctxWindow: 1000, llmContext: null, timing: { tokens: null, turnRecords: [] } },
  });
  const page = {
    calls,
    selected,
    get current() { return store.current; },
    set current(fields) { store.replaceCurrent(fields); },
    capabilities: {},
    guess: false,
    composerText: "",
    // The switch's own redraws are the page's (forgetSession), not a
    // handler's: not recorded.
    open(id, fields = {}) {
      page.selected = id;
      const before = calls.length;
      page.current = { model: "other", ctxWindow: 1000, llmContext: null, timing: { tokens: null, turnRecords: [] }, ...fields };
      calls.splice(before);
    },
    names: () => calls.map((c) => c[0]),
  };
  const liveTurn = {
    running,
    failedText: null,
    timing: { setNote: rec("timing.setNote"), detach: rec("timing.detach"), start: rec("timing.start") },
    releaseDisplay: rec("liveTurn.releaseDisplay"),
  };
  const historyEl = {
    scrollHeight: 0, scrollTop: 0, clientHeight: 0,
    querySelector: () => null,
  };
  const deps = {
    selected: () => page.selected,
    store,
    clientId: ME,
    capabilities: () => page.capabilities,
    historyEl,
    liveTurn,
    turnDom: new Proxy({}, { get: (_, name) => rec(`turnDom.${String(name)}`, name === "notice" ? notice : undefined) }),
    shownTexts: { turnStarted: rec("shownTexts.turnStarted") },
    questionCards: new Proxy({}, { get: (_, name) => rec(`questionCards.${String(name)}`) }),
    contextChips: { refresh: rec("contextChips.refresh") },
    placeVerdict: rec("placeVerdict"),
    restoreVerify: rec("restoreVerify"),
    restoreRevise: rec("restoreRevise"),
    sentIds: new Set(),
    earlyRestores: new Map(),
    stream: {
      takeGuess: () => {
        const guess = page.guess;
        page.guess = false;
        return guess;
      },
      restart: rec("stream.restart"),
    },
    composer: {
      empty: () => !page.composerText.trim(),
      refill: rec("composer.refill", (text) => { page.composerText = text; }),
      setChips: rec("composer.setChips"),
      commandsRead: rec("composer.commandsRead"),
    },
    getSession: rec("getSession", read || (async () => ({ messages: [] }))),
    commandBubble: rec("commandBubble", null),
    findInTurnRoots: rec("findInTurnRoots", []),
    applyPromptOps: rec("applyPromptOps", "bubble"),
    readTurnEnd: rec("readTurnEnd", async () => {}),
    resync: rec("resync", async () => {}),
  };
  for (const name of [
    "showSteers", "markRecapStale", "setTurnRunning", "setLiveStatus", "endTurnView", "appendChunk",
    "applyFinalMarkdown", "refreshTimingFromSession", "makeUserBubble", "addEndBubble", "addCommandBubble", "addNoteBubble",
    "setUsedMemories", "showRecap", "showGuardrailWarning", "showHookNotice", "onInitEvent", "upsertCard", "refreshCardBodies",
  ]) deps[name] = rec(name);
  // The page's redraws, registered as app.js registers them, recorded under
  // the names the page called them by.
  store.on("infoBar", rec("updateInfoBar"));
  store.on("settingsPanel", rec("settingsControl.refresh"));
  return { page, deps, handlers: createStreamHandlers(deps), liveTurn };
}

test("a block fix's word goes to block_fix.js, and nowhere when the page has none", () => {
  const { handlers, deps } = fakePage();
  const heard = [];
  handlers.block_fix({ turn_id: "t1", state: "fixed" });
  const withFix = createStreamHandlers({ ...deps, blockFix: (data) => heard.push(data) });
  withFix.block_fix({ turn_id: "t1", state: "fixed" });
  assert.deepEqual(heard, [{ turn_id: "t1", state: "fixed" }]);
});

test("every stream event type has its handler", () => {
  const { handlers } = fakePage();
  assert.deepEqual(Object.keys(handlers).sort(), [
    "answer_display", "block_fix", "card", "chips_updated", "command_queued", "command_ran", "command_started", "context_added", "context_status", "continue_offered",
    "continue_resolved", "empty_answer_retry", "generation_chunk", "generation_completed", "generation_retrying",
    "generation_started", "guardrail_warning", "hook_notice", "input_merged", "llm_context_edited", "merged_input", "objectives_updated",
    "participants_changed", "pending_input_merged", "plugin_init_finished", "plugin_init_started", "plugin_init_wait", "prompt_restored",
    "question_answered", "question_cancelled", "question_relay", "question_requested", "recap_ready", "reminder_injected",
    "reset", "side_usage", "snapshot", "steer_cut", "tool_call_completed", "tool_call_started", "turn_canceled", "turn_completed",
    "turn_dequeued", "turn_enqueued", "turn_failed", "turn_settled", "turn_started", "used_memories_updated", "verdict_recorded",
    "working_set_updated",
  ]);
});

test("turn_completed places a recorded verdict after ending the live turn", async () => {
  const { handlers, page } = fakePage({ running: true });
  const verdict = {
    anchor: { turn_id: "source", quote: "claim" }, verdict: "confirmed", reason: "supported",
    by: null, check_turn_id: "check",
  };

  await handlers.turn_completed({ type: "turn_completed", verdict });

  assert.deepEqual(page.calls.filter(([name]) => name === "placeVerdict"), [["placeVerdict", verdict]]);
});

test("turn_completed with revises stamps its prompt (data-revises; the running turn's id: the event names none), as a reload draws it", async () => {
  const { deps, liveTurn } = fakePage({ running: true });
  liveTurn.timing.turnId = "t2";
  const mine = document.createElement("div");
  mine.dataset.turnId = "t2";
  const other = document.createElement("div");
  other.dataset.turnId = "t1";
  deps.findInTurnRoots = () => [other, mine];
  await createStreamHandlers(deps).turn_completed({ type: "turn_completed", revises: { turn_id: "t1" } });
  assert.equal(mine.dataset.revises, "t1");
  assert.equal(other.dataset.revises, undefined);
});

test("turn_completed of a Verify turn marks its prompt (data-verify), by the event's turn_id, verdict or not", async () => {
  const { deps, liveTurn } = fakePage({ running: true });
  liveTurn.timing.turnId = "stale";
  const mine = document.createElement("div");
  mine.dataset.turnId = "t2";
  const other = document.createElement("div");
  other.dataset.turnId = "stale";
  deps.findInTurnRoots = () => [other, mine];
  await createStreamHandlers(deps).turn_completed({ type: "turn_completed", turn_id: "t2", verify: true });
  assert.equal(mine.dataset.verify, "1");
  assert.equal(other.dataset.verify, undefined);
  assert.equal(mine.dataset.revises, undefined);
});

test("verdict_recorded places a Verify fresh child's verdict on its card", () => {
  const { handlers, page } = fakePage();
  const verdict = { verdict: "confirmed", fresh: true, of: "check", check_turn_id: "fresh-check" };

  handlers.verdict_recorded({ type: "verdict_recorded", verdict });

  assert.deepEqual(page.calls.filter(([name]) => name === "placeVerdict"), [["placeVerdict", verdict]]);
});

test("participants_changed reads the owner's participants again; with no panel, it is ignored", () => {
  assert.doesNotThrow(() => fakePage().handlers.participants_changed({ participants: [] }));
  let reloads = 0;
  const page = fakePage();
  const handlers = createStreamHandlers({ ...page.deps, participantsControl: { reload: () => { reloads += 1; } } });
  handlers.participants_changed({ participants: [], joined: [], left: [] });
  assert.equal(reloads, 1);
});

test("working_set_updated goes to the working set; with it off (none), it is ignored", () => {
  const off = fakePage();
  assert.doesNotThrow(() => off.handlers.working_set_updated({ items: [], at: 2 }));
  const page = fakePage();
  const got = [];
  const handlers = createStreamHandlers({ ...page.deps, workingSet: { update: (snapshot) => got.push(snapshot) } });
  handlers.working_set_updated({ items: [{ kind: "file", key: "/a", state: "stale" }], at: 4, event_seq: 9 });
  assert.deepEqual(got, [{ items: [{ kind: "file", key: "/a", state: "stale" }], at: 4 }]);
});

test("a chunk goes to the turn block; its ctx lands on the session open at that moment", () => {
  const { page, handlers } = fakePage();
  const first = page.current;
  handlers.generation_chunk({ text: "hi", thinking: "", counts: { total_tokens: 120, context_window_tokens: 1000 } });
  assert.equal(first.ctxPct, 12);
  // A session switch mid-stream: the handlers read the new session's fields.
  page.open("s2");
  handlers.generation_chunk({ text: "there", thinking: "", counts: { total_tokens: 300, context_window_tokens: 1000 } });
  assert.equal(page.current.ctxPct, 30);
  assert.equal(first.ctxPct, 12);
  assert.deepEqual(page.names().filter((n) => n === "turnDom.chunk").length, 2);
  assert.equal(page.names().filter((n) => n === "updateInfoBar").length, 2);
});

test("generation_started and generation_completed set the window, served model and tokens", () => {
  const { page, handlers } = fakePage();
  handlers.generation_started({ context_window_tokens: 8192, context_window_source: "server" });
  assert.equal(page.current.ctxWindow, 8192);
  assert.equal(page.current.ctxWindowSource, "server");
  assert.equal(page.names().filter((n) => n === "updateInfoBar").length, 1);
  handlers.generation_started({ context_window_tokens: 8192, context_window_source: "server" });
  assert.equal(page.names().filter((n) => n === "updateInfoBar").length, 1);
  handlers.generation_completed({ served_model: "q2", requested_model: "q" });
  assert.deepEqual(page.current.served, ["q2", "q", null]);
  assert.equal(page.current.timing.modelSegments, undefined);
  // The server's whole list of rows per model replaces the page's.
  const rows = [{ model_ref: "a:one" }, { model_ref: "b:two" }];
  handlers.generation_completed({ tokens: { prompt_sum: 1 }, model_segments: rows });
  assert.deepEqual(page.current.timing.modelSegments, rows);
  assert.ok(page.names().includes("turnDom.generationCompleted"));
});

test("generation_completed: a served model's id follows the id asked for; another model's stays unset", () => {
  const { page, handlers } = fakePage();
  page.open("s2", { model: "main:served", modelServed: "q4" });
  handlers.generation_completed({ served_model: "q8", requested_model: "q8" });
  assert.equal(page.current.modelServed, "q8");
  page.open("s3", { model: "main:q4", modelServed: null });
  handlers.generation_completed({ requested_model: "q4" });
  assert.equal(page.current.modelServed, null);
});

test("turn_completed appends an unstreamed answer from turn_summary.output", async () => {
  const { page, handlers } = fakePage();
  await handlers.turn_completed({ turn_summary: { output: "answer", empty_answer: null } });

  assert.ok(page.calls.some(([name, text]) => name === "appendChunk" && text === "answer"));
});

// After /model (Engine#announce_switched_context!): the new model's window
// and its %, or usage null when the window didn't resolve.
test("context_status after /model sets the window and the %, and usage null clears the %", () => {
  const { page, handlers } = fakePage();
  page.current.ctxPct = 80;
  handlers.context_status({ usage: { estimated_pct: 10 }, bucket: "under20", context_window_tokens: 128000,
                            context_window_source: "server" });
  assert.equal(page.current.ctxPct, 10);
  assert.equal(page.current.ctxWindow, 128000);
  assert.equal(page.current.ctxWindowSource, "server");

  handlers.context_status({ usage: null, bucket: null, context_window_tokens: null });
  assert.equal(page.current.ctxPct, null);
  assert.equal(page.current.ctxWindow, null);
  assert.equal(page.current.ctxWindowSource, null);
  assert.equal(page.names().filter((n) => n === "updateInfoBar").length, 2);
});

// The old model's window is gone after a switch whose new one didn't
// resolve: a chunk's counts (no window in them) count no % until a window
// comes; a turn's own context_status (no window key) keeps the window.
test("context_status: after an unresolved /model a chunk sets no %, and a turn's estimate keeps the window", () => {
  const { page, handlers } = fakePage();
  page.current.ctxWindow = 8192;
  handlers.context_status({ usage: null, bucket: null, context_window_tokens: null, context_window_source: null });
  handlers.generation_chunk({ text: "x", thinking: "", counts: { prompt_tokens: 6000, completion_tokens: 200, total_tokens: 6200 } });
  assert.equal(page.current.ctxPct, null);
  handlers.generation_started({ context_window_tokens: 32000, context_window_source: "server" });
  handlers.generation_chunk({ text: "y", thinking: "", counts: { prompt_tokens: 6000, completion_tokens: 200, total_tokens: 6200 } });
  assert.equal(page.current.ctxPct, (6200 / 32000) * 100);
  handlers.context_status({ usage: { estimated_pct: 20 }, bucket: "20to40" });
  assert.equal(page.current.ctxPct, 20);
  assert.equal(page.current.ctxWindow, 32000);
});

// The working set's head line: the context's tokens beside its %, from the
// same events, cleared with it.
test("ctxTokens: a chunk's total and a context_status's estimate; usage null clears it with the %", () => {
  const { page, handlers } = fakePage();
  page.current.ctxWindow = 32000;
  handlers.generation_chunk({ text: "x", thinking: "", counts: { prompt_tokens: 6000, completion_tokens: 200, total_tokens: 6200 } });
  assert.equal(page.current.ctxTokens, 6200);
  handlers.context_status({ usage: { estimated_pct: 20, estimated_used_tokens: 6400 }, bucket: "20to40" });
  assert.equal(page.current.ctxTokens, 6400);
  handlers.context_status({ usage: { estimated_pct: 21 }, bucket: "20to40" });
  assert.equal(page.current.ctxTokens, 6400, "an estimate without its tokens keeps them");
  handlers.context_status({ usage: null, bucket: null, context_window_tokens: null });
  assert.equal(page.current.ctxTokens, null);
  assert.equal(page.current.ctxPct, null);
});

// The ctx tooltip's "until the next request" (ctxBarTip): set by a switch's
// unresolved window, gone with a window or when the next request starts.
test("context_status: an unresolved /model marks the window unknown until the next request starts or a window comes", () => {
  const { page, handlers } = fakePage();
  handlers.context_status({ usage: null, bucket: null, context_window_tokens: null });
  assert.equal(page.current.ctxUnknownAfterSwitch, true);
  handlers.generation_started({ context_window_tokens: null });
  assert.equal(page.current.ctxUnknownAfterSwitch, false);
  handlers.context_status({ usage: null, bucket: null, context_window_tokens: null });
  assert.equal(page.current.ctxUnknownAfterSwitch, true);
  handlers.context_status({ usage: { estimated_pct: 10 }, bucket: "under20", context_window_tokens: 128000,
                            context_window_source: "server" });
  assert.equal(page.current.ctxUnknownAfterSwitch, false);
});

test("turn_started on a guessed stream that replays a drawn turn restarts the stream only", () => {
  const { page, handlers } = fakePage();
  page.guess = true;
  page.current.timing.turnRecords = [{ id: "t1" }];
  handlers.turn_started({ type: "turn_started", turn_id: "t1" });
  assert.deepEqual(page.names(), ["stream.restart"]);
  assert.equal(page.guess, false);
});

test("turn_started draws the turn: prompt ops, running, the turn block, the timing line", () => {
  const { page, handlers } = fakePage();
  page.guess = true; // a guess, but a new turn: drawn as any other
  handlers.turn_started({ type: "turn_started", turn_id: "t9", started_at: 5 });
  assert.deepEqual(page.names(), [
    "turnDom.handOff", "markRecapStale", "shownTexts.turnStarted", "applyPromptOps", "setTurnRunning", "setLiveStatus",
    "timing.detach", "turnDom.turnStarted", "timing.start",
  ]);
  const started = page.calls.find((c) => c[0] === "turnDom.turnStarted")[1];
  assert.equal(started.promptBubble, "bubble");
});

test("turn_started marks only p:-prefixed authors as participant turns", () => {
  const participant = fakePage();
  participant.handlers.turn_started({ type: "turn_started", turn_id: "t1", author: "p:reviewer" });
  assert.equal(participant.liveTurn.participantTurn, true);

  const owner = fakePage();
  owner.handlers.turn_started({ type: "turn_started", turn_id: "t2", author: "ownerish" });
  assert.equal(owner.liveTurn.participantTurn, false);
});

test("turn_failed keeps a rolled-back turn's line for its prompt_restored", () => {
  const { handlers, liveTurn } = fakePage();
  handlers.turn_failed({ error: "boom" });
  assert.ok(liveTurn.failedText);
  handlers.turn_failed({ error: "boom", kept_steps: 2 });
  assert.equal(liveTurn.failedText, null);
});

test("turn_failed of a kept turn finishes its timing line from the turn record, as turn_canceled does", () => {
  const { handlers, page } = fakePage({ running: true });
  handlers.turn_failed({ error: "boom" });
  assert.equal(page.calls.filter(([name]) => name === "refreshTimingFromSession").length, 0);
  handlers.turn_failed({ error: "boom", kept_steps: 2 });
  assert.equal(page.calls.filter(([name]) => name === "refreshTimingFromSession").length, 1);
});

// A turn that failed before the Engine's began (Worker#run_engine_turn's
// rescue) sends a turn_failed with no turn_started: no turn to end, its
// line only (its prompt_restored draws it again after the re-read).
test("turn_failed with no turn running draws its line only; with one running it ends that turn", () => {
  const idle = fakePage();
  idle.handlers.turn_failed({ message: "boom", error_kind: "chi_error", summary: "chi error: boom (RuntimeError); details in samagotchi.log" });
  assert.deepEqual(idle.page.names().filter((name) => name !== "updateInfoBar"), ["addEndBubble", "setLiveStatus"]);
  assert.equal(idle.page.calls[0][1], "\u2715 turn failed: chi error: boom (RuntimeError); details in samagotchi.log");
  assert.ok(idle.liveTurn.failedText);

  const busy = fakePage({ running: true });
  busy.handlers.turn_failed({ message: "boom" });
  assert.ok(busy.page.names().includes("endTurnView"));
  assert.ok(!busy.page.names().includes("addEndBubble"));
});

// A continue turn's origin carries its offer turn's enqueued_id (the
// original prompt's bubble key). Its failure ends the running turn's DOM only: no
// prompt_restored follows a continue turn, so no failed bubble reuses the key.
test("turn_failed of a continue turn (origin with the offer turn's enqueued_id) draws no user bubble", () => {
  const { page, handlers } = fakePage({ running: true });
  handlers.turn_failed({ error: "boom", continue: true, origin: { client_id: ME, enqueued_id: "e1" } });
  assert.ok(!page.names().includes("makeUserBubble"));
});

test("prompt_restored: this tab's sent prompt refills an empty composer, then the failed bubble and line", async () => {
  const { page, deps, handlers, liveTurn } = fakePage();
  deps.sentIds.add("e1");
  liveTurn.failedText = "✕ failed";
  await handlers.prompt_restored({ prompt: "again", origin: { client_id: ME, enqueued_id: "e1" } });
  assert.equal(page.composerText, "again");
  assert.deepEqual(page.names(), ["composer.refill", "resync", "makeUserBubble", "addEndBubble"]);
  assert.equal(page.calls[2][2].state, "failed");
  assert.equal(liveTurn.failedText, null);
});

test("prompt_restored: a Verify turn's claim is armed again with its text, for the resend", async () => {
  const { page, deps, handlers } = fakePage();
  deps.sentIds.add("e1");
  const verify = { turn_id: "t-src", quote: "the cache key" };
  await handlers.prompt_restored({ prompt: "Verify this claim", origin: { client_id: ME, enqueued_id: "e1" }, verify });
  assert.deepEqual(page.calls.find(([name]) => name === "restoreVerify"), ["restoreVerify", verify]);
});

test("prompt_restored: a Revise turn's draft is armed again with its text; not into a full composer", async () => {
  const { page, deps, handlers } = fakePage();
  deps.sentIds.add("e1");
  await handlers.prompt_restored({ prompt: "shorter", origin: { client_id: ME, enqueued_id: "e1" }, revises: { turn_id: "t1" } });
  assert.deepEqual(page.calls.find(([name]) => name === "restoreRevise"), ["restoreRevise", { turn_id: "t1" }]);
  const full = fakePage();
  full.deps.sentIds.add("e1");
  full.page.composerText = "typing";
  await full.handlers.prompt_restored({ prompt: "shorter", origin: { client_id: ME, enqueued_id: "e1" }, revises: { turn_id: "t1" } });
  assert.ok(!full.page.names().includes("restoreRevise"));
});

test("prompt_restored: a full composer keeps its text", async () => {
  const { page, deps, handlers } = fakePage();
  deps.sentIds.add("e1");
  page.composerText = "typing";
  await handlers.prompt_restored({ prompt: "again", origin: { client_id: ME, enqueued_id: "e1" } });
  assert.equal(page.composerText, "typing");
  assert.ok(!page.names().includes("composer.refill"));
  assert.ok(!page.names().includes("restoreVerify"));
});

test("command_ran: a /model run sets the ref and alias and draws its bubble", async () => {
  const { page, handlers } = fakePage();
  page.open("s2", { model: "old" });
  await handlers.command_ran({ line: "/model small", output: "ok", model_name: "box:gemma-small", model_alias: "small", client_id: ME });
  assert.equal(page.current.model, "box:gemma-small");
  assert.equal(page.current.modelAlias, "small");
  assert.equal(page.current.served, null);
  assert.deepEqual(page.names(), ["updateInfoBar", "commandBubble", "addCommandBubble"]);
});

test("command_ran: switching aliases on one ref updates the bar and picker; /thinking keeps the alias", async () => {
  const { page, deps } = fakePage();
  page.open("s2", { model: "box:gemma", modelAlias: "quick" });
  const syncedAliases = [];
  const handlers = createStreamHandlers({
    ...deps,
    syncModelPick: () => syncedAliases.push(page.current.modelAlias),
  });

  await handlers.command_ran({
    line: "/model fast", output: "ok", model_name: "box:gemma",
    model_alias: "fast", client_id: ME,
  });

  assert.deepEqual([page.current.model, page.current.modelAlias], ["box:gemma", "fast"]);
  assert.deepEqual(syncedAliases, ["fast"]);
  assert.equal(page.names().filter((name) => name === "updateInfoBar").length, 1);

  await handlers.command_ran({
    line: "/thinking low", output: "ok", model_name: "box:gemma",
    model_alias: "fast", thinking: "low", client_id: ME,
  });

  assert.deepEqual([page.current.model, page.current.modelAlias, page.current.thinking], ["box:gemma", "fast", "low"]);
  assert.deepEqual(syncedAliases, ["fast", "fast"]);
  assert.equal(page.names().filter((name) => name === "updateInfoBar").length, 2);
});

test("command_ran from an older worker leaves the ref display without an alias", async () => {
  const { page, handlers } = fakePage();
  page.open("s2", { model: "old", modelAlias: "stale" });
  await handlers.command_ran({ line: "/model new", output: "ok", model_name: "new", client_id: ME });
  assert.equal(page.current.model, "new");
  assert.equal(page.current.modelAlias, null);
});

test("command_ran: a /reload's command list replaces the session's, from any tab; others leave it", async () => {
  const { page, handlers } = fakePage();
  page.open("s2", { model: "m", commands: [{ name: "/spikey" }] });
  await handlers.command_ran({ line: "/reload spikey", output: "spikey reloaded", model_name: "m", client_id: "web:other", changed: ["commands"],
                               commands: [{ name: "/spikey-four" }] });
  assert.deepEqual(page.current.commands, [{ name: "/spikey-four" }]);
  await handlers.command_ran({ line: "/title x", output: "title: x", model_name: "m", client_id: ME, changed: ["title"] });
  assert.deepEqual(page.current.commands, [{ name: "/spikey-four" }]);
  assert.equal(page.names().filter((name) => name === "composer.commandsRead").length, 1, "the saved drafts are checked by the new names");
});

test("command_ran: a served model's id comes with the model; a switch to another model clears it", async () => {
  const { page, handlers } = fakePage();
  page.open("s2", { model: "main:q4" });
  await handlers.command_ran({ line: "/model main:served", output: "ok", model_name: "main:served", model_served: "q8", client_id: ME });
  assert.deepEqual([page.current.model, page.current.modelServed], ["main:served", "q8"]);
  await handlers.command_ran({ line: "/model main:q4", output: "ok", model_name: "main:q4", client_id: ME });
  assert.deepEqual([page.current.model, page.current.modelServed], ["main:q4", null]);
});

test("an alias of main:served: command_ran's id shows it as served, and each generation's id follows", async () => {
  const { page, handlers } = fakePage();
  page.open("s2", { model: "main:q4" });
  await handlers.command_ran({ line: "/model splash", output: "ok", model_name: "splash", model_served: "q4", client_id: ME });
  assert.deepEqual([page.current.model, page.current.modelServed], ["splash", "q4"]);
  handlers.generation_completed({ served_model: "q8", requested_model: "q8" });
  assert.equal(page.current.modelServed, "q8");
});

test("command_ran: this tab's busy command comes back into an empty composer, not another tab's or over a draft", async () => {
  const busy = { line: "/foo\n> q\n\nmy note", status: "busy", output: "busy: wait for the turn to end" };
  const { page, handlers } = fakePage();
  await handlers.command_ran({ ...busy, client_id: ME });
  assert.equal(page.composerText, "/foo\n> q\n\nmy note");
  const other = fakePage();
  await other.handlers.command_ran({ ...busy, client_id: "tab-other" });
  assert.equal(other.page.composerText, "");
  const drafted = fakePage();
  drafted.page.composerText = "new draft";
  await drafted.handlers.command_ran({ ...busy, client_id: ME });
  assert.equal(drafted.page.composerText, "new draft");
  const ran = fakePage();
  await ran.handlers.command_ran({ line: "/foo x", status: "ok", client_id: ME });
  assert.equal(ran.page.composerText, "");
});

test("command_ran: /llm-context and /thinking refresh the ⚙ panel, once", async () => {
  const { page, handlers } = fakePage();
  await handlers.command_ran({ line: "/thinking low", llm_context: { strategy: "stale" }, thinking: { level: "low" } });
  assert.deepEqual(page.current.llmContext, { strategy: "stale" });
  assert.deepEqual(page.current.thinking, { level: "low" });
  // One patch: the panel and the bar redraw once each, the panel first (the store's ORDER).
  assert.deepEqual(page.names().filter((n) => n !== "addCommandBubble" && n !== "commandBubble"),
                   ["settingsControl.refresh", "updateInfoBar"]);
});

test("an unchanged value redraws nothing: a chunk with the same %, a /toolkit already set", async () => {
  const { page, handlers } = fakePage();
  const usage = { counts: { total_tokens: 120, context_window_tokens: 1000 } };
  handlers.generation_chunk({ text: "a", thinking: "", ...usage });
  handlers.generation_chunk({ text: "b", thinking: "", ...usage });
  assert.equal(page.names().filter((n) => n === "updateInfoBar").length, 1);
  handlers.hook_notice({ toolkit: "lean", line: "x" });
  handlers.hook_notice({ toolkit: "lean", line: "y" });
  assert.equal(page.names().filter((n) => n === "updateInfoBar").length, 2);
});

test("command_ran: /reasoning-history refreshes the ⚙ panel, and a null (a native host after /model) hides it", async () => {
  const { page, handlers } = fakePage();
  await handlers.command_ran({ line: "/reasoning-history all", reasoning_history: { level: "all", source: "session", own: "all" } });
  assert.deepEqual(page.current.reasoningHistory, { level: "all", source: "session", own: "all" });
  assert.ok(page.names().includes("settingsControl.refresh"));
  await handlers.command_ran({ line: "/model box:gemma", model_name: "box:gemma", reasoning_history: null });
  assert.equal(page.current.reasoningHistory, null);
  const { page: other, handlers: plain } = fakePage();
  other.current.reasoningHistory = { level: "turn" };
  await plain.command_ran({ line: "/help", output: "commands" });
  assert.deepEqual(other.current.reasoningHistory, { level: "turn" });
});

// The re-read history has a `!` line's saved bubble (its "!(ls)" message),
// whatever the event's spelling and whatever ran after it: never a second one.
test("command_ran: a !cmd the re-read drew gets no second bubble", async () => {
  const { page, deps } = fakePage();
  const drawn = (line) => ({ querySelector: () => ({ textContent: line }) });
  deps.resync = async () => true;
  for (const [line, history] of [["!ls", ["!ls"]], ["! sleep 15", ["!sleep 15"]], ["!  ls -l", ["!ls -l"]], ["!a", ["!a", "!b"]]]) {
    deps.findInTurnRoots = () => history.map(drawn);
    const handlers = createStreamHandlers(deps);
    await handlers.command_ran({ line, output: "a", command_id: "c1", changed: ["messages"] });
    assert.ok(!page.names().includes("addCommandBubble"), line);
  }
});

test("command_ran: a !cmd whose re-read failed shows its output in its own bubble, and one that changed nothing too", async () => {
  const { page, deps } = fakePage();
  deps.resync = async () => false;
  const handlers = createStreamHandlers(deps);
  await handlers.command_ran({ line: "! ls", output: "a", changed: ["messages"] });
  await handlers.command_ran({ line: "! ls", output: "refused", status: "error" });
  assert.deepEqual(page.calls.filter((c) => c[0] === "addCommandBubble").map((c) => c[1].text), ["a", "refused"]);
});

test("command_ran: !rollback's words are only on the page: drawn after its re-read", async () => {
  const { page, deps } = fakePage();
  deps.resync = async () => true;
  const handlers = createStreamHandlers(deps);
  await handlers.command_ran({ line: "!rollback", output: "salvaged turn discarded", changed: ["messages"] });
  assert.deepEqual(page.calls.filter((c) => c[0] === "addCommandBubble").map((c) => c[1].text), ["salvaged turn discarded"]);
});

// A switch while the handler re-read the session: what it would draw is the
// other session's, so the session open now gets nothing.
test("command_ran: a switch during its resync draws nothing in the session open then", async () => {
  const { page, deps } = fakePage();
  deps.resync = async () => page.open("s2");
  const handlers = createStreamHandlers(deps);
  await handlers.command_ran({ line: "!ls", output: "a", changed: ["messages"] });
  assert.deepEqual(page.names(), []);
});

test("prompt_restored: a switch during its resync draws nothing in the session open then", async () => {
  const { page, deps, liveTurn } = fakePage();
  deps.resync = async () => page.open("s2");
  const handlers = createStreamHandlers(deps);
  liveTurn.failedText = "✕ failed";
  await handlers.prompt_restored({ prompt: "again", origin: { client_id: "tab-other", enqueued_id: "e1" } });
  assert.deepEqual(page.names(), []);
  assert.equal(liveTurn.failedText, null);
});

test("command_queued: an anytime command's bubble, once; a card's action waits", () => {
  const { page, handlers } = fakePage();
  handlers.command_queued({ anytime: true, line: "/help", command_id: "c1" });
  handlers.command_queued({ anytime: true, card: true, line: "/continue", command_id: "c2" });
  assert.deepEqual(page.names().filter((n) => n === "addCommandBubble").length, 1);
});

test("hook_notice: one the page shows elsewhere (by its capabilities then) isn't drawn", () => {
  const { page, handlers } = fakePage();
  handlers.hook_notice({ line: "links", fallback_for: "source_links" });
  assert.deepEqual(page.names(), ["turnDom.notice"]);
  page.capabilities = { source_links: true };
  handlers.hook_notice({ line: "links", fallback_for: "source_links" });
  assert.deepEqual(page.names(), ["turnDom.notice"]);
});

// A ✂ row announced between turns (a plugin's change of the stored
// messages, R2-F3): no turn to hold it, so the page shows it as a
// between-turn line, with the row's class and hover.
test("llm_context_edited with no running turn shows the ✂ line as a between-turn notice", () => {
  const { page, handlers } = fakePage({ notice: false });
  handlers.llm_context_edited({ text: "✂ tidy dropped 1 step · frees ~40 tokens", groups: [], batches: [{ id: "b1a2c" }] });
  const shown = page.calls.find((c) => c[0] === "showHookNotice");
  assert.ok(shown, page.names().join(","));
  assert.equal(shown[1].line, "✂ tidy dropped 1 step · frees ~40 tokens");
  assert.equal(shown[1].cls, "llm-context");
  assert.equal(shown[1].batch, "b1a2c");
});

test("llm_context_edited in a running turn stays the step's row", () => {
  const { page, handlers } = fakePage();
  handlers.llm_context_edited({ text: "✂ forgot 1 output · frees ~4 tokens", groups: [] });
  assert.deepEqual(page.names(), ["turnDom.notice"]);
});

// A toolkit notice (ctx.use_toolkit, or on mode's suggestion) carries the
// toolkit's summary: the chip updates, and the notice is a row of the step.
test("hook_notice with a toolkit updates the chip and still shows the notice", () => {
  const { page, handlers } = fakePage();
  const toolkit = { name: "web", label: "web", left_out: ["write"], reachable: [], removed: [], groups: "all" };
  handlers.hook_notice({ hook: "toolkit", text: "toolkit: web (suggested, p=0.71) · /toolkit to change", toolkit });
  assert.deepEqual(page.current.toolkit, toolkit);
  assert.deepEqual(page.names(), ["updateInfoBar", "turnDom.notice"]);
});

// A side request (recap, /btw) counted: the ctx tooltip's side line at once.
test("side_usage puts the side block on the open session's timing and re-renders the info bar", () => {
  const { page, handlers } = fakePage();
  const side = { requests: 1, by_kind: { btw: { requests: 1 } } };
  handlers.side_usage({ kind: "btw", side });
  assert.deepEqual(page.current.timing.side, side);
  assert.equal(page.names().filter((n) => n === "updateInfoBar").length, 1);
  handlers.side_usage({ kind: "btw" });
  assert.deepEqual(page.current.timing.side, side);
  assert.equal(page.names().filter((n) => n === "updateInfoBar").length, 1);
});

test("recap_ready shows the recap only with no turn running", () => {
  const idle = fakePage();
  idle.handlers.recap_ready({ recap: "r" });
  assert.ok(idle.page.names().includes("showRecap"));
  const busy = fakePage({ running: true });
  busy.handlers.recap_ready({ recap: "r" });
  assert.ok(!busy.page.names().includes("showRecap"));
});

test("merged_input: this tab's prompt is own; another client's carries its label", () => {
  const { page, handlers } = fakePage();
  handlers.merged_input({ content: "mine", origins: [{ client_id: ME, enqueued_id: "e1" }] });
  handlers.merged_input({ content: "theirs", origins: [{ client_id: "tui-1" }] });
  const [mine, theirs] = page.calls.filter((c) => c[0] === "makeUserBubble");
  assert.equal(mine[2].own, true);
  assert.equal(mine[2].label, null);
  assert.equal(theirs[2].own, false);
  assert.ok(theirs[2].label);
});

test("answer_display re-reads the session open at that moment", async () => {
  const { page, handlers } = fakePage();
  page.open("s7");
  await handlers.answer_display({ display: true });
  const read = page.calls.find((c) => c[0] === "getSession");
  assert.equal(read[1], "s7");
  assert.ok(page.names().includes("applyFinalMarkdown"));
  assert.ok(page.names().includes("liveTurn.releaseDisplay"));
});

test("answer_display: a switch during the re-read leaves the open session's answers alone", async () => {
  let fake;
  fake = fakePage({ read: async () => { fake.page.open("s8"); return { messages: [] }; } });
  fake.page.open("s7");
  await fake.handlers.answer_display({ display: true });
  assert.equal(fake.page.calls.find((c) => c[0] === "getSession")[1], "s7");
  assert.equal(fake.page.names().includes("applyFinalMarkdown"), false);
  assert.ok(fake.page.names().includes("liveTurn.releaseDisplay"));
});

test("answer_display: a switch while the turn's end was read re-reads nothing", async () => {
  const { page, handlers, liveTurn } = fakePage();
  page.open("s7");
  liveTurn.endRead = Promise.resolve().then(() => page.open("s8"));
  await handlers.answer_display({ display: true });
  assert.equal(page.calls.some((c) => c[0] === "getSession"), false);
  assert.ok(page.names().includes("liveTurn.releaseDisplay"));
});

test("answer_display with refs only (no display) re-reads; with neither it doesn't; both release the display wait", async () => {
  const refsOnly = fakePage();
  refsOnly.page.open("s7");
  await refsOnly.handlers.answer_display({ display: null, refs: 2 });
  assert.ok(refsOnly.page.calls.some((c) => c[0] === "getSession"));
  assert.ok(refsOnly.page.names().includes("applyFinalMarkdown"));
  assert.ok(refsOnly.page.names().includes("liveTurn.releaseDisplay"));
  const none = fakePage();
  none.page.open("s7");
  await none.handlers.answer_display({ display: null });
  assert.equal(none.page.calls.some((c) => c[0] === "getSession"), false);
  assert.equal(none.page.names().includes("applyFinalMarkdown"), false);
  assert.ok(none.page.names().includes("liveTurn.releaseDisplay"));
});

test("reset and card", () => {
  const { page, handlers } = fakePage();
  handlers.reset();
  handlers.card({ id: "c", body: "x" });
  assert.deepEqual(page.names(), ["contextChips.refresh", "resync", "upsertCard", "refreshCardBodies"]);
});

test("reset still resyncs for a viewer without context chips", () => {
  const { page, deps } = fakePage();
  createStreamHandlers({ ...deps, contextChips: null }).reset();
  assert.deepEqual(page.names(), ["resync"]);
});

test("a participant's audience: a settled turn and a no-cursor join's snapshot re-read the show", () => {
  const { page, handlers } = fakePage();
  handlers.turn_settled({ type: "turn_settled", turn_id: "t1" });
  handlers.snapshot({ snapshot: { items: [], event_seq: 3 } });
  assert.deepEqual(page.names(), ["resync", "resync"]);
});

test("question_requested: a question's refs go on its step before the card draws (the asking slot pairs them); none, no call", () => {
  const { page, handlers } = fakePage();
  const refs = [{ match: "DEMO-123", kind: "issue", target: { id: "DEMO-123" } }];
  handlers.question_requested({ pending_question: { id: "q1", question: "Go?", refs } });
  assert.deepEqual(page.names(), ["turnDom.questionRefs", "questionCards.renderQuestion"]);
  handlers.question_requested({ pending_question: { id: "q2", question: "Go?" } });
  assert.deepEqual(page.names().slice(2), ["questionCards.renderQuestion"]);
  handlers.question_requested({ pending_question: null });
  assert.equal(page.names().length, 3);
});

test("live gap dividers: before a turn's prompt, a reminder or a note after a quiet stretch; a turn's end restarts the count", () => {
  const at = (h, m) => new Date(2026, 9, 24, h, m).toISOString();
  let now = Date.parse(at(9, 0));
  const gapClock = createGapClock(() => now);
  gapClock.seed(at(8, 50));
  const gaps = [];
  const prompt = { title: "", setAttribute() {} };
  const { deps, page } = fakePage();
  const handlers = createStreamHandlers({ ...deps, applyPromptOps: () => prompt, gapClock, addTimeGap: (text, opts) => gaps.push([text, opts.before]) });
  // 10 minutes after the history's last activity: a divider above the prompt, its time on the prompt's hover.
  handlers.turn_started({ type: "turn_started", turn_id: "T1", at: at(9, 0) });
  assert.deepEqual(gaps, [["── 09:00 · 10 min later ──", prompt]]);
  assert.equal(prompt.title, "Sat 24 Oct 2026 09:00:00");
  // The turn ran 40 minutes; the next starts at once: nothing (end to start).
  now = Date.parse(at(9, 40));
  handlers.turn_canceled({ cancellation_reason: "user" });
  handlers.turn_started({ type: "turn_started", turn_id: "T2", at: at(9, 41) });
  now = Date.parse(at(9, 42));
  handlers.turn_failed({ message: "x" });
  assert.equal(gaps.length, 1);
  handlers.reminder_injected({ type: "reminder_injected", reminders: [], at: at(10, 30) });
  handlers.context_added({ type: "context_added", label: "slack", text: "n", created_at: at(11, 0) });
  assert.deepEqual(gaps.slice(1).map(([text, before]) => [text, before]), [
    ["── 10:30 · 48 min later ──", null], ["── 11:00 · 30 min later ──", null],
  ]);
  // The reminder's and the note's bubbles know when they came (their hover).
  assert.equal(page.calls.find((c) => c[0] === "addCommandBubble")[1].at, at(10, 30));
  assert.equal(page.calls.find((c) => c[0] === "addNoteBubble")[1].at, at(11, 0));
});

test("recap_ready passes the recap's created_at (its label's time)", () => {
  const { page, handlers } = fakePage();
  handlers.recap_ready({ recap: "r", created_at: "2026-10-24T12:32:00Z" });
  assert.deepEqual(page.calls.find((c) => c[0] === "showRecap"), ["showRecap", "r", 0, "2026-10-24T12:32:00Z"]);
});

test("chips_updated reads the context chips again, once per event", () => {
  const { handlers, page } = fakePage();
  handlers.chips_updated({ type: "chips_updated", session_id: "s1", at: "2026-11-30T12:00:00Z" });
  assert.deepEqual(page.calls.filter((c) => c[0] === "contextChips.refresh"), [["contextChips.refresh"]]);
});

// The worker wrote a peer message's receipt after its note's context_added
// (WorkerInbound#absorb_mail): the peers again, not the bundles' chips.
test("chips_updated with peers reads the peers again, not the context chips", () => {
  const { page, deps } = fakePage();
  const handlers = createStreamHandlers({ ...deps, peers: { refresh: () => page.calls.push(["peers.refresh"]) } });
  handlers.chips_updated({ type: "chips_updated", session_id: "s1", at: "2026-12-04T12:00:00Z", peers: true });
  assert.deepEqual(page.calls.filter((c) => ["peers.refresh", "contextChips.refresh"].includes(c[0])), [["peers.refresh"]]);
  handlers.chips_updated({ type: "chips_updated", session_id: "s1", at: "2026-12-04T12:00:01Z" });
  assert.deepEqual(page.calls.filter((c) => ["peers.refresh", "contextChips.refresh"].includes(c[0])),
                   [["peers.refresh"], ["contextChips.refresh"]]);
});

test("a peer's note, send and command read the peers again; an ordinary note or tool row doesn't", async () => {
  const { page, deps } = fakePage();
  const handlers = createStreamHandlers({ ...deps, peers: { refresh: () => page.calls.push(["peers.refresh"]), touch: () => page.calls.push(["peers.touch"]) } });
  const peer = { peer: "claude", label: "Claude", re: "s-1", summary: "A: VERDICT OK", serial: 3, verdict: "OK", agreed: true };
  handlers.context_added({ type: "context_added", label: "context claude-outbox", text: "Updated: …", context_source: "claude-outbox", peer });
  const note = page.calls.find((c) => c[0] === "addNoteBubble")[1];
  assert.deepEqual(note.peer, peer);
  assert.equal(note.context_source, "claude-outbox");
  assert.equal(page.calls.filter((c) => c[0] === "peers.refresh").length, 1);
  page.calls.length = 0;
  handlers.context_added({ type: "context_added", label: "context ci", text: "n", context_source: "ci" });
  handlers.tool_call_completed({ type: "tool_call_completed", tool: "read", output: "ok" });
  assert.equal(page.calls.filter((c) => c[0] === "peers.refresh").length, 0);
  handlers.tool_call_completed({ type: "tool_call_completed", tool: "claude_send", output: "sent", refs: [{ kind: "peer", target: { id: "s-1" } }] });
  assert.equal(page.calls.filter((c) => c[0] === "peers.refresh").length, 1);
  await handlers.command_ran({ line: "/claude validate x", output: "sent to Claude", client_id: ME });
  assert.equal(page.calls.filter((c) => c[0] === "peers.refresh").length, 2);
  // A turn's end redraws the sends' state without a fetch.
  await handlers.turn_completed({ type: "turn_completed", turn_id: "T1" });
  assert.equal(page.calls.filter((c) => c[0] === "peers.touch").length, 1);
  assert.equal(page.calls.filter((c) => c[0] === "peers.refresh").length, 2);
});

test("a wake's context_added draws its note as the turn's opening, as a reload does; a plain one doesn't", () => {
  const { page, handlers } = fakePage();
  handlers.context_added({ type: "context_added", label: "context todo", text: "Updated", turn_start: true, turn_id: "T-wake" });
  handlers.context_added({ type: "context_added", label: "context ci", text: "n" });
  const [wake, plain] = page.calls.filter((c) => c[0] === "addNoteBubble").map((c) => elementOf(noteBubbleTemplate(c[1])));
  assert.ok(wake.matches(".bubble.note.turn-start"));
  assert.equal(wake.dataset.openingId, "T-wake");
  assert.ok(!plain.matches(".turn-start"));
  assert.equal(plain.dataset.openingId, undefined);
});

test("an unmarked card or line (a worker of chi 0.224 or older) is drawn and reads no peers; its peer message still does", () => {
  let reads = 0;
  const { page, deps } = fakePage();
  const handlers = createStreamHandlers({ ...deps, peers: { refresh: () => { reads += 1; } } });
  handlers.hook_notice({ hook: "plugin.rb (bundle claude-peer)", text: "No Claude Code session came in 10 min; /claude pair to wait again." });
  handlers.card({ id: "c1", source: "claude-peer", title: "Claude Code sessions here", rows: [{ title: "a" }], actions: [] });
  assert.equal(page.calls.filter((c) => c[0] === "turnDom.notice").length, 1);
  assert.equal(page.calls.filter((c) => c[0] === "upsertCard").length, 1);
  assert.equal(reads, 0);

  handlers.context_added({ type: "context_added", label: "context claude-outbox", text: "Updated: claude-outbox", turn_start: true, turn_id: "T9",
                           peer: { peer: "claude", label: "Claude", summary: "phase A is fine", serial: 4 } });
  const [note] = page.calls.filter((c) => c[0] === "addNoteBubble").map((c) => elementOf(noteBubbleTemplate(c[1])));
  assert.equal(note.querySelector(".peer-who").textContent, "Claude answered");
  assert.equal(note.querySelector(".note-text").textContent, "phase A is fine");
  assert.equal(reads, 1);
});

test("a card or line the worker marked as a peer's (peers: true) reads the peers again, whatever its bundle's name", () => {
  let reads = 0;
  const page = fakePage();
  const handlers = createStreamHandlers({ ...page.deps, peers: { refresh: () => { reads += 1; } } });
  handlers.card({ id: "c1", source: "acme-link", title: "Acme sessions here", actions: [], peers: true });
  assert.equal(reads, 1);
  handlers.hook_notice({ hook: "plugin.rb (bundle acme-link)", text: "No Acme session came in 10 min.", peers: true });
  assert.equal(reads, 2);
  handlers.card({ id: "c2", source: "acme-link", title: "x", actions: [] });
  handlers.hook_notice({ hook: "plugin.rb (bundle acme-link)", text: "x" });
  assert.equal(reads, 2);
});

test("a ! command is the session's running one from its start to its own end", async () => {
  const { handlers, page } = fakePage();
  handlers.command_started({ command_id: "c1", line: "!make", client_id: ME });
  assert.deepEqual(page.current.runningCommand, { command_id: "c1", line: "!make" });
  await handlers.command_ran({ command_id: "other", line: "/help", status: "ok" });
  assert.deepEqual(page.current.runningCommand, { command_id: "c1", line: "!make" }, "another command's end leaves it");
  await handlers.command_ran({ command_id: "c1", line: "!make", status: "ok" });
  assert.equal(page.current.runningCommand, null);
});
