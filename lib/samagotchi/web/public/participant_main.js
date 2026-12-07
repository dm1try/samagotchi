// The main page for a participant (an invited person's link): what is
// theirs on the owner's page, wired from app.js in a few lines. Made only
// on a grant's page (data present: <body data-session>, which chi web
// stamps for a grant alone); what it decides is read through the viewer's
// privileges in app.js (any first, then own and turnMine()).
//
//   - The grant's session (<body data-session>) is the page's one session,
//     whatever the hash says; no start page, no list.
//   - Who they are (viewer_self.js), from each show's `viewer`: their own
//     turns and prompts, the owner's labelled "owner".
//   - The top row's name and the link's end, the bottom row in the bar's
//     place, the closed composer (participant_bar.js).
//   - The running turn: whose it is (turn_started's author and `mine`), so
//     Stop turn shows on their own only and the delivery line says where a
//     message goes; and whether it waits for the owner (question_requested
//     / continue_offered's `kind`; stage_owner_wait.js draws it).
//   - Their usage and limit, read again from the show at each turn's end
//     (the light re-reads carry no viewer); the show's bundle panels' words
//     for the bottom row (plugin_panel.js participantBarWords).
//   - A link that ended mid-session (a 401 from chi web): the composer gives
//     way to the server's sentence, instead of the owner's signed-out banner.
//
// See docs/internals/web-frontend.md (The participant's page).
import { render } from "./vendor/lit-html.js";
import { setViewerSelf } from "./viewer_self.js";
import { authorColor, participantAuthor } from "./participant_model.js";
import { barItems, barTemplate, CLOSING_CODES, closedLine, closedTemplate, whoTemplate } from "./participant_bar.js";
import { participantBarWords } from "./plugin_panel.js";

// The worker features a participant's composer reads: their message goes
// into their own running turn at its next step (Delivery::OWN_TURN_STEER_FEATURE).
export const PARTICIPANT_STEER = "participant_steer";
// A 401 whose words the page couldn't read (an auth proxy's own answer).
export const LINK_ENDED = "this link no longer opens the session";

// The events that end a turn: whose turn it was and its wait go, and the
// viewer is read again (their spend moved).
const TURN_ENDS = ["turn_completed", "turn_canceled", "turn_failed"];
// The owner's question, approval or Continue offer, and their answers:
// chi web sends a participant the kind alone, never a card's content.
const WAITS = ["question_requested", "continue_offered"];
const WAIT_ENDS = ["question_answered", "question_cancelled", "continue_resolved"];

