// The session's model from a control: one rule for "may /model run here
// from a click" (the info bar's model name, a fresh chain link's picker),
// read by start_page.js and info_bar_model.js.
//
// A new module: the page's modules are cached at unversioned URLs, and a new
// export of an old one leaves a cached copy without it
// (docs/internals/web-frontend.md).

import { freshLink } from "./chains.js";

// Whether a control may switch the open session's model (+state+: its
// session_state.js fields): never while a turn runs (a typed /model still
// queues for its end), in a session a terminal owns (the web can't send
// there), in an archived session or a link that was continued (a /model
// would wake a link whose next one runs: change the model on the newest
// link), nor without the page's models list (+available+: the list is in
// and the picker can open from the bar).
export function modelSwitchable(state, { running = false, hasNext = false, archived = false, available = true } = {}) {
  if (!state || !available || running || hasNext || archived) return false;
  return state.owner !== "tui";
}

// A fresh chain link's picker (the composer's #modelPick in a session): a
// link that may switch and has no turn yet (chains.js freshLink).
export function freshLinkPick(state, { running = false, hasNext = false } = {}) {
  return modelSwitchable(state, { running, hasNext }) && freshLink(state, { running });
}

// The bar's model name as a button (info_bar.js): its tooltip (+title+, the
// name's own: the full name, what a server serves instead) and label.
export function switchWords(title) {
  return { title: `Model: ${title} — click to change`, label: `Model: ${title}. Click to change` };
}
// While a turn runs the name is plain text that says why.
export const RUNNING_TITLE = "a turn is running";

// The bar's model name, clicked (on the row, or by ⋯'s Model row): opens
// the session's picker under it (+open+: start_page.js openForSession, given
// the name's selector). Delegated on #infoText (+el+), which lit redraws.
export const MODEL_SWITCH_SELECTOR = "#infoText [data-model-switch]";
export function wireModelSwitch({ el, open }) {
  el?.addEventListener("click", (e) => {
    if (!e.target.closest?.("[data-model-switch]")) return;
    e.preventDefault();
    open?.(MODEL_SWITCH_SELECTOR);
  });
}

// ── A picked switch shows only its mark (D9 B) ─────────────────────────────
// A pick (the bar's list, a fresh link's) sends /model X as if typed, and
// registers that line for the session first (a command_ran can arrive before
// the POST resolves). Its question's --yes line is registered when the
// question comes back. This tab's command_ran of a registered line then:
// - the question (a confirm): drawn as the warning block, as typed;
// - its --yes, done: no bubble, and the block goes (the mark is the trace);
// - an error or busy: its line, as typed (the block stays);
// - a switch at once (no reply yet, so no mark): its line, as typed.
// Only with a worker that draws the mark (+marks+: the model_mark feature);
// an older one keeps today's lines. A typed /model is never registered.
const MARK_FEATURE = "model_mark";
const YES = " --yes";
const picked = new Map(); // session id → Set of command lines

export function registerPick(session, line) {
  if (!session || !line) return;
  // One session's at a time: the page shows one.
  for (const key of picked.keys()) if (key !== session) picked.delete(key);
  if (!picked.has(session)) picked.set(session, new Set());
  picked.get(session).add(line);
}

// +workerFeatures+, +bridgeUp+: the open session's (session_state.js); a
// worker that isn't up is woken as a new one, which has the feature.
export function workerMarks(workerFeatures, bridgeUp) {
  return !(bridgeUp === true && Array.isArray(workerFeatures) && !workerFeatures.includes(MARK_FEATURE));
}

// "skip": draw no bubble for this command_ran, or (+queued+) this
// command_queued (+view+: commands.js commandView's); null: as typed. A
// queued event never uses up a line: its command_ran decides.
export function pickReply(session, view, { marks = true, queued = false } = {}) {
  const lines = picked.get(session);
  if (!lines || !view?.own || !lines.has(view.line)) return null;
  const yes = view.line.endsWith(YES);
  // Queued for after a turn (waiting): drawn by its ran, if at all.
  if (queued) return view.waiting && marks && yes ? "skip" : null;
  lines.delete(view.line);
  if (!marks) return null;
  if (view.confirm) {
    lines.add(view.confirm);
    return null;
  }
  return yes && !view.failed && !view.busy ? "skip" : null;
}

// The warning block whose button sent +line+, gone once it applied.
export function dropAnsweredBlock(bubbles, line) {
  for (const el of bubbles) {
    if (el.querySelector(":scope > [data-confirm-line]")?.dataset.confirmLine === line) el.remove();
  }
}
