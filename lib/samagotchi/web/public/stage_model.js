// The stage's pure parts (stage_view.js): what the live slots show
// for a turn (turn_model.js's), when a finished turn hands off into the
// history, and in what order its pieces go there. No DOM, so `node --test`
// covers the rules; stage_view.js draws them.
import { toolName } from "./activity.js";
import { splitSentences } from "./sentences.js";
import { steerSender } from "./format.js";
import { hookNoticeLabel } from "./turn_events.js";
import { plainLine } from "./plain_line.js";
import { turnPieces } from "./turn_pieces.js";
import { waitsInStage } from "./stage_cards.js";
import { clockText } from "./delivery_line.js";

const READ_LIKE = new Set(["read", "memory_read", "web_fetch", "task_get", "task_list", "list_sessions", "list_projects", "project_memory"]);
const EDITS = new Set(["edit", "write", "memory_write"]);
const EXECS = new Set(["execute", "task_create", "task_wait", "task_stop", "delegate", "delegate_result"]);
const FILE_TOOLS = new Set(["read", "edit", "write"]);
const TASK_TOOLS = new Set(["task_wait", "task_get", "task_stop"]);
const TRAIL = 3;
// The hand-off waits this long after the stage was last in use.
const QUIET_MS = 1500;
// A touch, wheel or scroll counts as use this long (phones have no hover).
const TOUCH_MS = 4000;

