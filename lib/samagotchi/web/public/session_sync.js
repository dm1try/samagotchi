// The open session's sync with the server (split out of app.js): select()
// opens a session, resync() (re)renders it from GET /api/sessions/:id and
// streams on from the cursor that render covers, and the stream's life
// (startStream, workerGone, closeStream, restart). The stream handle and the
// re-read bookkeeping (resyncsInFlight, resyncAgain, resyncAttempts, the
// resync_reach.js instance) live here and nowhere else: the page reads them
// through hasStream() and streamLive().
//
// Everything that changes while the page runs is read through deps at the
// call, never captured at creation (as stream_handlers.js): the open session
// (store.selected), its fields (store.current), the views made after this
// one (the getters in +later+), the session view's hooks (+view+).
//
// deps:
//   store                 the page's session store (session_store.js)
//   historyEl, emptyEl    the history and the start page's empty box
//   getSession(id, opts), openStream(id, fromSeq, handlers, opts)  data.js
//   tellSlowOpen(slow)    takes an open that was slow from its click on (slow_open.js); null: none is timed
//   now()                 the clock a retry's held time is read on (Date.now)
//   liveTurn, turnDom, questionCards, contextChips, participantsControl  the page's views
//                         (contextChips, participantsControl: null for a viewer without them, viewer.js)
//   view: {forgetSession(opts), renderSessionView(data, opts), endTurnView(kind, endText, opts), capturePlace()}
//                         the session view (session_view.js); capturePlace: the reader's
//                         place a re-render keeps (reader_place.js), absent in an older cache
//   page: {clearNotice(), setSessionHash(id), setTurnRunning(running), setLiveStatus(status),
//          replaceCard(id, change), addEndBubble(text), showDamaged(id, words), keepSessionHash(id)}
//                         the page's hooks (showDamaged, keepSessionHash: absent on a viewer's page)
//   later: {handlers(), composer(), focusPrompt(opts), sessionActions(), ownerClaim()}
//                         the views made after this one: the stream handlers,
//                         the composer, session_actions.js, owner_claim.js
//
// @return {select, resync, followSelectedSession, followWokenWorker, workerGone, resetTurnView, closeStream,
//          restart, closeLive, hasStream, streamLive, startStream, retryResync}
//   hasStream(): a stream object exists (the info bar's streaming, also while it connects);
//   streamLive(): it delivers (its .live; a dropped stream's retry: its .opened, an older
//   cached data.js's .live); restart(): close it and resync;
//   closeLive(): close it, keeping the handle (workerGone clears it, through onStreamClosed).
// Its own module: new exports go in new modules (web-frontend.md).

import { fieldsFromCard } from "./session_fields.js";
import { hintEl } from "./bubbles.js";
import { withoutWorker } from "./format.js";
import { resyncRetry, streamDropEnd } from "./turn_events.js";
import { createResyncReach } from "./resync_reach.js";
import { keptCommandBubbles } from "./commands.js";
import { foldKey } from "./stage_waiting.js";
import { removeSession } from "./storage.js";
import { damagedIn } from "./damaged_session.js";
import { createSlowOpen } from "./slow_open.js";

// +opened+ false: the stream never delivered a frame (the proxy answered
// 503, or the bridge refused it), so a retry waits a moment rather than
// spinning through resync → stream → error.
export const STREAM_RETRY_MS = 3000;
// A re-read that failed (the phone still offline, chi web a moment): try it
// again, backing off, and stop when the tries run out. The running turn's DOM
// is left alone meanwhile: a worker that still owns the turn keeps showing it running,
// and the hub's next event for the session is the fallback once the tries end.
export const RESYNC_RETRIES = 3;
// A retry from a dropped stream's cursor that stayed open this long (or
// handled an event) earns the next drop a retry too; one that dropped sooner
// with nothing in between gives up to the re-read (no reconnect loop on a
// proxy that answers 200 and closes).
const STREAM_HELD_MS = 10_000;
// Retries in a row with no re-read between them: past this many the next
// drop re-reads (a stream that keeps dropping is not worth following).
const STREAM_RETRIES = 3;
// A participant whose last read had no live view (live_read not "ok": no
// worker, an older one, a failed read) re-reads on a hub event at most this
// often, unless the hub's status or bridge changed: every event would read
// their view on disk again (LOW2).
const UNLIVE_REREAD_MS = 10_000;

