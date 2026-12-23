import test from "node:test";
import assert from "node:assert/strict";
import { emptySessionState, sessionStateFrom } from "../../../lib/samagotchi/web/public/session_state.js";
import { normalizeTiming } from "../../../lib/samagotchi/web/public/timing.js";

test("starts every field empty", () => {
  const s = emptySessionState();
  assert.equal(s.parentId, null);
  assert.equal(s.continues, null);
  assert.equal(s.createdAt, null);
  assert.equal(s.toolkit, null);
  assert.equal(s.toolkitDefault, null);
  assert.equal(s.owner, null);
  assert.equal(s.ctxPct, null);
  assert.equal(s.ctxWindow, null);
  assert.equal(s.ctxWindowSource, null);
  assert.equal(s.ctxUnknownAfterSwitch, false);
  assert.equal(s.llmContext, null);
  assert.equal(s.served, null);
  assert.equal(s.status, "");
  assert.deepEqual(s.verdicts, []);
  assert.equal(s.model, "");
  assert.equal(s.modelAlias, null);
  assert.equal(s.dir, "");
  assert.equal(s.firstPreview, "");
  assert.deepEqual(s.commands, []);
  assert.deepEqual(s.usedMemories, []);
  assert.deepEqual(s.preloadedMemories, []);
  assert.deepEqual(s.mutedMemories, []);
  assert.deepEqual(s.timing, normalizeTiming());
  assert.equal(s.turnStarted, false);
  assert.equal(s.thinking, null);
});

test("every field a payload sets starts in the empty state", () => {
  const st = sessionStateFrom({
    session: { status: "idle", model_name: "m" },
    timing: { context: { window_tokens: 1000, window_source: "server", prompt_tokens: 10 } },
    commands: [],
  });
  const empty = emptySessionState();
  for (const key of Object.keys(st)) assert.ok(key in empty, `${key} is missing from emptySessionState`);
});

test("each call is a fresh object: one session's writes never reach the next", () => {
  const a = emptySessionState();
  a.parentId = "parent-1";
  a.commands.push({ name: "/x" });
  a.usedMemories.push("m");
  a.timing.turnRecords.push({});
  const b = emptySessionState();
  assert.equal(b.parentId, null);
  assert.deepEqual(b.commands, []);
  assert.deepEqual(b.usedMemories, []);
  assert.deepEqual(b.timing.turnRecords, []);
});

// A GET /sessions/:id payload with only what each test needs.
function payload({ session = {}, ...rest } = {}) {
  return { session: { status: "idle", model_name: "m", working_directory: "/w", ...session }, ...rest };
}

test("sessionStateFrom reads the session's fields, with the empty defaults for missing ones", () => {
  const st = sessionStateFrom(payload());
  assert.equal(st.status, "idle");
  assert.equal(st.model, "m");
  assert.equal(st.modelAlias, null);
  assert.equal(st.dir, "/w");
  assert.equal(st.served, null);
  assert.equal(st.owner, null);
  assert.equal(st.llmContext, null);
  assert.equal(st.thinking, null);
  assert.equal(st.reasoningHistory, null);
  assert.equal(st.toolkit, null);
  assert.equal(st.parentId, null);
  assert.equal(st.continues, null);
  assert.equal(st.createdAt, null);
  assert.deepEqual(st.usedMemories, []);
  assert.deepEqual(st.preloadedMemories, []);
  assert.deepEqual(st.mutedMemories, []);
  assert.deepEqual(st.promptNotes, []);
  assert.deepEqual(st.commands, []);
  assert.deepEqual(st.verdicts, []);
  assert.deepEqual(st.timing, normalizeTiming(undefined));
});

test("sessionStateFrom reads the current alias separately from the resolved model ref", () => {
  const st = sessionStateFrom(payload({ session: { model_name: "box:gemma-small", model_alias: "small" } }));
  assert.equal(st.model, "box:gemma-small");
  assert.equal(st.modelAlias, "small");
});

test("sessionStateFrom: a titled session's info-bar title is its title, not its first message", () => {
  const data = payload({ session: { title: "Coordinator", first_preview: "hey chi" }, messages: [{ role: "user", content: "hey chi" }] });
  assert.equal(sessionStateFrom(data).firstPreview, "Coordinator");
  assert.equal(sessionStateFrom(payload({ session: { first_preview: "x" }, messages: [{ role: "user", content: "hey chi" }] })).firstPreview,
    "hey chi");
});