// @param body       the page's <body> (data-session, data-session-title)
// @param topBar     #topBar: the logo, title, their name, the link's end
// @param infoBar    #infoBar: the bottom row takes its place
// @param composer   #composer: given way to the closed line
// @param store      the session store (store.current: ctxPct, timing, workerFeatures)
// @param running()  a turn runs (liveTurn.running)
// @param stage      the stage view (turnDom): redraw()
// @param read(id)   the session's show (data.js getSession)
// @param probe(id)  a fetch Response of the session's brief read, whose 401 carries the ended link's words
// @param onClosed() the composer closed or opened again (the Revise buttons follow)
export function createParticipantMain({ body, topBar, infoBar, composer, store, running, stage, read, onClosed = () => {},
  probe = (id) => fetch(`/api/sessions/${encodeURIComponent(id)}?brief=1`, { headers: { Accept: "application/json" } }) }) {
  const sessionId = body.dataset.session || null;
  let viewer = null;
  // The running turn's author: {author, name, mine}; null between turns.
  let turnBy = null;
  // What the running turn waits for the owner on (a kind), or null.
  let waitKind = null;
  // The last generation's speed ({decode_tps, source}).
  let speed = null;
  // A refusal that closed the composer ({code, text}).
  let refusal = null;
  let reading = null;
  // A second turn ended while a re-read was out: one more after it.
  let readAgain = false;
  // What the last show said the session waits for the owner on: a reload
  // or a resync mid-wait gets no question event (no cards for them), only
  // this; the replay's turn_started keeps it.
  let showWait = null;
  // Live turn starts so far: a re-read begun before one is stale about the wait.
  let starts = 0;
  // The session's title as the last show read it (chi web's participant title).
  let title = null;
  // The bundles' words for the bottom row, from the last show that carried panels.
  let words = [];

  // The top row: a plain logo (not the owner's new-session button), their
  // name and the link's end after the title.
  const logo = document.createElement("span");
  logo.className = "brand plain-brand";
  logo.textContent = "chi";
  topBar.prepend(logo);
  const who = document.createElement("span");
  who.id = "participantWho";
  topBar.querySelector("#sessionTitleRow")?.after(who);
  // The bottom row, in the owner's info line's place.
  const row = document.createElement("div");
  row.id = "participantBar";
  infoBar.prepend(row);
  infoBar.querySelector("#infoText")?.setAttribute("hidden", "");
  const closed = document.createElement("div");
  closed.id = "participantClosed";
  closed.hidden = true;
  composer.after(closed);
  body.classList.add("participant-view");

  const redraw = () => store.touch("infoBar");

  function drawTop() {
    const color = viewer?.id ? authorColor(participantAuthor(viewer.id)) : null;
    render(whoTemplate({ name: viewer?.name, endsAt: viewer?.usage?.expires_at, color }), who);
  }

  function drawClosed() {
    const line = closedLine({ capReached: !!viewer?.cap_reached, usage: viewer?.usage, refusal });
    const flips = closed.hidden === !!line;
    closed.hidden = !line;
    composer.hidden = !!line;
    body.classList.toggle("participant-closed", !!line);
    if (line) {
      closed.dataset.kind = line.kind;
      render(closedTemplate(line), closed);
    }
    if (flips) onClosed();
  }

  // A show's viewer: who they are, their usage, whether the session waits.
  // +fresh+ false: a re-read a turn started after (its wait is stale).
  // +panels+: the show's (an older chi web's has none: the words stay).
  function shown(next, { fresh = true, panels } = {}) {
    // A grant's viewer names its id; the owner's none.
    if (!next?.id) return;
    viewer = next;
    if (Array.isArray(panels)) words = participantBarWords(panels);
    setViewerSelf(next);
    // A session the owner started again (it runs, or was read not stopped)
    // takes the stopped line back.
    if (refusal?.code === "session_stopped" && !next.session_stopped) refusal = null;
    if (fresh) {
      showWait = next.waiting_for_owner || null;
      if (running()) waitKind = showWait;
    }
    drawTop();
    drawClosed();
    stage.redraw?.();
    redraw();
  }

  // The viewer again from the show (its usage moved, or its cap).
  async function reread() {
    if (!sessionId) return null;
    if (reading) {
      readAgain = true;
      return reading;
    }
    const at = starts;
    reading = read(sessionId).then((data) => {
      if (typeof data?.session?.title === "string" && data.session.title) title = data.session.title;
      shown(data?.viewer, { fresh: at === starts, panels: data?.panels });
    }, () => {}).finally(() => {
      reading = null;
      if (readAgain) {
        readAgain = false;
        reread();
      }
    });
    return reading;
  }

  function started(data) {
    turnBy = { author: data?.author || null, name: data?.author_name || null, mine: !!data?.mine };
    // A replayed start (a load or resync mid-turn) is the turn the show read:
    // its wait stands. A live one starts unwaited.
    if (data?.replayed) waitKind = showWait;
    else {
      starts += 1;
      waitKind = null;
      showWait = null;
    }
    if (refusal?.code === "session_stopped") {
      refusal = null;
      drawClosed();
    }
  }

  // The stream's handlers (stream_handlers.js) with a participant's own
  // reading of the events chi web sends them bare or cut down. +waits+
  // false: the owner's question and Continue events are the page's own
  // handlers' (a viewer who answers cards gets the cards).
  function wrapHandlers(handlers, { waits = true } = {}) {
    const wrapped = { ...handlers };
    wrapped.turn_started = (data) => {
      started(data);
      handlers.turn_started?.(data);
      stage.redraw?.();
    };
    for (const type of TURN_ENDS) {
      wrapped[type] = (data) => {
        waitKind = null;
        if (!data?.replayed) showWait = null;
        const out = handlers[type]?.(data);
        turnBy = null;
        reread();
        redraw();
        return out;
      };
    }
    if (!waits) return withSpeed(wrapped, handlers);
    // No card: the stage's waiting look says for what kind of thing.
    for (const type of WAITS) {
      wrapped[type] = (data) => {
        waitKind = data?.kind || "question";
        stage.redraw?.();
        redraw();
      };
    }
    for (const type of WAIT_ENDS) {
      wrapped[type] = (data) => {
        waitKind = null;
        if (!data?.replayed) showWait = null;
        stage.redraw?.();
        redraw();
      };
    }
    return withSpeed(wrapped, handlers);
  }

  // The last generation's speed, for the bottom row.
  function withSpeed(wrapped, handlers) {
    wrapped.generation_completed = (data) => {
      if (data?.speed && Number.isFinite(Number(data.speed.decode_tps))) speed = data.speed;
      return handlers.generation_completed?.(data);
    };
    return wrapped;
  }

  function lastSpeed() {
    if (speed) return speed;
    const records = store.current.timing?.turnRecords || [];
    const last = [...records].reverse().find((r) => Number(r.decode_tps) > 0);
    return last ? { decode_tps: last.decode_tps, source: last.tps_source } : null;
  }

  function drawBar() {
    const isRunning = running();
    const status = isRunning ? (waitKind ? "waiting" : "running") : "idle";
    const startedAt = Date.parse(store.current.timing?.activeTurn?.started_at || "");
    const turnMs = isRunning && Number.isFinite(startedAt) ? Math.max(0, Date.now() - startedAt) : null;
    render(barTemplate(barItems({
      status, ctxPct: store.current.ctxPct, windowSource: store.current.ctxWindowSource, speed: lastSpeed(), turnMs,
      usage: viewer?.usage, mode: viewer?.mode, liveUnavailable: viewer?.live_unavailable, words,
    })), row);
  }

  // A refused send (send_turn.js): the codes that close the composer
  // close it (the cap: from the show read again); @return whether it was one.
  function refused(error) {
    const code = error?.code;
    if (!CLOSING_CODES.includes(code)) return false;
    if (code === "cap_reached") {
      viewer = viewer ? { ...viewer, cap_reached: true } : viewer;
      drawClosed();
      reread();
      return true;
    }
    refusal = { code, text: error.body?.detail || error.message };
    drawClosed();
    return true;
  }

  // chi web refused the page's credential (data.js onAuthLost): their link
  // ended. The server's sentence: a refused send's own (refused), else the
  // 401 of a brief read.
  let ended = false;
  async function linkEnded() {
    if (ended) return;
    ended = true;
    let found = null;
    try {
      const res = await probe(sessionId);
      const answer = await res.json();
      if (res.status === 401 && answer?.detail) found = { code: answer.error || "token_revoked", text: answer.detail };
    } catch (_) { /* unreachable or not JSON: the words below */ }
    if (refusal?.code?.startsWith("token_")) return;
    refusal = found || { code: "token_revoked", text: LINK_ENDED };
    drawClosed();
  }

  return {
    sessionId,
    shown,
    wrapHandlers,
    drawBar,
    refused,
    linkEnded,
    // The session title the top row shows: the one chi web gave the page.
    title: () => title || body.dataset.sessionTitle || "",
    // Whether their composer is closed (no Revise then: participant_revise.js).
    closed: () => !closed.hidden,
    // The running turn is theirs (turn_started's `mine`, which only their
    // audience stream carries): app.js's "own" privileges read it.
    turnMine: () => !!turnBy?.mine,
    // The same, under its name for an older cached app.js (the mixed-cache rule): drop after one release.
    canCancel: () => !!turnBy?.mine,
    // What the stage's waiting look says, while a turn runs.
    ownerWait: () => (running() ? waitKind : null),
    // The delivery line's input (delivery_line.js viewerTurn): whose turn
    // runs, and whether a message goes into it (their own, on a worker that
    // takes it).
    deliveryTurn: () => ({
      own: !!turnBy?.mine,
      steer: !!turnBy?.mine && (store.current.workerFeatures || []).includes(PARTICIPANT_STEER),
      by: turnBy?.author && !turnBy.mine ? turnBy.name || "another participant" : null,
    }),
  };
}
