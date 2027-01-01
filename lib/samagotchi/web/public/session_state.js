// What the page knows about the open session: the info bar's fields, the
// composer's owner check, the command list's commands and the turn timing.
// One object, so switching sessions starts every field from here (a field
// the previous session set, its "delegated by" parent, its commands, never
// shows for the next one).

import { savedCtxPct } from "./ctx.js";
import { loadedCtxTokens } from "./ctx_tokens.js";
import { firstPreview, previewForCard } from "./format.js";
import { normalizeTiming } from "./timing.js";

export function emptySessionState() {
  return {
    firstPreview: "",
    usedMemories: [],
    // The session's --memory and --mute lists (from the session card; shown
    // in the info bar's tooltip).
    preloadedMemories: [],
    mutedMemories: [],
    // The model notes the session's prompt carried (its prompt_notes: name,
    // scope, chars, digest; the info bar's notes chip).
    promptNotes: [],
    // The parts of its system prompt as sizes (its prompt_parts: kind, label,
    // chars, tokens, ref; the working set's "From the start"). [] from an
    // older worker or file: no head-view sections.
    promptParts: [],
    // A delegated session's parent (the info bar's "delegated by" chip).
    parentId: null,
    // The previous link of its chain (its `continues`), or null.
    continues: null,
    verdicts: [],
    // The Verify fresh checks running ({of, child_id}; the summary's verify_fresh).
    verifyFresh: [],
    // Its start (the summary's created_at; the info bar's chain links are
    // times on its day), or null.
    createdAt: null,
    ctxPct: null,
    // The tokens in context now (ctx_tokens.js: the count ctxPct is of; the
    // working set's "in chi's head now"), or null.
    ctxTokens: null,
    // Window the kernel resolved for the running generation (:generation_started).
    ctxWindow: null,
    // Where it came from ("server", "config", … "default": chi's guess).
    ctxWindowSource: null,
    // A /model's new window didn't resolve and no request has started since
    // (stream_handlers.js context_status): the ctx tooltip says it waits.
    ctxUnknownAfterSwitch: false,
    status: "",
    // The level the next turn thinks at ({level, source, own}: the thinking chip), or null.
    thinking: null,
    model: "",
    modelAlias: null,
    // What the worker's server said it served for a model name: [served, asked].
    served: null,
    // The id a served model (main:served) runs on now, or null (any other
    // model; an older worker's payload).
    modelServed: null,
    dir: "",
    // Who holds the session: "worker" (shared), "tui" (a plain terminal chi;
    // sending would be refused) or null.
    owner: null,
    // The session's commands (its worker's, plugins' too) for the / list.
    commands: [],
    outBundles: [],
    // Whether they came from a live worker (else chi web's built-ins).
    commandsLive: false,
    // The chi its live worker runs and what it can do (the session card's
    // worker_version / worker_features): the info bar's stale-worker badge.
    workerVersion: null,
    workerFeatures: [],
    workerCompat: null,
    bridgeUp: false,
    // The LLM context strategy, apply rule, budget and cut the next turn
    // runs under, each with its source (the info bar's ⚙ chip), or null.
    llmContext: null,
    // The edits in force on what the model is sent, {count, stubs, waiting,
    // session} (the show's edits, zeros without: the ✂ chip, messages-edit
    // P4b; +session+ the one read), or null before a show.
    llmEdits: null,
    // Which of its reasoning the model gets back from the next turn on, with
    // its source (the ⚙ chip's), or null (a native host).
    reasoningHistory: null,
    toolkit: null,
    // config's toolkit.default as chi web reads it (the 🧰 chip: a session on
    // it shows 🧰 alone), or null (an older chi web: no 🧰 for full).
    toolkitDefault: null,
    timing: normalizeTiming(),
    // A turn started on it while the page had it open (setTurnRunning): a
    // fresh link's picker goes at once, before the timing re-read brings the
    // turn's record (chains.js freshLink). Never from a payload, so a resync
    // of the same session keeps it.
    turnStarted: false,
    // The shell command (`!cmd`) its worker runs now, {command_id, line}, or
    // null: the status chip says "command".
    runningCommand: null,
    // How many of its background tasks still run (the status chip's
    // "idle · 2"). The page's own count (Running now), never from a payload.
    runningTasks: 0,
    // The event id (or, from an older worker, the event_seq) the session was
    // rendered at (null: no live worker then), where a stream opened later
    // has to start; set by the page's resync, not by the payload.
    streamSeq: null,
    // The stream was opened from 0 (a wake with no cursor to go on) and no
    // new turn has started on it yet (session_sync.js followWokenWorker).
    streamFromGuess: false,
    // A re-read that couldn't reach chi web kept the drawn history
    // (resync_reach.js): "reconnecting" while it retries, "offline" once
    // the tries ran out; null otherwise. Never from a payload: the next
    // re-read that draws the session clears it.
    reach: null,
  };
}