test("sessionStateFrom copies the lists, owner, links and served model", () => {
  const notes = [{ name: "model_notes_x" }];
  const st = sessionStateFrom(payload({
    session: {
      owner: "worker",
      served_model: "srv", served_model_for: "m",
      used_memory_names: ["a"], preloaded_memory_names: ["b"], muted_memory_names: ["c"],
      prompt_notes: notes, llm_context: { strategy: "none" }, thinking: { level: "high" }, reasoning_history: { level: "drop" },
      toolkit: { name: "lean", label: "lean" }, toolkit_default: "lean", parent_id: "p1", continues: "c1",
      created_at: "2026-10-17T09:12:00Z",
    },
    commands: [{ name: "/x" }],
  }));
  assert.equal(st.owner, "worker");
  assert.deepEqual(st.served, ["srv", "m", null]);
  assert.deepEqual(st.usedMemories, ["a"]);
  assert.deepEqual(st.preloadedMemories, ["b"]);
  assert.deepEqual(st.mutedMemories, ["c"]);
  assert.equal(st.promptNotes, notes);
  assert.deepEqual(st.llmContext, { strategy: "none" });
  assert.deepEqual(st.thinking, { level: "high" });
  assert.deepEqual(st.reasoningHistory, { level: "drop" });
  assert.deepEqual(st.toolkit, { name: "lean", label: "lean" });
  assert.equal(st.toolkitDefault, "lean");
  assert.equal(st.parentId, "p1");
  assert.equal(st.continues, "c1");
  assert.equal(st.createdAt, "2026-10-17T09:12:00Z");
  const verdicts = [{ verdict: "confirmed" }];
  assert.deepEqual(sessionStateFrom(payload({ session: { verdicts } })).verdicts, verdicts);
  const running = [{ of: "check", child_id: "child" }];
  assert.deepEqual(sessionStateFrom(payload({ session: { verify_fresh: running } })).verifyFresh, running);
  assert.deepEqual(st.verifyFresh, []);
  assert.deepEqual(st.commands, [{ name: "/x" }]);
});

test("sessionStateFrom drops a prompt_notes or commands that is not a list", () => {
  const st = sessionStateFrom(payload({ session: { prompt_notes: "x" }, commands: { a: 1 } }));
  assert.deepEqual(st.promptNotes, []);
  assert.deepEqual(st.commands, []);
});

test("sessionStateFrom leaves ctxPct and the window out when the payload has none (the page keeps its own)", () => {
  const st = sessionStateFrom(payload({ timing: {} }));
  assert.equal("ctxPct" in st, false);
  assert.equal("ctxWindow" in st, false);
  assert.equal("ctxWindowSource" in st, false);
});

test("sessionStateFrom reads the saved fill and window, counted against a smaller budget", () => {
  const timing = { context: { used_tokens: 1000, window_tokens: 10000, window_source: "server" } };
  assert.equal(sessionStateFrom(payload({ timing })).ctxPct, 10);
  const st = sessionStateFrom(payload({ timing, session: { llm_context: { budget_tokens: 2000 } } }));
  assert.equal(st.ctxPct, 50);
  assert.equal(st.ctxWindow, 10000);
  assert.equal(st.ctxWindowSource, "server");
  const bare = sessionStateFrom(payload({ timing: { context: { window_tokens: 8000 } } }));
  assert.equal(bare.ctxWindowSource, null);
  assert.equal("ctxPct" in bare, false);
});

// The live worker's newest estimate (context_status in the show's session),
// so a page opened mid-turn has a number at once. It wins over the saved
// fill (the last turn's); without it, or with a non-number, the saved path.
test("sessionStateFrom: the payload's context_status wins over the saved fill", () => {
  const timing = { context: { used_tokens: 1000, window_tokens: 10000, window_source: "server" } };
  const live = sessionStateFrom(payload({ timing, session: { context_status: { est_pct: 12.5, bucket: "under20" } } }));
  assert.equal(live.ctxPct, 12.5);
  // The window still comes from timing.context.
  assert.equal(live.ctxWindow, 10000);
  assert.equal(live.ctxWindowSource, "server");
  // No context_status at all (an older worker, a stopped session): the saved fill.
  assert.equal(sessionStateFrom(payload({ timing })).ctxPct, 10);
  // A null or unusable estimate falls back to the saved fill too.
  assert.equal(sessionStateFrom(payload({ timing, session: { context_status: null } })).ctxPct, 10);
  assert.equal(sessionStateFrom(payload({ timing, session: { context_status: { est_pct: null } } })).ctxPct, 10);
  // A live estimate with no saved fill at all: still a percent.
  const fresh = sessionStateFrom(payload({ session: { context_status: { est_pct: 3, bucket: "under20" } } }));
  assert.equal(fresh.ctxPct, 3);
  assert.equal("ctxWindow" in fresh, false);
});

// The working set's head view: the prompt's parts and the context's tokens.
test("sessionStateFrom: prompt_parts (a list, else []) and ctxTokens (the live % as tokens, else the saved count, else left out)", () => {
  const parts = [{ kind: "tools", label: "3 declared", chars: 40, tokens: 10 }];
  assert.equal(sessionStateFrom(payload({ session: { prompt_parts: parts } })).promptParts, parts);
  assert.deepEqual(sessionStateFrom(payload({ session: {} })).promptParts, []);
  assert.deepEqual(sessionStateFrom(payload({ session: { prompt_parts: "x" } })).promptParts, []);
  const timing = { context: { used_tokens: 1000, window_tokens: 10000 } };
  assert.equal(sessionStateFrom(payload({ timing })).ctxTokens, 1000);
  assert.equal(sessionStateFrom(payload({ timing, session: { context_status: { est_pct: 12.5 } } })).ctxTokens, 1250);
  assert.equal("ctxTokens" in sessionStateFrom(payload({ timing: {} })), false);
});

