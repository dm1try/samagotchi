// The edits' page parts, wired in one call from app.js (messages-edit P4b;
// the design: ~/.claude/plans/messages-edit.mockup.html, sections 1 and 2):
// the ✂ chip (edits_chip.js) and its panel (edits_panel.js), the two views
// and the pinned line (llm_view.js), the ✂ line's tap, and the ✂ events
// that move the chip's count and make the drawn rows stale.
//
// The owner's only (viewer.can("session_controls"), as /command's): a
// participant's page gets none of it, no chip, no second view (the
// null-control rule: wireEdits answers a stub that adds nothing).
//
// - The chip's count: the show's edits (store.current.llmEdits, a fresh read
//   of the session), and after each ✂ event a read of the list (GET
//   …/edits, starts no worker; latest.js drops a stale answer).
// - Its dot: the count moved since the panel last showed the list, as the
//   working set chip's (a session opened shows none).
// - A session opened: its view setting applies (llm_view.js sessionShown),
//   the panel of the last one closes.
// - P4c: the selection bar's "Don't send to the model…" pill and its
//   question (edit_ask.js; "Not sent: show the edit" opens the list at the
//   edit), and the walk through the edits (edits_walk.js: the panel's Show in
//   the conversation, ‹ › on the pinned line).
//
// A module of its own: the page's modules are cached at unversioned URLs,
// and a new export on an old module would blank the page.

import { editsChipModel } from "./edits_chip.js";
import { createEditsPanel } from "./edits_panel.js";
import { createLatest } from "./latest.js";
import { createLlmView } from "./llm_view.js";
import { askTarget, createEditAsk, notSentIndex, pillWords, withListedEdit } from "./edit_ask.js";
import { createEditsWalk, walkLineTemplate } from "./edits_walk.js";

const NONE = Object.freeze({ bar: () => ({}), observe: (handlers) => handlers });
// The events after which a turn's rows are in the history.
const TURN_ENDS = ["turn_completed", "turn_canceled", "turn_failed"];
// The /edits lines that change what the model is sent (EditsCommand's verbs).
const EDITS_LINE = /^\/edits\s+(restore|drop|apply)\b/;

