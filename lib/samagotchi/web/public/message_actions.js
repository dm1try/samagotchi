// The bundles' buttons on an answer (a manifest's message_actions:,
// docs/plugins.md, Message actions). chi web sends them as data with GET
// …/context (Web::MessageActionRows); revise_stack.js draws them in the row
// under each finished answer, before Revise. A tap arms the message box: a
// chip names the button and the answer, and the next Send runs the bundle's
// command as "/btw about <turn id>\n<text>" (docs/internals/web-frontend.md,
// Message actions). Every word of a row is a bundle's: drawn as text only.
//
// The armed one belongs to the draft: it is kept per session (in this tab and
// in session_prefs.js), so a session switch or a reload doesn't leave its
// text to go out as a plain message. Unlike Revise an emptied box keeps it:
// only its ✕, its send, or another one armed (Revise, Verify) lets go.
import { html, nothing, render } from "./vendor/lit-html.js";
import { failedText, notTaken } from "./failed_send.js";
import { cantText } from "./format.js";
import { knownSend } from "./known_send.js";
import { composerAfterAck } from "./restore.js";
import { MESSAGE_ACTION } from "./message_action_key.js";
import { forget, read, write } from "./session_prefs.js";
import { workerPredates } from "./worker_features.js";

// The worker's feature (MessageActions::FEATURE), and a row's one place.
export const FEATURE = "message_actions";
const PLACE = "answer";
const TURN = "{turn}";
// From this many buttons in a row a phone puts the row under the answer's
// text, where it wraps (index.html .many).
export const MANY = 3;

// The buttons of a read of GET …/context this page can draw; null before
// one (a switch), or from a chi web without them.
export function actionRows(data) {
  if (!Array.isArray(data?.message_actions)) return null;
  return data.message_actions.filter((row) => row?.on === PLACE
    && ["key", "bundle", "label", "command"].every((field) => typeof row[field] === "string" && row[field]));
}

// Why +row+'s button is off on the open session's worker, or null: a live
// worker from before the buttons, or one that started before the bundle was
// installed (its own command list, +commandsLive+, lacks the command). A
// worker that isn't up isn't asked: the send wakes a new one.
export function offReason(row, { workerFeatures, bridgeUp, commands, commandsLive } = {}) {
  const name = row.command.split(" ")[0];
  const missing = bridgeUp === true && commandsLive === true && Array.isArray(commands) && !commands.some((c) => c.name === name);
  return missing || workerPredates(workerFeatures, bridgeUp, FEATURE) ? `restart this session to use ${row.label}` : null;
}

// The line the command gets: the format is the bundles' contract.
export function actionLine(command, turnId, text) {
  return `${command.replace(TURN, () => turnId)}\n${text}`;
}

// The composer line's words while one is armed.
export function armedHint(label) {
  return `Enter: ${label} · not added to the conversation · ✕ cancels`;
}

export function actionChipTemplate(armed, { refused = null, onClear } = {}) {
  if (!armed) return nothing;
  const text = refused ? `${armed.label}: ${refused}` : [armed.label, armed.answer].filter(Boolean).join(": ");
  return html`<span class=${refused ? "revise-chip refused" : "revise-chip"} title=${text}><span class="revise-chip-text">${text}</span><button type="button" class="revise-chip-clear" aria-label=${`Cancel ${armed.label}`} title="Cancel (your text stays)" @click=${onClear}>✕</button></span>`;
}