test("sessionStateFrom's title: the first user message wins over the card's preview", () => {
  const st = sessionStateFrom(payload({
    session: { first_preview: "card" },
    messages: [{ role: "assistant", content: "hi" }, { role: "user", content: "  first\n message " }],
  }));
  assert.equal(st.firstPreview, "first message");
});

test("sessionStateFrom's title: an auto title or recap names it before the first user message, as its card", () => {
  const messages = [{ role: "user", content: "first message" }];
  assert.equal(sessionStateFrom(payload({ session: { recap: "Fixed the parser." }, messages })).firstPreview, "Fixed the parser.");
  assert.equal(sessionStateFrom(payload({ session: { recap: "Fixed it.", auto_title: "Parser fix" }, messages })).firstPreview, "Parser fix");
  assert.equal(sessionStateFrom(payload({ session: { title: "P", auto_title: "Parser fix" }, messages })).firstPreview, "P");
});

test("sessionStateFrom's title: the card's preview, else its last prompt, else a dash", () => {
  assert.equal(sessionStateFrom(payload({ session: { first_preview: "card" } })).firstPreview, "card");
  assert.equal(sessionStateFrom(payload({ session: { last_prompt: "last" } })).firstPreview, "last");
  assert.equal(sessionStateFrom(payload()).firstPreview, "—");
  // A dash is a title: the history's first prompt doesn't replace it.
  assert.equal(sessionStateFrom(payload({ history: ["h1"] })).firstPreview, "—");
});

test("sessionStateFrom's title is cut with an ellipsis, also from messages", () => {
  const long = "x".repeat(200);
  const st = sessionStateFrom(payload({ messages: [{ role: "user", content: long }] }));
  assert.ok(st.firstPreview.endsWith("…"));
  assert.ok(st.firstPreview.length < long.length);
});

// A switch resets the worker's fields (emptySessionState); the switched-to
// session's payload brings its own back at once, so its stale-worker badge,
// task-stop button and queue delivery don't wait for a hub event.
test("sessionStateFrom reads the live worker's version and features", () => {
  const st = sessionStateFrom(payload({ session: {
    worker_version: "0.66.0", worker_features: ["delivery", "task_stop"], bridge_up: true,
    worker_compat: "restart_suggested",
  } }));
  assert.equal(st.workerVersion, "0.66.0");
  assert.equal(st.workerCompat, "restart_suggested");
  assert.deepEqual(st.workerFeatures, ["delivery", "task_stop"]);
  assert.equal(st.bridgeUp, true);
});

test("sessionStateFrom: no worker (or a features that is not a list) is null and []", () => {
  const none = sessionStateFrom(payload());
  assert.equal(none.workerVersion, null);
  assert.equal(none.workerCompat, null);
  assert.deepEqual(none.workerFeatures, []);
  assert.equal(none.bridgeUp, false);
  assert.deepEqual(sessionStateFrom(payload({ session: { worker_features: "delivery" } })).workerFeatures, []);
});

// The stream cursor and the from-0 guess belong to the open session: a
// switch starts them over, so a woken worker's stream never starts from the
// previous session's cursor.
test("starts the stream cursor and its guess over", () => {
  const s = emptySessionState();
  assert.equal(s.streamSeq, null);
  assert.equal(s.streamFromGuess, false);
});

test("sessionStateFrom leaves the stream cursor and its guess to the page", () => {
  const st = sessionStateFrom(payload({ last_event_seq: 5 }));
  assert.equal("streamSeq" in st, false);
  assert.equal("streamFromGuess" in st, false);
});

test("turnStarted is the page's, never a payload's: a resync of the same session keeps it", () => {
  const st = sessionStateFrom({ session: { model_name: "fake", continues: "d2" }, timing: { turn_records: [] } });
  assert.equal("turnStarted" in st, false);
  const current = emptySessionState();
  current.turnStarted = true;
  Object.assign(current, st);
  assert.equal(current.turnStarted, true);
});

test("the running ! command: from the payload, none without; the tasks' count is the page's own", () => {
  assert.equal(emptySessionState().runningCommand, null);
  assert.equal(emptySessionState().runningTasks, 0);
  const command = { command_id: "c1", client_id: "web:x", line: "!make", at: "2026-12-23T10:00:00Z" };
  assert.deepEqual(sessionStateFrom(payload({ running_command: command })).runningCommand, { command_id: "c1", line: "!make" });
  assert.equal(sessionStateFrom(payload()).runningCommand, null, "a missed command_ran heals on the next read");
  assert.equal("runningTasks" in sessionStateFrom(payload()), false, "a resync of the same session keeps it");
});
