// The history's bubbles, the open session's lines between its turns' rows:
// the placeholder hint, output chunks, end lines, the prompt bubbles (every
// client's, by enqueued_id), the idle recap, guardrail warnings, hooks'
// notices, plugins' steers, command and note bubbles. The markup is lit
// (turn_html.js elementOf); createBubbles puts them in the history.
import { html, nothing } from "./vendor/lit-html.js";
import { fullTime, normalize, recapLabel } from "./format.js";
import { recapStampPlace } from "./recap_stamp.js";
import { BADGES, elementOf, noteBubbleTemplate, stateBadgeTemplate, steerRowTemplate, userBubbleTemplate } from "./turn_html.js";
import { thumbsTemplate } from "./images.js";
import { appendAboveLiveTiming, STOPPED_LINE_CLASS } from "./timing.js";
import { keepFollowing } from "./scroll.js";
import { showTyped } from "./typed_answer.js";
import { linkedLine } from "./notice_links.js";
import { hookNoticeLabel, isReportClient, promptOps } from "./turn_events.js";
import { drawCommandBubble } from "./commands.js";
import { TIME_GAP_CLASS, timeGapEl } from "./time_gaps.js";
import { isModelMark, MODEL_MARK_CLASS } from "./model_mark.js";

// What a session's load places at a turn's prompt from the snapshot
// (cards_place.js placeSnapshotCards): its cards, answered questions,
// notices and warnings; and the notes rows over its lines (quiet_notes.js).
const SNAPSHOT_PLACED = ".plugin-card, .bubble.question, .bubble.hook-notice, .bubble.guardrail-warning, .quiet-notes";

// A message that waits for a session no worker runs (its badge's words:
// turn_html.js QUEUED_BADGES).
const NEXT_START = '.bubble.user.queued[data-delivery="next_start"]';

export function removeQueuedBubble(bubble) {
  if (!bubble) return;
  const slot = bubble.parentElement?.classList.contains("ts-queued") ? bubble.parentElement : null;
  bubble.remove();
  if (slot && slot.childElementCount === 0) slot.remove();
}

// A prompt that started a turn: not a line steered into a running one, nor a
// failed turn's prompt, drawn again after the history (it went back to its
// sender: the session and the turn count have no such turn). A wake turn's
// note opens its turn too. The same turns as Speaker.turn_opening? in Ruby, which
// counts turns_since.
export const TURN_PROMPT = ".bubble.user:not(.steered):not(.failed), .bubble.note.turn-start";

// The history's turn prompts, oldest first (what turns_since counts). Its
// children, tested one by one: `:scope > ` would reach only TURN_PROMPT's
// first branch, the comma's other one matching nested elements too.
export function turnPromptBubbles(historyEl) {
  return [...historyEl.children].filter((el) => el.matches(TURN_PROMPT));
}

// The history's one line while it has nothing else (loading, an error,
// no output yet).
export function hintTemplate(text) {
  return html`<div class="hint">${text}</div>`;
}
export function hintEl(text) {
  return elementOf(hintTemplate(text));
}

// A piece of output text (a chunk, an older session's plain history item).
export function outputBubbleTemplate(text) {
  return html`<div class="bubble output">${String(text)}</div>`;
}

// +stopped+: a stop someone chose (a cancel, the session's stop), drawn in
// the stopped style (timing.js STOPPED_LINE_CLASS); else a failure's line.
export function endBubbleTemplate(text, { stopped = false } = {}) {
  return html`<div class=${stopped ? STOPPED_LINE_CLASS : "bubble cancel"}>${text}</div>`;
}

// The idle recap, open; a stale one (+turnsSince+ > 0) says it is earlier.
// +createdAt+: when it was written (its label's time, kept for the stale
// label as data-created-at).
export function recapTemplate(text, turnsSince = 0, createdAt = null, now = Date.now()) {
  const created = typeof createdAt === "string" && createdAt ? createdAt : nothing;
  return html`<details class=${turnsSince > 0 ? "bubble recap stale" : "bubble recap"} data-created-at=${created} open><summary>${recapLabel(turnsSince, false, createdAt, now)}</summary><div class="recap-body">${text}</div></details>`;
}

