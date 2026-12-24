// Where the open session's plugin cards and a snapshot's notices go in the
// history (the cards' own markup is card.js'):
//
// A plugin's card (docs/plugins.md, Cards): a glass card between turns, or
// a row of the running turn's step. The same id updates the card in place.
// An action button runs its command line in the session (sendCommand), as
// if typed. A snapshot's cards and notices go back where they showed live:
// above the first turn after them, a finished turn's notice in its step, a
// finished turn's question resolved where it was asked.
import { getSession, sendCommand } from "./data.js";
import { drawCard, isCard, isNoticeCard, refreshCardBody, turnNoticePlace } from "./card.js";
import { snapshotPlace } from "./card_stamps.js";
import { elementOf } from "./turn_html.js";
import { stepText } from "./turn_block.js";
import { llmContextNotice, noticeLine } from "./turn_events.js";
import { hookNoticeTemplate, TURN_PROMPT, turnPromptBubbles } from "./bubbles.js";
import { stillOn } from "./latest.js";
import { pluginCardKey } from "./stage_waiting.js";
import { cardWait } from "./card_kinds.js";

// The elements of the reloaded turn that ends before +before+ (the next
// turn's prompt, or null for the last turn), its prompt first.
export function reloadedTurnEls(historyEl, before) {
  const turnEls = [];
  for (let el = before ? before.previousElementSibling : historyEl.lastElementChild; el; el = el.previousElementSibling) {
    turnEls.unshift(el);
    if (el.matches(TURN_PROMPT)) break;
  }
  return turnEls;
}

// What goes after a reloaded turn's own rows and cards: its answer (its
// fold row, answer_fold.js, when it has one: the two stay together), else
// its timing line; null when it has neither.
export function turnAnswerEl(turnEls) {
  const answer = turnEls.filter((el) => el.matches(".bubble.output, .empty-answer")).pop();
  if (answer) return answer.previousElementSibling?.matches(".answer-fold") ? answer.previousElementSibling : answer;
  return turnEls.find((el) => el.matches(".turn-timing")) || null;
}

// @param historyEl the history
// @param turnDom the running turn's view (its card(el) takes a turn's card)
// @param findInTurnRoots (selector) => the matching elements in the history
//   and the stage
// @param selected () => the open session's id
// @param clientId this tab's id in the session's events
// @param questionCards the history's question cards (question_cards.js)
// @param bubbles {removeHintIfEmpty, placeFollowing, showGuardrailWarning, showHookNotice}
//   (bubbles.js createBubbles)
// @param followWokenWorker () follows the worker a card's command woke
// @param isNearBottom () => whether the history follows its end
// @param api {getSession, sendCommand} (data.js)
// @return {cardElement(id), upsertCard(card, {before}), placeSnapshotCards(entries, {before}),
//   refreshCardBodies(), onCardAction(event)}
const HELD_UNTIL_ANSWERED = /^\/objectives --card /;