// @param store the session store; historyEl #history; infoEl #infoText (the chip's row)
// @param lineEl #llmViewLine; centerEl where the ✂ lines are (#center)
// @param api data.js api; send(id, line) data.js sendCommand with the page's client id
// @param resync(opts) session_sync.js resync; running() whether a turn runs (app.js liveTurn.running)
// @param clientId the page's (the question's dry run, POST …/edits: chi web starts the worker); run(line) the
//   composer's command run (its line drawn, queued during a turn); turnDom the stage view (app.js): what belongs
//   to the running turn (its root, its live block)
export function wireEdits({ viewer, store, historyEl, infoEl, lineEl, centerEl, api, send, resync, running = () => false, toast = () => {},
  clientId = null, run = null, turnDom = null, doc = document }) {
  if (!viewer?.can?.("session_controls") || !infoEl || !historyEl) return NONE;
  const session = () => store.selected;
  // The open session's numbers (none while another's are still in the state).
  const ownEdits = () => (store.current?.llmEdits?.session === session() ? store.current.llmEdits : null);
  const count = () => Number(ownEdits()?.count) || 0;
  const listPath = (id) => `/api/sessions/${encodeURIComponent(id)}/edits`;
  let seen = 0;
  let shownFor = null;
  let drawnCount = null;
  // What the list read after a ✂ event says is not sent (edit_ask.js notSentIndex): rows drawn before it carry no form.
  let listed = null;
  // A part of the running turn: its outputs aren't stored yet, its bubbles have no ref.
  const live = (el) => running() && (!!turnDom?.root?.contains?.(el) || !!turnDom?.current?.()?.blockEl?.contains?.(el));

  const chipAnchor = (fallback) => infoEl.querySelector(".edits-chip") || fallback;
  // Where "Not sent: show the edit" opens the list: the chip when it is on the bar, else ⋯ (the chip folded
  // into it: bar_fold.js data-folded), else the pinned line.
  const notSentAnchor = () => {
    const bar = doc.getElementById("infoBar");
    const folded = (bar?.getAttribute("data-folded") || "").split(" ").includes("edits");
    return (!folded && infoEl.querySelector(".edits-chip")) || doc.getElementById("infoMoreBtn") || lineEl;
  };
  const view = createLlmView({
    historyEl, lineEl, session, count, resync: (opts) => resync(opts),
    openList: () => panel.open(chipAnchor(lineEl), { from: lineEl?.querySelector("[data-llm-act=\"list\"]") || lineEl }),
    onChange: () => store.touch("infoBar"),
    walkLine: () => { const step = walk?.line(); return step ? walkLineTemplate(step) : null; },
    onStep: (dir) => walk?.step(dir),
    onShow: () => walk?.viewChosen(),
  });
  const walk = createEditsWalk({ historyEl, view });
  const panel = createEditsPanel({
    el: infoEl, session, view, toast,
    read: (id) => api(listPath(id)),
    send: (line) => send(session(), line),
    onSeen: () => { seen = count(); drawnCount = count(); store.touch("infoBar"); },
    onShow: (id, list) => walk.start(id, list),
  });
  // The question: only with a way to count and to run (an older app.js passes neither).
  const dryRun = (id, ops) => api(listPath(id), { method: "POST", body: JSON.stringify({ ops, dry_run: true, client_id: clientId }) });
  const ask = clientId && run ? createEditAsk({ session, dryRun, run, running }) : null;
  doc.body.classList.add("llm-edits");

  // A ✂ event: the rows drawn before it are stale for the Model's view, and
  // the chip's count is read again.
  const counted = createLatest(session);
  // A stream's frames carry no session id, and need none: the stream is the
  // open session's, closed in the same step that selects another
  // (session_sync.js select → session_view.js forgetSession → resetTurnView →
  // closeStream), so no frame of the old one comes after; a count read that
  // lands after the switch is dropped (still).
  function edited() {
    view.noteEdit();
    // The walk's numbers are the list's it started with: an edit made or restored since ends it.
    walk.end();
    // A ✂ event with no turn running (a forget applied as the turn ends): the Model's view reads again now.
    if (!running()) view.turnEnded();
    const id = session();
    if (!id) return;
    const still = counted.begin();
    api(listPath(id)).then((list) => {
      if (!still() || !list || typeof list !== "object") return;
      listed = notSentIndex(list);
      const edits = { count: Number(list.count) || 0, stubs: Number(list.stubs?.count) || 0, waiting: Array.isArray(list.waiting) ? list.waiting.length : 0 };
      store.update({ current: { llmEdits: { ...edits, session: id } } });
    }, () => {});
  }

  // The bar's redraw: a session opened (its view, no dot, the last panel
  // closed), or the count moved (the open panel reads again).
  store.on("infoBar", () => {
    const id = session();
    if (id !== shownFor) {
      shownFor = id;
      seen = null;
      drawnCount = null;
      panel.reset();
      counted.drop();
      walk.end();
      ask?.close();
      listed = null;
    }
    // Its first show read: what it opened with is seen.
    if (seen === null && store.current?.llmEdits?.session === id) {
      seen = count();
      drawnCount = count();
    } else if (seen !== null && count() !== drawnCount) {
      drawnCount = count();
      panel.refresh();
    }
    view.sessionShown();
  });

  // The ✂ line of a turn: opens the list at its first edit.
  centerEl?.addEventListener("click", (e) => {
    const line = e.target.closest?.(".hook-notice.llm-context");
    if (!line || !session()) return;
    panel.open(chipAnchor(line), { edit: line.dataset.batch || null, from: line });
  });

  return {
    // The selection bar's last pill (annotate_bar.js extra/onExtra): "Don't send to the model…", or
    // "Not sent: show the edit" on an entry already not sent (the list opens at its edit).
    annotate: ask ? {
      extra: (source) => {
        const target = session() ? withListedEdit(askTarget(source, { live }), listed) : null;
        const pill = pillWords(target);
        return pill ? { ...pill, target } : null;
      },
      onExtra: (pill, rect) => {
        // After the pill's click has reached the document (a click outside the panel's openers closes it).
        if (pill.edit) return setTimeout(() => panel.open(notSentAnchor(), { edit: pill.edit }), 0);
        return ask.open(pill.target, rect);
      },
    } : null,
    // The session bar's part (info_bar_model.js sessionBar's edits).
    bar: () => (session() ? { edits: editsChipModel(ownEdits(), { changed: seen !== null && count() !== seen, on: view.on() }) } : {}),
    // The stream's handlers, with the ✂ events and the turn ends noted
    // (an observer never breaks the page).
    observe(handlers) {
      const wrapped = { ...handlers };
      const after = (type, fn) => {
        const original = handlers[type];
        wrapped[type] = (data) => {
          const out = original?.(data);
          // A snapshot's replay (session_view.js, replayed) is the rows drawn now: nothing new.
          if (data?.replayed) return out;
          try { fn(data); } catch (_) { /* an observer never breaks the page */ }
          return out;
        };
      };
      after("llm_context_edited", edited);
      // A restore, a drop of yours (/edits) that ran (status ok; a busy, dropped or failed one changed
      // nothing): no ✂ event; the Model's view on reads the session again now.
      after("command_ran", (data) => {
        if (EDITS_LINE.test(String(data?.line || "")) && data?.status === "ok") edited();
      });
      TURN_ENDS.forEach((type) => after(type, () => { view.turnEnded(); ask?.redraw(); }));
      after("turn_started", () => ask?.redraw());
      return wrapped;
    },
  };
}
