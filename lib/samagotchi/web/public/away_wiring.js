// "While you were away" on the page: its parts made and joined (used by
// app.js). page_presence.js tells chi web of the owner's touches and brings
// the list back, away_asks.js decides which answer counts, away_view.js draws
// it, press_guard.js and away_place.js say when and where
// (docs/internals/web-frontend.md, While you were away).

import { createAwayAsks } from "./away_asks.js";
import { awayPlace } from "./away_place.js";
import { createAwayView } from "./away_view.js";
import { createPagePresence, presenceSender } from "./page_presence.js";
import { methodApi } from "./method_api.js";
import { createPressGuard } from "./press_guard.js";
import { keepPlace, stopKeeping } from "./reader_place.js";
import { OPENING } from "./stage_handoff.js";

// A listed session's event is followed by an ask: chi web's list has read
// the same file by then, and a burst of events is one ask.
export const EVENT_ASK_MS = 1000;
// An answer's start from the conversation's top.
const ANSWER_PX = 8;

// What of a session's event may take its row off the list or change its words.
const standing = (session) => JSON.stringify([session.status, session.pending_question?.id, session.last_turn?.ended_at]);

// @param $ the page's selector
// @param api (method, path, body) => Promise (method_api.js)
// @param store the session store; +scope+ {projectDir} the page's
// @param drafts {text(key), has(key)}; +draftKey+ () => the draft on view's
// @param atEnd () => the reader is at the conversation's end
// @param turnStageEl the running turn's stage, floating over the history
// @param select (id) => Promise: open a session, drawn when it resolves
// @return {presence, opened(id, {touch}), select(id), sent(id), showAnswer(id), snapshot(), session(session)}
//   select: opened, unless it is on view; sent: a line went to it from here;
//   showAnswer: that session, open and drawn, at the start of its last
//   turn's answer; without one yet, at its end
export function wireAway({ $, store, scope, drafts, draftKey, atEnd, select, turnStageEl = null, doc = document, win = window,
  api = (method, path, body) => methodApi(method, path, body), send = presenceSender({ nav: win.navigator, api }), every = (fn, ms) => setInterval(fn, ms), later = (fn, ms) => setTimeout(fn, ms) }) {
  const el = $("#away");
  const [centerEl, stageEl, historyEl, dockEl, noticeEl, promptEl] = ["#center", "#stage", "#history", "#dock", "#notice", "#prompt"].map($);
  const press = createPressGuard({ doc, win });
  const asks = createAwayAsks({ api, onList: (list, how) => view.take(list, how) });
  const presence = createPagePresence({
    doc, win, send, every,
    view: () => ({ session: store.selected, draft: drafts.has(draftKey()) }),
    onAnswer: asks.answer,
    asking: () => asks.asking() || view.has(),
  });
  // A page of one project has no events or cards of another's session.
  const elsewhere = (row) => (scope.projectDir && row.dir !== scope.projectDir && !store.sessions.some((s) => s.id === row.id)
    ? row.project || "no project" : null);
  function showEnd(id) {
    if (store.selected !== id) return;
    stopKeeping(historyEl);
    historyEl.scrollTop = historyEl.scrollHeight;
  }
  function showAnswer(id) {
    if (store.selected !== id) return;
    const { answerTurn } = [...historyEl.querySelectorAll(`[data-answer-turn], ${OPENING}`)].at(-1)?.dataset ?? {};
    if (answerTurn) keepPlace(historyEl, { turnId: answerTurn, role: "answer", offset: ANSWER_PX });
    else showEnd(id);
  }
  async function go(row, here) {
    if (!here) await select(row.id);
    if (row.group !== "finished") return;
    // One that failed or was stopped says so at the end.
    if (row.state === "finished") showAnswer(row.id);
    else showEnd(row.id);
  }
  const view = createAwayView({
    el, historyEl, press, asks, go,
    // A load still easing to the end (scroll.js easeScrollTo) is there too.
    atEnd: () => atEnd() || "following" in historyEl.dataset,
    place: () => awayPlace({ el, centerEl, historyEl, dockEl, noticeEl, inSession: doc.body.classList.contains("has-session") }),
    narrow: () => !!win.matchMedia?.("(max-width:600px)").matches,
    selected: () => store.selected,
    draft: (id) => ({ text: drafts.text(id), here: drafts.has(id) }),
    project: elsewhere,
    leave: (row) => win.location.assign(row.url),
    toBox: () => promptEl.focus({ preventScroll: true }),
    touchedAgo: presence.touchedAgo,
  });

  promptEl.addEventListener("input", () => view.worked());
  // The room for it: the box, the message box and what floats over it, and
  // the history, which another strip over it makes smaller.
  const sizes = new win.ResizeObserver(() => view.redraw());
  for (const one of [centerEl, stageEl, historyEl, dockEl, noticeEl, turnStageEl]) if (one) sizes.observe(one);

  const seen = new Map(); // a listed session's standing, by its id
  let askSoon = null;
  return {
    presence,
    opened: view.opened,
    showAnswer,
    select(id) {
      if (id !== store.selected) view.opened(id);
    },
    sent(id) {
      view.opened(id);
      // Its unsent text is gone: said now, not at the next tick.
      presence.touch();
    },
    // The events stream is back: the network is too.
    snapshot() {
      if (presence.inFront() && (asks.asking() || view.has())) presence.ask();
    },
    session(session) {
      if (!session || !view.has(session.id)) return;
      const now = standing(session);
      if (seen.get(session.id) === now) return;
      seen.set(session.id, now);
      askSoon ??= later(() => { askSoon = null; presence.ask(); }, EVENT_ASK_MS);
    },
  };
}