// A guardrail hook or rule file that failed to load (once per worker), or
// a bundle's plugin (+label+ "plugins").
export function guardrailWarningTemplate(text, label = "guardrails") {
  return html`<div class="bubble guardrail-warning">${`${label}: ${text}`}</div>`;
}

// A hook's line to the user (event[:notify]), in the warning colour for
// level warn; +cls+ adds a kind's class (llm_context_edited's), +batch+ its
// first edit (a ✂ row's tap opens the list there). +bubble+:
// one of the history's own, else a row of a turn's step. Its http(s) URLs
// are links (notice_links.js). A /model switch's mark (model_mark.js, the
// event's or entry's other fields) is a quiet divider with its line, in the warning colour when the switch failed.
export function hookNoticeTemplate({ line, level = null, cls = null, title = null, batch = null, ...data }, { bubble = true } = {}) {
  if (bubble && isModelMark(data)) {
    return html`<div class=${`bubble hook-notice ${MODEL_MARK_CLASS}${level === "warn" ? " warn" : ""}`}><span class="mm-text">${line}</span></div>`;
  }
  const klass = (bubble ? "bubble hook-notice" : "hook-notice") + (level === "warn" ? " warn" : "") + (cls ? ` ${cls}` : "");
  return html`<div class=${klass} title=${title || nothing} data-batch=${batch || nothing}>${linkedLine(line)}</div>`;
}

// A hook notice's line: its own (a snapshot's notice), else "<hook>: text".
export function hookNoticeLine(data) {
  return data.line || `${hookNoticeLabel(data.hook)}: ${data.text || ""}`;
}

// A prompt bubble's state badge (queued, steered, failed) and class; none
// for any other state (a started turn's prompt).
export function setBubbleState(bubble, state) {
  bubble.classList.remove("queued", "steered", "failed");
  bubble.querySelector(".state-badge")?.remove();
  if (!BADGES[state]) {
    delete bubble.dataset.userState;
    return;
  }
  bubble.classList.add(state);
  bubble.dataset.userState = state;
  bubble.append(elementOf(stateBadgeTemplate(state, bubble.dataset.delivery || null)));
}

// A bubble's delivery changed (the ack's cut: off goes in at the next
// step; a queue to a turn that ended meanwhile is just the next turn): its
// badge follows.
export function setBubbleDelivery(bubble, delivery) {
  if ((bubble.dataset.delivery || null) === (delivery || null)) return;
  if (delivery) bubble.dataset.delivery = delivery;
  else delete bubble.dataset.delivery;
  if (bubble.dataset.userState) setBubbleState(bubble, bubble.dataset.userState);
}