export function createCardsPlace({
  historyEl, turnDom, findInTurnRoots, selected, clientId, questionCards, bubbles,
  followWokenWorker, isNearBottom = () => false, api = { getSession, sendCommand },
}) {
  function cardElement(id) {
    if (!id) return null;
    return findInTurnRoots(".plugin-card").find((el) => el.dataset.cardId === String(id)) || null;
  }

  // Show +card+: update the one with its id where it is, else add it (a
  // running turn's card as a row of its step; else before +before+ or at the
  // end of the history). A running turn's card with actions asks the user
  // something (check-in's Nudge / Keep going / Stop): it goes under the turn's
  // block, not into a step that collapses when the next one starts. A turn
  // still sliding away arrives first: its list of pieces holds this card's
  // element, and an update may swap that (drawCard, a notice to a card).
  function upsertCard(card, { before = null } = {}) {
    if (!card || !card.id) return;
    turnDom.settleFold?.();
    const existing = cardElement(card.id);
    // Asking by its actions alone: an update of a card shown between turns
    // with actions counts as asking (it settles nothing on the stage).
    const asks = cardWait(card, { inTurn: true }).kind === "asks";
    if (existing) {
      const wasWarn = existing.classList.contains("warn");
      const follow = isNearBottom();
      const drawn = drawCard(existing, card);
      // A card that grew (btw's answer in place of its "asking…") stays in sight.
      if (follow) historyEl.scrollTop = historyEl.scrollHeight;
      drawn.classList.add("card-updated");
      setTimeout(() => drawn.classList.remove("card-updated"), 900);
      // Redrawn without its actions (check-in's card turned into its notice
      // row): it no longer asks; redrawn neither asking nor a warning: it no
      // longer stays in sight. Then, still waiting (check-in's new title, an
      // asking card now a warning: in sight, not docked), the stage's entry
      // says what it waits as now (stage_waiting.js).
      const key = pluginCardKey(card.id);
      const wait = cardWait(card);
      if (!asks) turnDom.settleWaiting?.(key, { only: "asks" });
      if (wasWarn && !asks && card.level !== "warn") turnDom.settleWaiting?.(key, { only: "warn" });
      if (wait.kind) turnDom.updateWaiting?.(key, wait);
      return;
    }
    bubbles.removeHintIfEmpty();
    const el = drawCard(document.createElement(isNoticeCard(card) ? "details" : "div"), card);
    if (card.in_turn && !before && !asks && turnDom.card(el)) return;
    // What it waits as, for the stage's place (stage_place.js).
    if (!before) turnDom.expectWaiting?.(pluginCardKey(card.id), cardWait(card));
    bubbles.placeFollowing(el, before);
  }

  // A snapshot's cards and notices, each above the first turn after it (the
  // one after its stamped opening, card_stamps.js; else by its count); a
  // turn's own notice where it showed live (placeTurnNotice). +end+: what
  // closes the history below them (a failed turn's prompt), for those with
  // no turn after them; one shown after that prompt went back stays below it.
  function placeSnapshotCards(entries, { before: end = null } = {}) {
    const users = turnPromptBubbles(historyEl);
    for (const entry of entries) {
      // A drawn turn's own card or row is in its drawing, where live drew it
      // (turn_block.js drawnTurnNodes): only its body refreshes, by id. Its
      // question is still placed from here.
      if (drawnEntry(entry)) {
        const el = isCard(entry) ? cardElement(entry.id) : null;
        if (el) refreshCardBody(el, entry);
        continue;
      }
      const before = snapshotPlace(users, entry) || (entry.after_failed ? null : end);
      if (isCard(entry)) upsertCard(entry, { before });
      else if (entry.type === "question") placeResolvedQuestion(entry, before);
      else if (entry.type === "guardrail_warning") bubbles.showGuardrailWarning(entry.message, entry.label || "guardrails", { before });
      else if (entry.in_turn) placeTurnNotice(entry, before);
      else if (entry.type === "hook_notice") bubbles.showHookNotice(entry, { before: afterTurnEnd(before) });
      // A ✂ row announced between turns (a plugin's change of the stored
      // messages): a line after its turn, as live.
      else if (entry.type === "llm_context_edited") {
        bubbles.showHookNotice({ ...entry, ...llmContextNotice(entry), line: noticeLine(entry) }, { before: afterTurnEnd(before) });
      }
    }
    // A drawn turn's question slot whose question never came (CardStore
    // dropped it, a pending one): nothing in its place.
    historyEl.querySelectorAll("[data-question-slot]").forEach((slot) => slot.remove());
  }

  // Where a between-turn line goes, given +before+ (the next opening, or null
  // for the end): right after the turn that just ended, as live (a notice
  // draws no time divider of its own), so above the next opening's divider
  // and the context notes that came between the turns. It walks back over
  // those, their notes rows (quiet_notes.js) and fold rows (answer_fold.js:
  // a peer answer's, the next opening's own; an answer's or a report's
  // bubble ends the walk before its row is reached), never over earlier
  // lines, cards or questions (several lines keep their order), and returns
  // the first one it walked over, else +before+.
  // Assumes the line came right after a turn (an after_turn hook), not after
  // a later note: an anytime command's line between turns moves above the
  // notes before it too (rare; the e2e reload checks cover it).
  function afterTurnEnd(before) {
    let place = before;
    for (let el = before ? before.previousElementSibling : historyEl.lastElementChild; el; el = el.previousElementSibling) {
      if (!el.matches(".time-gap, .bubble.note:not(.turn-start), .quiet-notes, .answer-fold")) break;
      place = el;
    }
    return place;
  }

  // An in-turn entry (not a question) of a turn the history drew from its
  // drawing (its pieces carry data-drawn; the entry's of_turn, CardStore's).
  function drawnEntry(entry) {
    if (!entry?.in_turn || entry.type === "question" || typeof entry.of_turn !== "string") return false;
    return [...historyEl.querySelectorAll("[data-drawn]")].some((el) => el.dataset.drawn === entry.of_turn);
  }

  // A finished turn's row, a hook's notice or the loop's asking again
  // (+before+: the next turn's prompt, or null for the last turn): a row of
  // its step, above the row of the call it came before, as live; else (a
  // plain answer, a step the history doesn't have) a bubble before the
  // turn's answer, or before its timing line when it has none.
  function placeTurnNotice(entry, before) {
    const extra = entry.type === "llm_context_edited" ? llmContextNotice(entry) : {};
    const line = noticeLine(entry);
    const turnEls = reloadedTurnEls(historyEl, before);
    const place = turnNoticePlace(entry);
    const block = turnEls.find((el) => el.matches(".turn-work"));
    const step = place && block ? block.querySelectorAll(":scope > .gen")[place.step] : null;
    if (!step) {
      bubbles.showHookNotice({ ...entry, ...extra, line }, { before: turnAnswerEl(turnEls) || before });
      return;
    }
    const el = elementOf(hookNoticeTemplate({ line, level: entry.level, cls: extra.cls, title: extra.title, batch: extra.batch }, { bubble: false }));
    let body = step.querySelector(":scope > .activity-body");
    if (!body) {
      body = document.createElement("div");
      body.className = "activity-body";
      step.appendChild(body);
    }
    const row = [...body.children].find((r) => r.dataset.key === place.rowKey);
    body.insertBefore(el, row || null);
  }

  // A finished turn's question (the snapshot's cards keep it with its
  // answer): the card as it was left live, resolved, before the lines the
  // user sent into the turn after it (a steered bubble's data-step: the step
  // that read it) and the turn's answer. A pending one is the running turn's
  // (pending_question draws it).
  function placeResolvedQuestion(entry, before) {
    const pq = entry.pending_question;
    if (!pq?.id || !(entry.answer || entry.cancelled)) return;
    const turnEls = reloadedTurnEls(historyEl, before);
    const asked = Number(entry.iteration) || 1;
    const block = turnEls.find((el) => el.matches(".turn-work"));
    // The reply that asked: its step's text in the reloaded block (the card
    // keeps it, as live), never the running turn's; the step's first card
    // only, as live (stage_asking.js askingGen: a step's text goes to one card).
    const taken = block ? keptSteps.get(block) || new Set() : null;
    const said = taken?.has(asked) ? "" : stepText(block, asked);
    if (block && said) keptSteps.set(block, taken.add(asked));
    questionCards.renderQuestion(pq, { said });
    const card = questionCards.questionCard();
    if (!card || card.dataset.qid !== String(pq.id)) return;
    questionCards.resolveQuestion(pq.id, { answer: entry.answer || null, cancelled: !!entry.cancelled, reason: entry.reason || "" });
    // A drawn turn keeps its place (turn_block.js drawnTurnNodes, the order
    // live left it in: turn_settle.js); an undrawn one (an old drawing
    // without question events) goes before the later lines and the answer.
    const slot = turnEls.find((el) => el.dataset.questionSlot === String(pq.id));
    if (slot) {
      if (slot.dataset.drawn) card.dataset.drawn = slot.dataset.drawn;
      slot.replaceWith(card);
      return;
    }
    const later = turnEls.find((el) => el.matches(".bubble.user.steered") && Number(el.dataset.step) > asked);
    historyEl.insertBefore(card, later || turnAnswerEl(turnEls) || before);
  }
  // The steps whose reply a reloaded question card kept, by block.
  const keptSteps = new WeakMap();

  // A live card's body comes as text; the worker's snapshot (through the
  // server) has it rendered. One re-read for a burst of cards.
  let cardBodiesTimer = null;
  function refreshCardBodies() {
    clearTimeout(cardBodiesTimer);
    const id = selected();
    const still = stillOn(selected, id);
    cardBodiesTimer = setTimeout(async () => {
      try {
        const data = await api.getSession(id, { cards: true });
        if (!still()) return;
        for (const card of data.cards || []) {
          const el = card.type === "card" && cardElement(card.id);
          if (el) refreshCardBody(el, card);
        }
      } catch (_) {
        // The live text stays (a failed re-read is only a lost render);
        // the next card or load renders it.
      }
    }, 150);
  }

  // Its command line's card is back in play: the worker refused the action.
  function actionFailed(line) {
    for (const button of findInTurnRoots(".plugin-card .card-action")) {
      if (button.dataset.command === line) {
        button.closest(".plugin-card").querySelectorAll(".card-action").forEach((b) => { b.disabled = false; });
      }
    }
  }

  // A card's action button (a click anywhere in the turn roots). A proposal
  // card's buttons stay off until its folded card replaces them or the
  // action fails (actionFailed): a second tap has nothing to do.
  function onCardAction(e) {
    const button = e.target.closest(".plugin-card .card-action");
    const id = selected();
    if (!button || !id) return;
    const card = button.closest(".plugin-card");
    const err = card.querySelector(".card-error");
    err.classList.add("hidden");
    const held = HELD_UNTIL_ANSWERED.test(button.dataset.command);
    const off = held ? [...card.querySelectorAll(".card-action")] : [button];
    off.forEach((b) => { b.disabled = true; });
    api.sendCommand(id, button.dataset.command, { clientId, card: true })
      .then(() => {
        // The command woke the worker: follow its stream if none is open
        // (and the page still shows that session).
        if (selected() === id) followWokenWorker();
      })
      .catch((error) => {
        err.textContent = error.message;
        err.classList.remove("hidden");
        off.forEach((b) => { b.disabled = false; });
      })
      .finally(() => { if (!held) button.disabled = false; });
  }

  return { cardElement, upsertCard, placeSnapshotCards, refreshCardBodies, onCardAction, actionFailed };
}