// @param chipEl     #actionChip
// @param historyEl  #history
// @param store      the session store (selected; current: workerFeatures, bridgeUp, commands, commandsLive, owner)
// @param composer   send_turn.js's (the drafts by key, the button)
// @param sendCommand (id, line, {clientId, card}) data.js's
// @param onChange   () the buttons, the composer line and Send are redrawn
// @param onArm      () one was armed by a tap: another module's armed state goes, the box takes the focus
// @param toEnd      () the history goes to its end (a send)
// @param followWokenWorker, leaveGoneSession(id, why), sent(id), toast(text, action, options): send_turn.js's
export function createMessageActions({
  chipEl, historyEl, store, clientId, composer, sendCommand, onChange = () => {}, onArm = () => {}, toEnd = () => {},
  followWokenWorker = () => {}, leaveGoneSession = () => {}, sent = () => {}, toast = () => {},
}) {
  // The open session's buttons, null until its context was read.
  let rows = null;
  // Each session's armed one ({key, turn_id, label, answer}), as this tab knows it.
  const kept = new Map();
  let shown = "";
  let armed = null;
  // What the chip was last drawn with, so a redraw that finds the same tells no one.
  let drawnRefusal = null;
  let flight = null;

  const rowOf = (key) => rows?.find((row) => row.key === key) ?? null;

  function stored(id) {
    try {
      const saved = JSON.parse(read(MESSAGE_ACTION, id) ?? "null");
      return ["key", "turn_id", "label"].every((field) => typeof saved?.[field] === "string") ? saved : null;
    } catch (_) {
      return null;
    }
  }

  function keep(id, action) {
    kept.set(id, action);
    if (!id) return;
    if (action) write(MESSAGE_ACTION, id, JSON.stringify(action));
    else forget(MESSAGE_ACTION, id);
  }

  // Why the armed one can't be sent now, or null. Its answer is looked for
  // only in a history that is drawn.
  function refusal() {
    if (!armed || !rows) return null;
    const row = rowOf(armed.key);
    if (!row) return "this button is no longer available";
    const off = offReason(row, store.current);
    if (off) return off;
    const gone = historyEl.querySelector("[data-turn-id]")
      && !historyEl.querySelector(`.bubble.output[data-answer-turn="${CSS.escape(armed.turn_id)}"]`);
    return gone ? "that answer is no longer in this conversation" : null;
  }

  function drawChip() {
    const refused = refusal();
    render(actionChipTemplate(armed, { refused, onClear: () => { set(null); composer.focus(); } }), chipEl);
    chipEl.hidden = !armed;
    const flipped = refused !== drawnRefusal;
    drawnRefusal = refused;
    return flipped;
  }

  function set(action) {
    armed = action;
    keep(shown, action);
    drawChip();
    onChange();
  }

  function arm(key, turnId, answer) {
    const row = rowOf(key);
    if (!row || offReason(row, store.current)) return;
    set({ key, turn_id: turnId, label: row.label, answer });
    onArm();
  }

  // +action+ was sent from session +id+: it is armed no longer, unless
  // another one is since.
  function letGo(id, action) {
    if (store.selected === id) {
      if (armed === action) set(null);
    } else if (kept.get(id) === action) keep(id, null);
  }

  async function send() {
    const id = store.selected;
    const action = armed;
    if (!id || !action || flight) return;
    const row = rowOf(action.key);
    const refused = refusal() || (composer.chips(id).length ? "text only" : null);
    if (refused === "text only") return toast(`${action.label} takes text only`);
    if (refused) return toast(`${action.label}: ${refused}`);
    if (!row) return toast(`${action.label} isn't ready yet: try again in a moment`);
    const text = composer.text(id).trim();
    if (!text) return;
    const here = () => store.selected === id;
    flight = action;
    composer.button.disabled = true;
    const line = actionLine(row.command, action.turn_id, text);
    const sendId = composer.sending(id, text, { kind: "command", send: line, request: { card: true } });
    let failed = null;
    toEnd();
    try {
      const known = knownSend(await sendCommand(id, line, { clientId, card: true, sendId }));
      if (known?.back) {
        const outcome = composer.settle(id, text, null, { back: true });
        return toast(`${action.label}: ${failedText(outcome, known.text, { bare: known.why, sure: true })}`, null, { sticky: true });
      }
      if (known?.text) toast(`${action.label} ${known.text}`);
      letGo(id, action);
      composer.setText(id, composerAfterAck({ sent: text, current: composer.text(id) }));
      sent(id);
      if (here()) followWokenWorker();
    } catch (e) {
      failed = e;
      const outcome = composer.settle(id, text, failed);
      if (e.code === "owned_by_tui" && here()) return store.update({ current: { owner: "tui" } });
      if (e.code === "not_found" && here()) return leaveGoneSession(id, "not_found");
      const words = e.code === "unknown_command" ? `Not sent: ${row.bundle} didn't load in this session` : cantText(action.label, e);
      toast(failedText(outcome, words, { sure: notTaken(e) }), null, { sticky: true });
    } finally {
      composer.settle(id, text, failed);
      flight = null;
      composer.button.disabled = store.current.owner === "tui" || (here() && !!refusal());
      if (here()) composer.focus();
    }
  }

  return {
    // GET …/context read (context_chips.js onRead; {} as a session is left).
    read(data) {
      const next = actionRows(data);
      if (JSON.stringify(next) === JSON.stringify(rows)) return;
      rows = next;
      drawChip();
      onChange();
    },
    // The session now open ("" the start page): its armed one shows.
    show(id) {
      if (id === shown) return;
      shown = id;
      if (!kept.has(id)) kept.set(id, id ? stored(id) : null);
      armed = kept.get(id);
      drawChip();
      onChange();
    },
    armed: () => armed,
    // A line of an earlier page was taken after all (resend.js): the button it was armed with goes.
    resent(id, line) {
      const action = kept.get(id) ?? stored(id);
      if (!action || !line.includes(action.turn_id)) return;
      kept.set(id, action);
      letGo(id, action);
    },
    // Another module's armed state takes the box (Revise, Verify).
    disarm() { if (armed) set(null); },
    blocked: () => !!armed && !!refusal(),
    hint: () => (armed ? armedHint(armed.label) : null),
    send,
    arm,
    // revise_stack.js: how many buttons an answer gets, and they themselves.
    count: () => rows?.length ?? 0,
    buttons(turnId, answer) {
      return (rows ?? []).map((row) => {
        const off = offReason(row, store.current);
        const on = armed?.key === row.key && armed.turn_id === turnId;
        return html`<button type="button" class=${on ? "message-action-btn armed" : "message-action-btn"} data-message-action=${row.key} data-turn=${turnId} aria-pressed=${on ? "true" : "false"} aria-label=${answer ? `${row.label}: ${answer}` : row.label} ?disabled=${!!off} title=${off ?? (row.title || nothing)}>${on ? `${row.label}…` : row.label}</button>`;
      });
    },
    // The history was drawn again: the armed one's answer may have come or gone.
    drawn() { if (armed && drawChip()) onChange(); },
  };
}