// The step's newest narration sentence, as plain text: the end of a
// finished text is a boundary (its last line may have no period), a live
// one's not yet. A sentence that is only markdown syntax is skipped, and so
// is code: the lines between a fence and its close (or the end, while one
// is open).
export function headlineOf(text, done) {
  const { sentences, rest } = splitSentences(text, { atEnd: true });
  let fenced = false;
  const plain = [];
  for (const sentence of sentences) {
    if (/^(```|~~~)/.test(sentence)) fenced = !fenced;
    else if (!fenced && plainLine(sentence)) plain.push(plainLine(sentence));
  }
  const fragment = fenced ? "" : plainLine(rest);
  if (done && fragment) return fragment;
  if (plain.length) return plain[plain.length - 1];
  return fragment.length > 160 ? fragment : "";
}

// A tool's tick colour: read-like, edit, exec or other.
export function toolKind(name) {
  if (READ_LIKE.has(name)) return "read";
  if (EDITS.has(name)) return "edit";
  if (EXECS.has(name)) return "exec";
  return "other";
}

// A finished call's mark in the trail, as its row's (index.html
// .activity-status): error and blocked ✕, stopped (a Stop cut it) ■, else ✓.
export function trailMark(status) {
  if (status === "error" || status === "blocked") return "\u2715";
  if (status === "stopped") return "\u25A0";
  return "\u2713";
}

// A finished call's tone in the trail, its class as its row's colour:
// error and blocked (a guardrail's deny) red, stopped amber, else none.
export function trailTone(status) {
  return status === "error" || status === "blocked" || status === "stopped" ? status : "";
}

function rowTitle(row) {
  return row.title || row.params || "";
}

// A slot's full command (the row's view), for its hover; none for a tool
// without one. A task tool titled by its task's command (the server's
// title) hovers its params instead: the id line it replaced.
function withCommand(slot, row) {
  if (row.view?.command) return { ...slot, command: row.view.command };
  return TASK_TOOLS.has(row.tool) && row.title && row.params ? { ...slot, command: row.params } : slot;
}

// A running task_wait's slot: the task it waits on and the row's key, for
// the stop-task button (task_stop.js).
function withTask(slot, row) {
  return row.tool === "task_wait" && row.view?.task_id ? { ...slot, taskId: row.view.task_id, key: row.key } : slot;
}

// A trail item's text and its hover: the text the (CSS-truncated) item shows,
// and the full text it hovers. A call hovers its full command when it has
// one, else its whole "<mark> <name> <title>" text; a flash (a hook notice)
// hovers its whole "<mark> <text>" line.
export function trailItemText(item) {
  const text = `${trailMark(item.status)} ${item.name}${item.title ? ` ${item.title}` : ""}`;
  return { text, hover: item.command || text };
}

// A trail flash's text and hover: the whole "<mark> <text>" line.
export function trailFlashText(flash, mark) {
  const text = `${mark} ${flash.text}`;
  return { text, hover: text };
}

// The status row's mark for an ended turn's phase (liveSlots), none while
// it runs.
export const MARKS = { answered: "✓", "no answer": "∅", canceled: "■", failed: "✕" };
// The mark of a flash in the trail: a warn notice, a hook's info notice,
// an applied LLM context edit (✂), a steer-cut row and a plugin's nudge (↪).
export const FLASH_MARKS = { warn: "⚠", info: "ℹ", edit: "✂", steer: "↪" };

// "1 step", "3 steps".
export function stepsText(n) {
  return `${n} step${n === 1 ? "" : "s"}`;
}

// The chip's label: the steps, the calls, and the turn's time when the
// status row's timing line isn't there to say it (+elapsed+, "" for none).
export function chipLabelText({ steps, calls, elapsed = "" }) {
  return `${stepsText(steps)} · ${calls} tool call${calls === 1 ? "" : "s"}${elapsed ? ` · ${elapsed}` : ""}`;
}

// The status row's step: running, the step it is on; ended, the count,
// unless the chip says it (+chipHidden+: no chip shows).
export function stepSlotText({ step, ended, chipHidden }) {
  return !ended ? `step ${step}` : chipHidden ? stepsText(step) : "";
}

// Whether the stage is collapsed to its status row. In the asking form
// (+asking+: the key of the card that waits there, stage_waiting.js; null:
// none) only when the user folded that card (+askingFold+: the folded key,
// null: none), so a
// question always arrives open and a new one never matches an old fold;
// else the user's +choice+ (the session's fold by hand, else the page's
// default: session_prefs.js chi_stage_collapsed:<session>), unless a
// ref's "show in turn" opened it for this turn (+revealed+).
export function stageCollapsed({ choice, revealed, asking = null, askingFold = null }) {
  if (asking) return askingFold === asking;
  return revealed ? false : !!choice;
}

// The collapsed stage's mini tool in the status row: the running call's
// name and title, its full command as the hover; "" for both otherwise.
export function miniToolText({ collapsed, tool }) {
  return {
    text: collapsed && tool ? `${tool.name} ${tool.title}` : "",
    title: (collapsed && tool?.command) || "",
  };
}

// The collapsed stage's status row text: with the asking form folded, what
// the docked card asks (+question+: a question's text, an approval's
// summary and command, a plugin card's title; its first line, the whole as
// the hover, in the UI font: +question+ true), else miniToolText's running
// call: folded, or with +running+ (check-in docked while nothing blocks:
// the row says what chi runs now).
export function foldedRowText({ collapsed, question = "", tool = null, running = false, now = Date.now() }) {
  const whole = String(question || "").trim();
  if (collapsed && whole) return { text: whole.split("\n")[0].trim(), title: whole, question: true };
  const row = miniToolText({ collapsed: collapsed || running, tool });
  const clock = running && tool?.startedAt != null ? clockText((now - tool.startedAt) / 1000) : "";
  return { ...row, ...(clock ? { clock } : {}), question: false };
}

// The status row's word while check-in's card is docked and nothing blocks
// (+asksFront+): "writing" while the live step's text streams (the page
// can't tell narration before a tool call from the answer), else the
// phase's own word (+phase+: liveSlots's; it stays "waiting for you").
// +streaming+: the phase the step would have with no card (liveSlots with
// pending false).
export function phaseLabel({ phase, asksFront = false, streaming = "" }) {
  return asksFront && (streaming === "writing" || streaming === "writing the answer") ? "writing" : phase;
}

// While the first step has no thinking and no tool rows the turn is plain:
// its text streams in the stage's answer slot, as the turn block's
// chrome-less block streams like a bubble.
export function isPlain(turn) {
  if (!turn || turn.ended || turn.gens.length > 1) return false;
  const [gen] = turn.gens;
  return !gen || (!gen.thinking && gen.tools.length === 0);
}

const END_PHASES = { completed: "answered", canceled: "canceled" };
// A completed turn whose model returned nothing (the turn block's notice).
const NO_ANSWER = "no answer";

// What the live slots show for +turn+:
//   phase    the status row's word;
//   step     the step count (at the end as the block summary counts:
//            an answer-only generation is no step);
//   headline the newest narration sentence (+narration+, the view's sentence
//            feed), else the newest thinking one (+thinking+, its ticker),
//            else "…";
//   tool     the running call ({name, title, kind}, and command: its full
//            command when it has one; taskId and key: a task_wait's) or null;
//   quiet    the now row's word while no call runs: "writing…" while the
//            step's text streams, else "thinking…"; "" once the turn has
//            ended (nothing happens now);
//   trail    the last three finished calls, newest last (a file's title
//            without its dir; command as for tool);
//   ticks    one per call: {kind, status, step (the gen's index)}.
// +pending+: a card waits for the user; +ended+: the turn's end kind;
// +emptyAnswer+: a completed turn ended with no answer
// (turn_summary.empty_answer), so it reads "no answer", not "answered".
export function liveSlots(turn, { narration = "", thinking = "", pending = false, ended = null, emptyAnswer = false } = {}) {
  const gens = turn?.gens || [];
  const rows = gens.flatMap((gen, step) => gen.tools.map((row) => ({ row, step })));
  const running = [...rows].reverse().find(({ row }) => row.status === "running")?.row || null;
  const current = gens[gens.length - 1];
  let phase;
  if (ended === "completed" && emptyAnswer) phase = NO_ANSWER;
  else if (ended) phase = END_PHASES[ended] || "failed";
  else if (pending) phase = "waiting for you";
  else if (running) phase = "running a tool";
  else if (current?.text && isPlain(turn)) phase = "writing the answer";
  else if (current?.text && !current.textDone) phase = "writing";
  else phase = "thinking";
  let headline = { text: "…", thinking: false };
  if (narration) headline = { text: narration, thinking: false };
  else if (thinking) headline = { text: thinking, thinking: true };
  const trail = rows.filter(({ row }) => row.status !== "running").slice(-TRAIL).map(({ row }) => {
    const title = rowTitle(row);
    return withCommand({ name: toolName(row), title: FILE_TOOLS.has(row.tool) ? title.split("/").pop() : title, status: row.status }, row);
  });
  return {
    phase,
    step: ended ? gens.filter((g) => !g.answer || g.thinking || g.tools.length).length : gens.length,
    headline,
    quiet: ended ? "" : current?.text && !current.textDone ? "writing…" : "thinking…",
    tool: running ? withTask(withCommand({
      name: toolName(running), title: rowTitle(running), kind: toolKind(running.tool),
      ...(running.startedAt != null ? { startedAt: running.startedAt } : {}),
    }, running), running) : null,
    trail,
    ticks: rows.map(({ row, step }) => ({ kind: toolKind(row.tool), status: row.status, step })),
  };
}

// The stage's frame height (px) while it holds a turn: grow-only, so a
// content change inside it (the plain flip, an answered card, a short
// answer) never moves its top edge. The answer shrink forgets +held+ when
// another docked card remains, or at the next step after an answered card
// (stage_view.js releaseHeldWait). +natural+: its content's own height;
// +held+: the height it holds (null: none yet); +cap+: --stage-max. A lower
// cap (a phone's keyboard) clamps it at once and the clamp is the new held
// height: a cap that rises again doesn't bring the old one back, only new
// content grows it. null: no frame (not holding a turn, or collapsed to
// its status row): the content's own height.
export function frameTarget({ natural, held, cap, holding, collapsed }) {
  if (!holding || collapsed) return null;
  return Math.min(Math.max(natural, held ?? 0), cap);
}

// In use: the pointer over the stage, focus or a selection in it, or a
// touch/wheel/scroll in it within TOUCH_MS.
export function inUseFrom({ pointerIn, lastTouchMs, focusInside, selectionInside, nowMs }) {
  return !!(pointerIn || focusInside || selectionInside || (lastTouchMs && nowMs - lastTouchMs < TOUCH_MS));
}

// One tick of the hand-off watcher: due once the turn has ended, nothing
// is pending (a card, the turn-end read) and the stage has not been in use
// for QUIET_MS. Returns the next quiet clock with it.
export function handOffDue({ ended, pending, inUse, quietSinceMs, nowMs }) {
  if (!ended || pending || inUse) return { due: false, quietSinceMs: null };
  const since = quietSinceMs ?? nowMs;
  return { due: nowMs - since >= QUIET_MS, quietSinceMs: since };
}

// A handed-off turn's nodes in the order the turn block leaves them, the
// order a reload draws (turn_pieces.js turnPieces): the prompt bubble (none
// for a reminder turn), the block, the extras in arrival order, the answer's
// pieces, the timing line, the end line, the kept cards, then the lines
// queued for after the turn (they run next).
export function handOffOrder({ prompt = null, block = null, extras = [], answer = [], timing = null, end = null, kept = [], queued = [] }) {
  return turnPieces({ prompt, block, merged: extras, answer, timing, end, kept, queued });
}

// The rows that wait for the running turn's end to run as their own: a
// prompt queued for after the turn (its delivery queue: the composer's
// queue, /queue, chi send --queue, an image line) and a command queued
// for the turn's end (commands.js drawCommandBubble's queued), which may
// start before the stage let the ended turn go (its running).
export const QUEUED_ROWS = '.bubble.user.queued[data-delivery="queue"], .bubble.command.queued, .bubble.command.running';

// QUEUED_ROWS among +parent+'s own children (querySelectorAll on it).
export const QUEUED_CHILDREN = QUEUED_ROWS.split(", ").map((sel) => `:scope > ${sel}`).join(", ");

// The kind placeFor reads off an element app.js places: "waits" for a card
// that waits in the stage (stage_cards.js waitsInStage).
export function placeKind(el) {
  if (el.matches?.(".bubble.recap")) return "recap";
  if (el.matches?.(QUEUED_ROWS)) return "queued";
  if (waitsInStage(el)) return "waits";
  return "row";
}

// Where a row app.js would append goes (placeFor, at the end of this
// file): the stage's extras while a turn is live (and not handing off),
// else the history; the recap always the history (it is idle-only).
// What flashes in the trail for a few seconds while the turn runs (the
// rows themselves go into their step inside the closed cloud): a hook's
// notice, warn or info, as its row reads, the ✂ row of an applied LLM
// context edit (kind "edit"), a steer-cut row (a message cut in on a
// thinking-only generation; kind "steer"), and a plugin's nudge (steer).
// The row's leading mark ("✂ ", "↪ ") goes: FLASH_MARKS's stands in.
// chi's own asking-again row (a notice with a line and no hook or cls)
// does not: the status line tells that already. null: nothing flashes.
// A hookless notice's cls names its flash: [cls, trail kind, the leading
// mark the line loses].
const HOOKLESS_FLASH = [
  ["llm-context", "edit", /^✂ /],
  ["steer-cut", "steer", /^↪ /],
];
export function flashOf(what, data = {}) {
  if (what === "steer") {
    const sender = steerSender(data.source);
    return { kind: "steer", text: sender ? `${sender} nudged the model` : "nudged the model" };
  }
  if (what !== "notice") return null;
  if (!data.hook) {
    const flash = HOOKLESS_FLASH.find(([cls]) => cls === data.cls);
    if (!flash || !data.line) return null;
    return { kind: flash[1], text: data.line.replace(flash[2], "") };
  }
  return { kind: data.level === "warn" ? "warn" : "info", text: data.line || `${hookNoticeLabel(data.hook)}: ${data.text || ""}` };
}

// A queued row ("queued", placeKind) goes after the running turn, not
// into it: the stage's queued slot below the turn's card while one is
// live, else the history's end (after the turn there too). +opened+: the
// live turn is opened in the history (stage_view.js): a row ("row") goes
// to the history's end as the turn's ("opened": the stage moves it there
// and follows); a card that waits ("waits") stays in the stage.
export function placeFor({ live, handingOff, kind, opened = false }) {
  if (kind === "recap") return "history";
  if (!live || handingOff) return "history";
  if (kind === "queued") return "queued";
  return opened && kind === "row" ? "opened" : "stage";
}
