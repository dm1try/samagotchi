// The live page the turn-drawing harnesses share (turn_drawing_parity.test.js,
// stage_cuts_parity.test.js), in happy-dom (dom_shim.js).
import "./dom_shim.js";

for (const k of ["MutationObserver", "CustomEvent", "localStorage", "sessionStorage", "getSelection", "CSS"]) {
  if (!(k in globalThis)) globalThis[k] = window[k];
}
globalThis.ResizeObserver ??= class { observe() {} disconnect() {} };
globalThis.IntersectionObserver ??= class { observe() {} unobserve() {} disconnect() {} };
globalThis.matchMedia ??= () => ({ matches: false });
if (!window.HTMLElement.prototype.animate) window.HTMLElement.prototype.animate = () => ({ finished: Promise.resolve(), cancel() {}, playState: "finished" });

const { createStageView } = await import("../../../lib/samagotchi/web/public/stage_view.js");
const { createStreamHandlers } = await import("../../../lib/samagotchi/web/public/stream_handlers.js");
const { createBubbles } = await import("../../../lib/samagotchi/web/public/bubbles.js");
const { createCardsPlace } = await import("../../../lib/samagotchi/web/public/cards_place.js");
const { createSessionStore } = await import("../../../lib/samagotchi/web/public/session_store.js");
const { createShownTexts } = await import("../../../lib/samagotchi/web/public/shown_texts.js");
const { createQuestionCards } = await import("../../../lib/samagotchi/web/public/question_cards.js");
const { elementOf, emptyAnswerTemplate } = await import("../../../lib/samagotchi/web/public/turn_html.js");
const { createCardRegistry, observeCards } = await import("../../../lib/samagotchi/web/public/card_registry.js");

// What this tab kept in sessionStorage. `npm test` runs every file in one
// process (no isolation), so a test that folds clears it first: one test's
// fold is not another's.
export function clearSession() {
  try { globalThis.sessionStorage?.clear(); } catch (_) {}
}

// The page's frames still to run: livePage counts them through a pass-through
// requestAnimationFrame, which stays in place for the files after it.
let frames = 0;
let counted = null;
function countFrames() {
  if (counted && globalThis.requestAnimationFrame === counted) return;
  const request = globalThis.requestAnimationFrame;
  counted = (fn) => {
    frames += 1;
    return request((now) => {
      frames -= 1;
      fn(now);
    });
  };
  globalThis.requestAnimationFrame = counted;
}
// One turn of the event loop, its microtasks included (the real one, also
// in a test that mocks the timers).
const { setImmediate: realImmediate } = globalThis;
const loopTurn = () => new Promise((resolve) => { realImmediate(resolve); });
const SETTLE_LIMIT_MS = 5000;

// The live page settled: no frame waits, also none asked for by a frame or
// by the microtasks after it (two quiet turns in a row). It waits for the
// page and not for a time, so load makes it slower and never too short. A
// timer is not waited for (the turn block's 100 ms flush, which the tests
// call themselves; the folds and flashes, 420 ms and more). A page that asks for frames
// without end fails here.
export async function settled() {
  const limit = performance.now() + SETTLE_LIMIT_MS;
  for (let quiet = 0; quiet < 2; quiet = frames ? 0 : quiet + 1) {
    if (performance.now() > limit) throw new Error(`the page never settled: ${frames} frames still wait after ${SETTLE_LIMIT_MS} ms`);
    await loopTurn();
  }
}