// The fields a session's payload (GET /sessions/:id) sets, read from it
// alone. ctxPct is left out when the payload has no saved fill, ctxWindow
// and ctxWindowSource when it has no window: the page keeps what it had
// (a running turn's replay streams over it).
export function sessionStateFrom(data) {
  const s = data.session;
  const state = {
    status: s.status,
    model: s.model_name,
    modelAlias: s.model_alias || null,
    served: s.served_model ? [s.served_model, s.served_model_for, s.served_expected_by || null] : null,
    modelServed: s.model_served || null,
    dir: s.working_directory,
    owner: s.owner || null,
    // Its live worker's chi and features (null and [] without one): a
    // switch shows its stale-worker badge, task stop and queue at once,
    // not at the session's next hub event (followSelectedSession).
    workerVersion: s.worker_version || null,
    workerFeatures: Array.isArray(s.worker_features) ? s.worker_features : [],
    workerCompat: s.worker_compat || null,
    bridgeUp: s.bridge_up === true,
    timing: normalizeTiming(data.timing),
  };
  // The ctx fill: the live worker's newest estimate (shown in the session
  // JSON as context_status, kept per request by the Engine) beats the saved
  // fill, which is only the last counted turn's; without it, the saved fill.
  const livePct = s.context_status?.est_pct;
  const live = typeof livePct === "number" && Number.isFinite(livePct);
  if (live) {
    state.ctxPct = livePct;
  } else {
    // The saved fill, so a reloaded or stopped session shows it before its
    // next turn.
    const savedPct = savedCtxPct(data.timing?.context, s.llm_context?.budget_tokens);
    if (savedPct !== null) state.ctxPct = savedPct;
  }
  // Its tokens, from the same source; left out (kept) when neither says.
  const tokens = loadedCtxTokens({ pct: live ? livePct : null, context: data.timing?.context, budgetTokens: s.llm_context?.budget_tokens });
  if (tokens !== null) state.ctxTokens = tokens;
  if (data.timing?.context?.window_tokens) {
    state.ctxWindow = data.timing.context.window_tokens;
    state.ctxWindowSource = data.timing.context.window_source || null;
  }
  state.firstPreview = sessionFirstPreview(data);
  state.usedMemories = s.used_memory_names || [];
  state.preloadedMemories = s.preloaded_memory_names || [];
  state.mutedMemories = s.muted_memory_names || [];
  state.promptNotes = Array.isArray(s.prompt_notes) ? s.prompt_notes : [];
  state.promptParts = Array.isArray(s.prompt_parts) ? s.prompt_parts : [];
  state.llmContext = s.llm_context || null;
  const edits = data.edits && typeof data.edits === "object" ? data.edits : {};
  state.llmEdits = { count: Number(edits.count) || 0, stubs: Number(edits.stubs) || 0, waiting: Number(edits.waiting) || 0, session: s.id || null };
  state.thinking = s.thinking || null;
  // null on a native host (it ignores the level) and from an older worker.
  state.reasoningHistory = s.reasoning_history || null;
  // The 🧰 chip's (null on full) and the default kit it is read against.
  state.toolkit = s.toolkit || null;
  state.toolkitDefault = s.toolkit_default || null;
  state.parentId = s.parent_id || null;
  state.continues = s.continues || null;
  state.verdicts = Array.isArray(s.verdicts) ? s.verdicts : [];
  state.verifyFresh = Array.isArray(s.verify_fresh) ? s.verify_fresh : [];
  state.createdAt = s.created_at || null;
  state.commands = Array.isArray(data.commands) ? data.commands : [];
  state.outBundles = Array.isArray(data.out_bundles) ? data.out_bundles : [];
  state.commandsLive = data.live_read === "ok";
  const command = data.running_command;
  state.runningCommand = command ? { command_id: command.command_id, line: command.line } : null;
  return state;
}

// The info bar's title: the session's own title (/title), else its auto
// title, else its recap's first sentence (as its card), else the first user message when the payload has messages, else the card's preview, else
// the first prompt of its history.
function sessionFirstPreview(data) {
  const s = data.session;
  const named = s.title || s.auto_title || s.recap;
  if (named) return firstPreview(named);
  let preview = s.first_preview || previewForCard(s);
  if (data.messages && data.messages.length) {
    const first = data.messages.find((m) => m.role === "user");
    if (first && first.content) preview = firstPreview(first.content);
  } else if (!preview && data.history && data.history.length) {
    const txt = firstPreview(data.history[0]);
    if (txt) preview = txt;
  }
  return preview;
}