// @param historyEl the history
// @param appendToHistory (el) puts +el+ at the history's end (or the stage's,
//   while it holds a turn), above the live timing line
// @param isNearBottom () => whether the history follows its end
// @param turnDom the running turn's DOM (stage_view.js)
// @param findInTurnRoots (selector) => the matching elements in the history
//   and the stage
// @param shownTexts the running turn's texts on the page (shown_texts.js)
// @param liveTurn the running turn as the page follows it (live_turn.js)
// @param selected () => the open session's id
// @param clientId this tab's id in the session's events
export function createBubbles({
  historyEl, appendToHistory, isNearBottom, turnDom, findInTurnRoots, shownTexts, liveTurn, selected, clientId,
}) {
  // Placed with the sticky follow: the decision taken before the history
  // grows. +before+: the element it goes above (a snapshot's), else the end.
  function placeFollowing(el, before = null) {
    const follow = isNearBottom();
    if (before) historyEl.insertBefore(el, before);
    else appendToHistory(el);
    if (follow) historyEl.scrollTop = historyEl.scrollHeight;
    return el;
  }

  function removeHint() {
    const hint = historyEl.querySelector(".hint");
    if (hint) hint.remove();
  }

  function removeHintIfEmpty() {
    const hint = historyEl.querySelector(".hint");
    if (!hint) return;
    // Remove the placeholder when the card will be the first content in history.
    if (!historyEl.querySelector(".bubble")) hint.remove();
  }

  function appendChunk(text) {
    if (!text) return;
    const k = normalize(text);
    if (!k || shownTexts.shows(k)) return;
    const follow = isNearBottom();
    removeHint();
    appendToHistory(elementOf(outputBubbleTemplate(text)));
    if (follow) historyEl.scrollTop = historyEl.scrollHeight;
  }

  // Above the messages that wait for the session's next start: they come
  // after what ended.
  function addEndBubble(text, { stopped = false } = {}) {
    const line = elementOf(endBubbleTemplate(text, { stopped }));
    const waiting = historyEl.querySelector(`:scope > ${NEXT_START}`);
    if (waiting) historyEl.insertBefore(line, waiting);
    else appendToHistory(line);
    if (!turnDom.holds()) historyEl.scrollTop = historyEl.scrollHeight;
  }

  // ── Prompt bubbles ───────────────────────────────────────────────────────
  // Every client's prompts, keyed by enqueued_id: queued (badge) until their
  // turn starts, or steered when merged into a running turn. This tab's own
  // prompts are echoed at send (data-own) and tagged by their turn_enqueued.

  // The bubble a reload draws (turn_html.js), with this page's own fields.
  // +delivery+: how it went into a running turn (next_step, cut, queue): its
  // queued badge says what it waits for. +source+: a delegate report's
  // "delegate_report" (its fold row, answer_fold.js).
  function makeUserBubble(prompt, { state = null, label = null, enqueuedId = null, own = false, images = null, delivery = null, author = null, turnId = null, source = null } = {}) {
    removeHint();
    const div = elementOf(userBubbleTemplate({ content: prompt, turn_id: turnId, source }, {
      label, state, own, enqueuedId, delivery, author, key: normalize(prompt), thumbs: thumbsTemplate(selected(), images),
    }));
    return placeFollowing(div);
  }

  function bubbleById(enqueuedId) {
    if (!enqueuedId) return null;
    return findInTurnRoots(".bubble.user[data-enqueued-id]").find(
      (el) => el.dataset.enqueuedId === enqueuedId,
    ) || null;
  }

  // This tab's oldest untagged echo, preferring one with the same text.
  function untaggedOwnBubble(prompt) {
    const echoes = findInTurnRoots(".bubble.user[data-own]:not([data-enqueued-id])");
    const text = normalize(prompt || "");
    return echoes.find((el) => el.dataset.userContent === text) || echoes[0] || null;
  }

  // A participant's own queued bubble for their turn's start (+mine+: no
  // origin names its enqueued id), the oldest, preferring one with the same text.
  function queuedOwnBubble(prompt) {
    const queued = findInTurnRoots(".bubble.user.queued[data-own][data-enqueued-id]");
    const text = normalize(prompt || "");
    return queued.find((el) => el.dataset.userContent === text) || queued[0] || null;
  }

  // The running wake turn's id (a turn chi ran for reports), for its report's bubble.
  let wakeTurnId = null;

  // Returns the bubble of the turn a turn_started starts (the stage takes it
  // into its prompt line), else null.
  function applyPromptOps(event) {
    if (event.type === "turn_started") {
      liveTurn.wakeStart = !!event.continue && isReportClient(event.origin?.client_id);
      wakeTurnId = liveTurn.wakeStart ? event.turn_id || null : null;
      // The session started: what waited for that waits for this turn now.
      findInTurnRoots(NEXT_START).forEach((el) => setBubbleDelivery(el, null));
    }
    const ops = promptOps(event, { myId: clientId, known: (id) => !!bubbleById(id), unmatchedMerge: liveTurn.unmatchedMerge, wakeStart: liveTurn.wakeStart });
    if (event.type === "input_merged") liveTurn.unmatchedMerge = false;
    if (event.type === "pending_input_merged") liveTurn.unmatchedMerge = false;
    let started = null;
    for (const op of ops) {
      if (op.op === "report") {
        liveTurn.unmatchedMerge = "report";
      } else if (op.op === "add") {
        // A report that opens a wake turn carries that turn's id, as a
        // reload's does (its fold key); a merged one has none until reload.
        const turnId = op.source && !op.state && liveTurn.wakeStart ? wakeTurnId : null;
        const bubble = makeUserBubble(op.prompt, { state: op.state, label: op.label, enqueuedId: op.enqueuedId, images: op.images, delivery: op.delivery, author: op.author, source: op.source, turnId });
        if (op.state === "started") started = bubble;
        if (event.type === "pending_input_merged") liveTurn.wakeStart = false;
      } else if (op.op === "tag") {
        if (bubbleById(op.enqueuedId)) continue;
        const echo = untaggedOwnBubble(op.prompt);
        if (echo) {
          echo.dataset.enqueuedId = op.enqueuedId;
          if (op.delivery) setBubbleDelivery(echo, op.delivery);
        }
        // Re-rendered from a snapshot: the echo is gone, the prompt still queued.
        else makeUserBubble(op.prompt, { state: "queued", own: true, enqueuedId: op.enqueuedId, images: op.images, delivery: op.delivery });
      } else if (op.op === "start") {
        const bubble = bubbleById(op.enqueuedId) || untaggedOwnBubble(op.prompt) || (op.mine ? queuedOwnBubble(op.prompt) : null);
        // A resync (a new worker woken by this page's send) re-rendered the
        // history and took the echo with it: draw the prompt again.
        if (!bubble) started = makeUserBubble(op.prompt, { own: true, enqueuedId: op.enqueuedId, images: op.images });
        else {
          if (op.enqueuedId) bubble.dataset.enqueuedId = op.enqueuedId;
          setBubbleState(bubble, null);
          started = bubble;
        }
      } else if (op.op === "remove") {
        removeQueuedBubble(bubbleById(op.enqueuedId));
      } else if (op.op === "steer") {
        const bubble = bubbleById(op.enqueuedId);
        if (bubble) setBubbleState(bubble, "steered");
        else liveTurn.unmatchedMerge = true;
      }
    }
    if (started && event.type === "turn_started") {
      // An agent wrote it (the driver, a visitor: the Engine's mark): an
      // agent item, closed as a delegate report (agent_runs.js). Before its
      // turn id, which makes it an item: never a prompt's row first.
      if (event.agent) started.dataset.agent = "1";
      if (event.turn_id) started.dataset.turnId = event.turn_id;
    }
    return started;
  }

  // ── Idle recap ───────────────────────────────────────────────────────────
  // A summary the worker writes after a quiet stretch or as it leaves: shown at
  // the end of the history. A turn starting leaves it in place, marked
  // earlier; only a new recap replaces it.

  // +openingId+: a saved recap's stamp, the last turn it covers (its place;
  // without one, +turnsSince+ counts it).
  function showRecap(text, turnsSince = 0, createdAt = null, openingId = null) {
    if (!text) return;
    removeRecap();
    const details = elementOf(recapTemplate(text, turnsSince, createdAt));
    // A stale one sits where it was written, above the turns it doesn't cover.
    // Never in the stage: a recap is between turns.
    turnDom.settleFold();
    const prompt = recapStampPlace(turnPromptBubbles(historyEl), openingId, turnsSince);
    // Above that turn's gap divider too: the recap was written before the quiet stretch ended. The
    // snapshot's cards placed at that prompt (placed first) sit between the divider and the prompt.
    // A delegate report's fold row (answer_fold.js) heads its prompt.
    const head = prompt?.previousElementSibling?.matches(".answer-fold") ? prompt.previousElementSibling : prompt;
    let back = head?.previousElementSibling;
    while (back?.matches(SNAPSHOT_PLACED)) back = back.previousElementSibling;
    const before = back?.matches(`.${TIME_GAP_CLASS}`) ? back : head;
    keepFollowing(historyEl, () => (before ? historyEl.insertBefore(details, before) : appendAboveLiveTiming(historyEl, details, liveTurn.timing.el)));
  }

  // A turn started: the recap describes the chat before it.
  function markRecapStale() {
    historyEl.querySelectorAll(".bubble.recap:not(.stale)").forEach((el) => {
      el.classList.add("stale");
      const summary = el.querySelector("summary");
      if (summary) summary.textContent = recapLabel(0, true, el.dataset.createdAt || null);
    });
  }

  function removeRecap() {
    historyEl.querySelectorAll(".bubble.recap").forEach((el) => el.remove());
  }

  // +before+: the element it goes above (a snapshot's), else the end.
  function showGuardrailWarning(text, label = "guardrails", { before = null } = {}) {
    if (!text) return;
    placeFollowing(elementOf(guardrailWarningTemplate(text, label)), before);
  }

  // A plugin's steers (pending_input_merged's steers): a row of the running
  // turn's step, else (no turn runs) a bubble.
  function showSteers(steers) {
    for (const steer of steers || []) {
      if (turnDom.steer(steer)) continue;
      removeHintIfEmpty();
      placeFollowing(elementOf(steerRowTemplate(steer, { bubble: true })));
    }
  }

  // "<bundle>: text", or the notice's own line.
  // +before+: the element it goes above (a snapshot's notice), else the end.
  function showHookNotice(data, { before = null } = {}) {
    removeHintIfEmpty();
    placeFollowing(elementOf(hookNoticeTemplate({ ...data, line: hookNoticeLine(data) })), before);
  }

  function addCommandBubble(view) {
    removeHintIfEmpty();
    const div = document.createElement("div");
    // Page-only: kept across a resync of this session (keptCommandBubbles).
    const id = selected();
    if (id) div.dataset.keptFor = id;
    // The page's words on a line that failed to go: in no message, a `!cmd`'s neither.
    if (view.notice) div.dataset.notice = "1";
    // A reminder's: the turn it went into (restoreCommandBubbles).
    if (view.turnId) div.dataset.turnId = view.turnId;
    drawCommandBubble(div, view);
    // When it happened (a reminder's at): the hover, as a reload's bubbles.
    const when = fullTime(view.at);
    if (when) div.title = when;
    showTyped(historyEl, div, view, () => placeFollowing(div));
  }

  function commandBubble(commandId) {
    if (!commandId) return null;
    return findInTurnRoots(".bubble.command").find((el) => el.dataset.commandId === String(commandId)) || null;
  }

  function addNoteBubble(note) {
    removeHintIfEmpty();
    placeFollowing(elementOf(noteBubbleTemplate(note)));
  }

  // A quiet stretch passed (time_gaps.js): its divider above +before+ (a
  // turn's prompt bubble, wherever it sits), else at the end.
  function addTimeGap(text, { before = null } = {}) {
    if (!text) return null;
    const el = timeGapEl(text);
    if (before?.parentNode) {
      keepFollowing(historyEl, () => before.parentNode.insertBefore(el, before));
      return el;
    }
    return placeFollowing(el);
  }

  return {
    removeHintIfEmpty, placeFollowing, appendChunk, addEndBubble, makeUserBubble, bubbleById, applyPromptOps, showRecap,
    markRecapStale, showGuardrailWarning, showSteers, showHookNotice, addCommandBubble, commandBubble, addNoteBubble,
    addTimeGap,
  };
}