export function createSessionSync(deps) {
  const {
    store, historyEl, emptyEl, getSession, openStream, now = () => Date.now(),
    liveTurn, turnDom, questionCards, contextChips, participantsControl,
    page, later, tellSlowOpen = null,
  } = deps;
  const slowOpen = tellSlowOpen && createSlowOpen({ tell: tellSlowOpen });
  let streamControl = null;
  // The open stream picks up a dropped one (streamDropped), and how many
  // did in a row since the last re-read.
  let streamRetrying = false;
  let retriesInRow = 0;
  // resync() calls in flight, and whether a worker came up for the selected
  // session while one ran (its bridge_up event): the tail runs once more.
  let resyncsInFlight = 0;
  let resyncAgain = false;
  // A failed re-read keeps the drawn history and says so in the bar (resync_reach.js).
  const resyncReach = createResyncReach({ store, historyEl, errorHint: (message) => hintEl(`Error: ${message}`) });
  let resyncAttempts = 0;
  // When the last read said a participant has no live view (null: it has
  // one, or the reader is the owner), and the hub's status and bridge last
  // seen for the open session (null: none since it was opened).
  let unliveAt = null;
  let lastSeen = null;

  // The selected session's card changed: its owner and, without a live
  // stream, its status show in the info bar; a worker whose bridge is up
  // (a turn another client sent woke one, or a replacement after a kill)
  // gets the stream attached through one resync.
  function followSelectedSession(sess) {
    const streaming = !!(streamControl && streamControl.live);
    const seen = { status: sess.status, bridgeUp: !!sess.bridge_up };
    const changed = !lastSeen || lastSeen.status !== seen.status || lastSeen.bridgeUp !== seen.bridgeUp;
    // A worker came or went: a view panel's row (its words, its rev: Web::PluginPanelRows) is read again.
    if (lastSeen && lastSeen.bridgeUp !== seen.bridgeUp) contextChips?.refresh();
    lastSeen = seen;
    // A Verify gate that flips (a restart brought the feature) redraws the
    // cards' Verify fresh part: featureGates.
    store.batch(() => {
      store.update({ current: fieldsFromCard(sess) });
      store.setStatus(sess.status, "hub", { streaming });
    });
    if (streaming || !(sess.bridge_up || resyncReach.needsReread())) return;
    if (unliveAt !== null && !changed && !resyncReach.needsReread() && now() - unliveAt < UNLIVE_REREAD_MS) return;
    if (resyncsInFlight > 0) resyncAgain = true;
    else resync();
  }

  async function select(id) {
    slowOpen?.start(id);
    page.clearNotice();
    // A broken session opens nothing: its words, the page left as it was.
    // A hash change or back that named it: the URL goes back to the session
    // still open (none open: no session hash).
    const damaged = damagedIn(store.sessions, id);
    if (damaged && page.showDamaged) {
      if (store.selected) page.keepSessionHash?.(store.selected);
      else page.setSessionHash(null);
      return page.showDamaged(id, damaged);
    }
    const same = store.selected === id;
    // Leaving for another session: the fold this tab kept for the one left
    // has no page to come back to (stage_waiting.js). A reselect of the same
    // session keeps it: the page is redrawn, not left. No session open (the
    // first select): no key, and a removeItem(null) would delete "null".
    const leftFold = same ? null : foldKey(store.selected);
    if (leftFold) removeSession(leftFold);
    // What the user opened of its running turn, kept for this tab before the
    // reset below (session_view.js leaveSession; an older one has none).
    deps.view.leaveSession?.();
    // Its synchronous part in one batch: the active card, the composer and
    // the bar redraw once, at its end (never across the await).
    store.batch(() => {
      store.update({ selected: id });
      page.setSessionHash(id);
      historyEl.replaceChildren(hintEl("Loading…"));
      resyncReach.loading();
      emptyEl.classList.add("hidden");
      resyncAttempts = 0; // this session has its own re-read budget
      unliveAt = null;
      lastSeen = null;
      deps.view.forgetSession({ keepVerify: same });
      contextChips?.load(id);
      participantsControl?.load(id);
    });
    await resync();
    // A folded composer stays folded: typing on the page opens it.
    later.focusPrompt({ open: false });
  }

  // Clear everything that belongs to one turn's rendering.
  function resetTurnView() {
    closeStream();
    // workerGone and a re-render come through here: the answer_display wait
    // goes too.
    liveTurn.forget();
    questionCards.removeQuestion();
    questionCards.forgetContinue();
    page.setTurnRunning(false);
  }

  // @return whether another try is scheduled
  function retryResync(id, { endText = null, place } = {}) {
    if (id !== store.selected) return false;
    const { attempt, delayMs } = resyncRetry({ attempts: resyncAttempts, max: RESYNC_RETRIES, baseMs: STREAM_RETRY_MS });
    if (delayMs === null) return false;
    resyncAttempts = attempt;
    setTimeout(() => {
      if (id !== store.selected || (streamControl && streamControl.live)) return;
      resync({ endText, place });
    }, delayMs);
    return true;
  }

  // (Re)render the selected session from the server and stream on from the
  // event_seq that render covers. Used on select, when the stream resets
  // (its cursor could not be replayed) and when it dropped (workerGone).
  // Without a live bridge there is nothing to stream: the session's next
  // event with bridge_up (a worker another client woke) resyncs again
  // (followSelectedSession); a bridge_up that arrived while this ran is
  // taken by the tail. +endText+: what workerGone said about the turn the
  // worker left unfinished; shown again after the re-render when no worker
  // took over. +place+: the reader's place taken before something scrolled
  // (workerGone's end line); else the re-render takes it itself, as the read
  // lands (session_view.js capturePlace: null on select's "Loading…").
  // @return true once the session's read is drawn; anything else: this call
  // drew nothing (the read failed, or another session is open)
  async function resync({ endText = null, place } = {}) {
    const id = store.selected;
    if (!id) return;
    resyncsInFlight += 1;
    let data;
    try {
      try {
        const marks = slowOpen?.asked(id);
        data = await (marks ? getSession(id, { marks }) : getSession(id));
      } catch (e) {
        // A broken session (a link to it, a reload on it): its words, from
        // the read's 404 (chi web's damaged) or the list, not "not found".
        const damaged = e.status === 404 ? (e.body?.damaged || damagedIn(store.sessions, id)) : null;
        if (damaged && page.showDamaged) {
          later.sessionActions().leaveGoneSession(id, "not_found");
          return page.showDamaged(id, damaged);
        }
        if (e.status === 404) return later.sessionActions().leaveGoneSession(id, "not_found");
        if (id === store.selected) resyncReach.failed(id, e.message, { retrying: retryResync(id, { endText, place }) });
        return;
      }
      resyncAttempts = 0;
      if (id !== store.selected) return;
      retriesInRow = 0;
      const unlive = !!data.viewer?.id && typeof data.live_read === "string" && data.live_read !== "ok";
      unliveAt = unlive ? now() : null;
      // An archived session opens folded: decided once per visit, from its
      // first answer (the list may not hold it yet, or ever under ?dir).
      later.composer().decideVisit(data.session?.archived);
      const at = place !== undefined ? place : (deps.view.capturePlace?.() ?? null);
      const kept = keptCommandBubbles(historyEl, id);
      resetTurnView();
      deps.view.renderSessionView(data, { kept, place: at });
      resyncReach.drawn(id);
      later.ownerClaim().showPending();
      // Preview is read-only: a worker is woken only by POST /turn, so attach
      // only when a live bridge exists.
      store.update({ current: { streamSeq: typeof data.last_event_seq === "number" ? (data.last_event_id || data.last_event_seq) : null } });
      if (store.current.streamSeq !== null) startStream(id, store.current.streamSeq);
      else if (endText) page.addEndBubble(endText);
      slowOpen?.drawn(id, data);
      return true;
    } finally {
      resyncsInFlight -= 1;
      if (resyncsInFlight === 0 && resyncAgain) {
        resyncAgain = false;
        if (id === store.selected && !(streamControl && streamControl.live)) resync();
      }
    }
  }

  // A turn or command just woke the session's worker: follow its stream if
  // none is open, from the render's cursor. A render with none (no worker
  // then) streams from 0, the start of a new worker's events; should that
  // worker have been up already, turn_started says so (replaysDrawnTurn).
  function followWokenWorker() {
    if (streamControl?.live) return;
    startStream(store.selected, store.current.streamSeq ?? 0);
    // The stream opens on a worker that just came up, with no re-read: its view panels' words are read again.
    contextChips?.refresh();
    store.update({ current: { streamFromGuess: store.current.streamSeq === null } });
  }

  // +retry+: this stream picks up a dropped one from its cursor (streamDropped).
  function startStream(id, fromSeq, { retry = false } = {}) {
    store.update({ current: { streamFromGuess: false } });
    if (streamControl) {
      streamControl.close();
      streamControl = null;
    }
    const startedAt = now();
    streamRetrying = retry;
    const handle = openStream(id, fromSeq, later.handlers(), {
      // It opened, then dropped: the network or the worker; pick up from
      // its last event if it can (streamDropped), else re-read.
      onStreamClosed: () => streamDropped(id, handle, { retry, startedAt }),
      // It never opened: the worker left (idle exit, stop, crash) or is
      // starting, so re-read the session once one is live. A retry refused
      // (no worker, an old secret, no network yet: the browser says no more)
      // re-reads at once.
      onStreamError: () => workerGone(id, { opened: retry }),
    });
    streamControl = handle;
    store.touch("infoBar"); // streaming
  }

  // An opened stream dropped. The page (the owner's, a participant's: their
  // audience's cursor, the same `<seq>-<epoch>`) reconnects from the last
  // event it handled: the Bridge replays what came after, or answers a
  // cursor it can't replay (another worker, behind its ring) with a reset,
  // whose handler re-reads (stream_handlers.js). Nothing on the page changes
  // meanwhile; the stage says "reconnecting…" until it opens (streamLive).
  // Else, as before, workerGone: no cursor (an older server's plain seq),
  // STREAM_RETRIES retries in a row with no re-read, or a retry that dropped
  // again with nothing in between.
  function streamDropped(id, handle, { retry, startedAt }) {
    streamControl = null;
    if (id !== store.selected) return;
    const cursor = handle.lastEventId;
    const held = handle.eventReceived || now() - startedAt >= STREAM_HELD_MS;
    // A retry's give-up waits a moment (no reconnect loop) but is no sign
    // the worker left: a running turn stays running until the re-read.
    if (retry && !held) return workerGone(id, { delayed: true });
    if (!cursor || retriesInRow >= STREAM_RETRIES) return workerGone(id, { opened: handle.eventReceived });
    retriesInRow += 1;
    store.update({ current: { streamSeq: cursor } });
    startStream(id, cursor, { retry: true });
  }

  // +opened+ false: the stream never delivered (a turn running ends now,
  // the re-read waits STREAM_RETRY_MS); +delayed+: only the wait.
  function workerGone(id, { opened = true, delayed = !opened } = {}) {
    streamControl = null;
    if (id !== store.selected) return;
    // A turn that was running is over only when the worker really left: a
    // stream that merely dropped (no stop, it was open) waits for the re-read.
    const stopped = later.sessionActions().stoppingId() === id;
    const { endNow, endText } = streamDropEnd({ turnRunning: liveTurn.running, stopped, opened });
    // The reader's place, before the end line scrolls to the bottom: the
    // re-read puts it back. Without that scroll the re-read takes it itself.
    const place = endNow ? (deps.view.capturePlace?.() ?? null) : undefined;
    if (endNow) deps.view.endTurnView("gone", endText, { stopped });
    store.batch(() => {
      if (endNow && !stopped) page.setLiveStatus("idle");
      store.update({ current: { ...(store.current.owner === "worker" ? { owner: null } : {}), bridgeUp: false, runningCommand: null } });
      // Its card says "live" (the list's owner, or setLiveStatus's) until the
      // hub's event says otherwise: the worker is gone now, as far as this
      // tab can tell.
      if (store.sessions.find((s) => s.id === id)?.owner === "worker") page.replaceCard(id, withoutWorker);
      store.touch("infoBar"); // streaming
    });
    // Once: a worker still alive with a bridge (the stream dropped, not the
    // worker: chi web restarted) reconnects right here. Otherwise the next
    // worker's bridge_up event brings the stream back (followSelectedSession).
    const reconnect = () => {
      if (id !== store.selected || streamControl?.live) return;
      contextChips?.refresh();
      resync({ endText, place });
    };
    if (delayed) setTimeout(reconnect, STREAM_RETRY_MS);
    else reconnect();
  }

  function closeStream() {
    turnDom.reset();
    if (streamControl) {
      streamControl.close();
      streamControl = null;
    }
  }

  // The stream handlers' restart (a reset the cursor can't replay): close
  // the stream and resync.
  function restart() {
    streamControl?.close();
    streamControl = null;
    resync();
  }

  return {
    select, resync, followSelectedSession, followWokenWorker, workerGone, resetTurnView, closeStream, restart,
    // session_actions.js closeLiveStream: close only, the handle stays (workerGone clears it).
    closeLive: () => streamControl?.close(),
    hasStream: () => !!streamControl,
    // A first connect is live at once (as before: a slow one is no drop); a
    // retry only once it opened, so the stage says "reconnecting…" meanwhile.
    streamLive: () => !!(streamRetrying ? streamControl?.opened ?? streamControl?.live : streamControl?.live),
    // For the spec.
    startStream, retryResync,
  };
}