// The live page, its pieces as app.js wires them (the stage view, the
// bubbles, the cards' placement, the stream handlers and the cards as data
// around them), the rest stubbed:
// no timing line (the reload has no records here either). No question
// cards (a question's card is placed from CardStore on both sides), unless
// +questions+: question_cards.js wired as app.js wires it (the stage cuts).
// +onStageCleared+: the stage's hook for "the stage just went empty"
// (stage_missing.js); null: none. +resync+: the session's re-read (true: drawn).
// +atEnd+: the reader is at the history's end, for the stage's hand-off.
export function livePage({ questions = false, onStageCleared = null, resync = async () => {}, atEnd = false } = {}) {
  countFrames();
  document.body.innerHTML = '<div id="center"><div id="history"></div><div id="dock"><div id="composer"></div></div></div>';
  const historyEl = document.getElementById("history");
  const shownTexts = createShownTexts();
  const turnDom = createStageView({
    historyEl, isNearBottom: () => atEnd, sawText: (k) => shownTexts.saw(k), sessionId: () => "s1",
    dockEl: document.getElementById("dock"), centerEl: document.getElementById("center"),
    onStageCleared,
  });
  const findInTurnRoots = (selector) => [...historyEl.querySelectorAll(selector), ...turnDom.root.querySelectorAll(selector)];
  const liveTurn = {
    running: false, failedText: null, review: null,
    timing: { el: null, turnId: null, ended: 0, setNote() {}, detach() {}, start(_at, id) { liveTurn.timing.turnId = id; }, finish() {}, capture: () => ({}) },
    releaseDisplay() {},
  };
  const appendToHistory = (el) => {
    if (turnDom.place(el)) return true;
    historyEl.appendChild(el);
    return false;
  };
  const bubbles = createBubbles({
    historyEl, appendToHistory, isNearBottom: () => false, turnDom, findInTurnRoots, shownTexts, liveTurn,
    selected: () => "s1", clientId: "web:me",
  });
  const questionCards = questions
    ? createQuestionCards({
      sessionId: () => "s1", clientId: "web:me", place: (card) => appendToHistory(card), isNearBottom: () => false,
      scrollToEnd() {}, removeHintIfEmpty() {}, askingText: (pq) => turnDom.askingText(pq),
      api: { sendAnswer: async () => ({}), dismissQuestion: async () => ({}), sendCommand: async () => ({}) },
      onArrive: (key, info) => turnDom.expectWaiting?.(key, info),
      onSettled: (key, opts) => turnDom.settleWaiting?.(key, opts),
    })
    : new Proxy({}, { get: () => () => null });
  const cards = createCardsPlace({
    historyEl, turnDom, findInTurnRoots, selected: () => "s1", clientId: "web:me", questionCards, bubbles,
    followWokenWorker() {}, api: { getSession: async () => ({ cards: [] }), sendCommand: async () => {} },
  });
  // session_view.js's endTurnView, without the composer and the timing line.
  function endTurnView(kind, endText = null, { emptyAnswer = null, stopped = false } = {}) {
    liveTurn.running = false;
    const endNote = emptyAnswer ? elementOf(emptyAnswerTemplate(emptyAnswer)) : null;
    const kept = turnDom.turnEnded({ kind, endNote, emptyAnswer: !!emptyAnswer, turnId: liveTurn.timing.turnId }) || [];
    if (endNote && !endNote.isConnected) appendToHistory(endNote);
    if (endText) bubbles.addEndBubble(endText, { stopped });
    kept.forEach((el) => appendToHistory(el));
  }
  // The cards as data, around the stream handlers as app.js wires it.
  const cardRegistry = createCardRegistry();
  const store = createSessionStore({ initial: { model: "m", ctxWindow: 1000, llmContext: null, timing: { tokens: null, turnRecords: [] } } });
  const handlers = observeCards(cardRegistry, createStreamHandlers({
    selected: () => "s1", store, clientId: "web:me", capabilities: () => ({}), historyEl, liveTurn, turnDom, shownTexts,
    questionCards, contextChips: { refresh() {} }, sentIds: new Set(), earlyRestores: new Map(),
    stream: { takeGuess: () => false, restart() {} },
    composer: { empty: () => true, refill() {}, setChips() {} },
    getSession: async () => ({ messages: [] }),
    resync, setTurnRunning: (on) => { liveTurn.running = on; }, setLiveStatus() {}, endTurnView,
    readTurnEnd: async () => {}, refreshTimingFromSession() {}, setUsedMemories() {}, onInitEvent() {}, findInTurnRoots,
    applyFinalMarkdown() {},
    applyPromptOps: bubbles.applyPromptOps, showSteers: bubbles.showSteers, markRecapStale() {}, appendChunk: bubbles.appendChunk,
    makeUserBubble: bubbles.makeUserBubble, addEndBubble: bubbles.addEndBubble, commandBubble: bubbles.commandBubble,
    addCommandBubble: bubbles.addCommandBubble, addNoteBubble: bubbles.addNoteBubble, showRecap() {}, showGuardrailWarning() {},
    showHookNotice: bubbles.showHookNotice, addTimeGap() {},
    upsertCard: cards.upsertCard, refreshCardBodies() {},
  }));
  return { historyEl, turnDom, handlers, cards, questionCards, cardRegistry, store, liveTurn, shownTexts, bubbles };
}
