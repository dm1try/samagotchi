// The composer's delivery line (web, steer delivery P4w): a row above the
// text field in a session, always there so the composer never changes
// height (the stage above it would jump). Idle it holds the key hint; while
// the open session's turn runs it says where a message typed now goes in,
// and offers the other two deliveries as links (a phone has no row: idle
// the line is gone; running it lies over the session bar's left, where
// status, ctx and speed are, only while it matters: the text field focused
// or holding text or images, or a choice armed, the last written here as
// data-armed; index.html):
//
//   ↳ goes in after this thinking step · 2:31 · 31k chars    cut in now · queue for after the turn
//   ↳ goes in after this tool call (execute · 0:12)           queue for after the turn
//
// While watching (empty field, no image, nothing armed), the desktop row shows
// only the destination (and a cutting-off reason); typed text, an image or an
// armed choice reveals the details. Focus alone does not count; the links and row stay.
//
// Send (Enter, the button) is next_step; "queue for after the turn" (or
// Alt/Option+Enter) runs the message as a turn of its own after this one;
// "cut in now" (a click only: it throws the thinking away) cuts a
// thinking-only generation (the worker's SteerCut rule: once it has
// thought for the model's cut_after seconds). A link clicked with an empty
// composer arms its choice for the next Enter; Esc or a second click
// disarms it.
//
// While a participant's turn runs, the worker queues the owner's input behind it whatever it
// asks (never a steer or a cut into their turn): Enter queues, no cut is
// offered, and the line says so.
//
// A participant looking (the participant main page: +viewerTurn+) gets no
// cut and no links: in their own turn the message goes in at its next step
// (Alt+Enter queues it), on a worker that takes it; in anyone else's it
// runs as their own turn afterwards (the worker queues it).
//
// deliveryLine is pure (node tests); deliveryLineTemplate is its lit view.
import { html, nothing, render } from "./vendor/lit-html.js";

export const QUEUE_LABEL = "queue for after the turn";
export const CUT_LABEL = "cut in now";
// A phone's row (≤ 600 px) is short: its text and chips.
const QUEUE_SHORT = "queue";
const CUT_SHORT = "cut in";
// Alt+Enter to a worker without the delivery feature: not sent (a queue
// would steer it), the text kept, this said.
export const QUEUE_NEEDS_WORKER = "Not sent: queueing needs a newer worker (it would steer the running turn). "
  + "Restart it (chi sessions restart ID, or the update badge), then send again.";
// The line while a participant's turn runs (the worker queues).
export const PARTICIPANT_TURN_QUEUES = "goes in as your own turn after this participant's turn";
export const PARTICIPANT_TURN_QUEUES_SHORT = "after their turn";
// A participant's line: their own turn, the owner's, another participant's.
export const OWN_TURN_STEERS = "goes in at the next step · Alt+Enter keeps it for after the turn";
export const OWN_TURN_STEERS_SHORT = "goes in at the next step";
export const OWN_TURN_QUEUES = "goes in as your own turn after this one";
export const AFTER_OWNER = "Your message goes in as your own turn after the owner's";
export const afterTheirs = (name) => `Your message goes in as your own turn after ${name}'s`;
export const AFTER_SHORT = "after this turn";
// The idle row: the keys (the placeholder's hint before the row existed).
export const IDLE_HINT = "Enter to send · Shift+Enter newline · ↑ history";
// The same for a viewer without the prompt history (a participant).
export const IDLE_HINT_NO_HISTORY = "Enter to send · Shift+Enter newline";

// m:ss (h:mm:ss past an hour) of +seconds+; "" when unknown.
export function clockText(seconds) {
  if (seconds == null || !Number.isFinite(seconds) || seconds < 0) return "";
  const total = Math.floor(seconds);
  const h = Math.floor(total / 3600);
  const m = Math.floor((total % 3600) / 60);
  const s = String(total % 60).padStart(2, "0");
  return h ? `${h}:${String(m).padStart(2, "0")}:${s}` : `${m}:${s}`;
}

// "812 chars", "31k chars"; "" for none.
export function charsText(count) {
  if (!count) return "";
  return count < 1000 ? `${count} chars` : `${Math.round(count / 1000)}k chars`;
}

// Seconds the current generation has run: from the page's own clock (its
// first thinking delta, thinkingAt, as the worker's cut counts; else its
// startedAt, set at generation_started), else from the worker's snapshot
// (+serverGen+: {thinking_only, age, at}; a page that joined mid-generation
// has no start of its own: age as of +at+, the page's clock when the
// snapshot came); null when neither.
export function genAge(gen, serverGen, now) {
  const since = gen?.thinkingAt ?? gen?.startedAt;
  if (since != null) return Math.max(0, (now - since) / 1000);
  if (serverGen?.age != null && serverGen.at != null) return serverGen.age + Math.max(0, (now - serverGen.at) / 1000);
  return null;
}

// Whether the generation has streamed only thinking: thinking, no visible
// text, no tool call (the worker's GenerationPhase, freshness aside: a
// stale cut is the worker's to refuse or hold, its ack says which). The
// worker's own word (+serverGen+) wins: it also sees tool-call chunks.
function thinkingOnly(gen, serverGen) {
  if (!gen?.thinking || gen.text?.trim() || gen.tools?.length) return false;
  return serverGen?.thinking_only !== false;
}

// What the line shows for the running turn:
//   phase      stage_model.js liveSlots(turn).phase
//   gen        the current gen (turn_model.js: thinking, text, tools, startedAt)
//   tool       the running call: {name, startedAt} (activity.js row), or null
//   cutAfter   the run's cut wait in seconds (turn_started / current_turn
//              cut_after): 0 is cutting off, null unknown (an older worker)
//   serverGen  the snapshot's current_turn.generation with `at`, or null
//   now        the page's clock (ms)
//   armed      "cut" | "queue" | null: the choice the next Enter sends
//   canQueue   the worker takes delivery: queue (its "delivery" feature)
//   model      the session's model, for the cut-off reason
//   participantTurn  the running turn is a participant's: Enter queues,
//              no cut (the worker queues the owner's input behind it)
//   viewerTurn  a participant looks: {own, steer, by} (their own turn, it
//              takes their message at its next step, its author's name or
//              null for the owner's); null on the owner's page
// → {text, short, parts: [{text, detail}], cut: {enabled, shown, reason, label, short}, queue:
//    {enabled, shown, label, short}, armed, enter}: short is the phone's text;
//    armed is what is still armed (a cut no longer possible disarms); enter
//    what Enter sends ("cut", "queue" or null: a steer). With
//    cutting off the cut link goes (the text says why); without the
//    feature the queue link goes. parts preserves text's order; detail marks
//    the clock, size, cut wait and Enter hint for the quiet-row CSS (a tool's
//    closing parenthesis stays outside its clock detail).
export function deliveryLine({ phase = "thinking", gen = null, tool = null, cutAfter = null, serverGen = null, now = Date.now(),
  armed = null, canQueue = true, model = "", participantTurn = false, viewerTurn = null } = {}) {
  if (viewerTurn) return viewerLine(viewerTurn);
  const cutOff = cutAfter === 0 || (cutAfter != null && cutAfter < 0);
  const thinking = phase === "thinking" && thinkingOnly(gen, serverGen);
  const age = genAge(gen, serverGen, now);
  const part = (text, detail = false) => ({ text, detail });
  let whereParts;
  let short;
  let reason = "";
  if (phase === "running a tool") {
    const name = tool?.name || "tool";
    const clock = clockText(tool?.startedAt != null ? (now - tool.startedAt) / 1000 : null);
    whereParts = clock ? [
      part(`goes in after this tool call (${name}`),
      part(` · ${clock}`, true),
      part(")"),
    ] : [part(`goes in after this tool call (${name})`)];
    short = ["after this tool call", clock].filter(Boolean).join(" · ");
    reason = "a tool is running: only a thinking step can be cut";
  } else if (phase === "waiting for you") {
    whereParts = [part("goes in once the card above is answered")];
    short = "after the card's answer";
    reason = "the turn waits for you";
  } else if (phase === "writing" || phase === "writing the answer") {
    whereParts = [part("goes in after this answer; the turn may go on")];
    short = "after this answer";
    reason = "the model is writing: only a thinking step can be cut";
  } else if (thinking) {
    const clock = clockText(age);
    const chars = charsText(gen.thinking.length);
    whereParts = [
      part("goes in after this thinking step"),
      ...(clock ? [part(` · ${clock}`, true)] : []),
      ...(chars ? [part(` · ${chars}`, true)] : []),
    ];
    short = ["after this thinking", clock].filter(Boolean).join(" · ");
  } else {
    whereParts = [part("goes in after this step")];
    short = "after this step";
    reason = "nothing to cut until the model thinks";
  }
  if (cutOff) reason = `cutting is off for ${model || "this model"}`;
  const cutEnabled = !cutOff && thinking;
  let wait = "";
  if (cutEnabled && cutAfter > 0 && age != null && age < cutAfter) wait = `cuts at about ${clockText(cutAfter)} if you choose ${CUT_LABEL}`;
  const effective = (armed === "cut" && cutEnabled) || (armed === "queue" && canQueue) ? armed : null;
  const enter = effective;
  const parts = whereParts.map((p, i) => ({
    ...p,
    text: i === 0 ? `\u21B3 ${cutOff ? `${reason} · ` : ""}${p.text}` : p.text,
  }));
  if (wait) parts.push(part(` · ${wait}`, true));
  // A phone's short row leaves it out: its ticked chip says it.
  if (effective) parts.push(part(" · Enter sends", true));
  if (participantTurn) {
    return {
      text: `\u21B3 ${PARTICIPANT_TURN_QUEUES}`,
      short: `\u21B3 ${PARTICIPANT_TURN_QUEUES_SHORT}`,
      parts: [part(`\u21B3 ${PARTICIPANT_TURN_QUEUES}`)],
      cut: { enabled: false, shown: false, reason: "", label: CUT_LABEL, short: CUT_SHORT },
      queue: { enabled: true, shown: true, label: `${QUEUE_LABEL} \u2713`, short: `${QUEUE_SHORT} \u2713` },
      armed: null,
      enter: "queue",
    };
  }
  const tick = (label, which) => (enter === which ? `${label} \u2713` : label);
  return {
    text: parts.map((p) => p.text).join(""),
    parts,
    short: `\u21B3 ${short}`,
    cut: { enabled: cutEnabled, shown: !cutOff, reason: cutEnabled ? "" : reason, label: tick(CUT_LABEL, "cut"), short: tick(CUT_SHORT, "cut") },
    queue: { enabled: canQueue, shown: canQueue, label: tick(QUEUE_LABEL, "queue"), short: tick(QUEUE_SHORT, "queue") },
    armed: effective,
    enter,
  };
}

// A participant's line (deliveryLine's +viewerTurn+): no links; Enter
// steers only into their own turn on a worker that takes it.
function viewerLine({ own = false, steer = false, by = null } = {}) {
  const none = { enabled: false, shown: false, reason: "", label: QUEUE_LABEL, short: QUEUE_SHORT };
  const line = (text, short, enter) => ({
    text, short, parts: [{ text, detail: false }], cut: { ...none, label: CUT_LABEL, short: CUT_SHORT }, queue: none, armed: null, enter,
  });
  if (own && steer) return line(`\u21B3 ${OWN_TURN_STEERS}`, `\u21B3 ${OWN_TURN_STEERS_SHORT}`, null);
  if (own) return line(`\u21B3 ${OWN_TURN_QUEUES}`, `\u21B3 ${AFTER_SHORT}`, "queue");
  return line(by ? afterTheirs(by) : AFTER_OWNER, `\u21B3 after ${by ? `${by}'s` : "the owner's"} turn`, "queue");
}

// The line's view: +line+ is deliveryLine's; +onCut+ / +onQueue+ the
// links' clicks. A disabled cut stays in place, its reason on hover.
export function deliveryLineTemplate(line, { onCut, onQueue } = {}) {
  const on = line.enter ?? line.armed;
  const link = (which, part, onClick) => html`<button type="button" class="delivery-link ${which}${on === which ? " armed" : ""}"
    ?disabled=${!part.enabled} title=${part.reason || nothing} aria-label=${part.label} aria-pressed=${on === which ? "true" : "false"}
    @mousedown=${(e) => e.preventDefault()} @click=${onClick}><span class="long">${part.label}</span><span class="short">${part.short}</span></button>`;
  const links = [line.cut.shown ? link("cut", line.cut, onCut) : null, line.queue.shown ? link("queue", line.queue, onQueue) : null]
    .filter(Boolean);
  const where = (line.parts || [{ text: line.text, detail: false }]).map((part) =>
    part.detail ? html`<span class="detail">${part.text}</span>` : part.text);
  return html`<span class="delivery-where" title=${line.text}><span class="long">${where}</span><span class="short">${line.short}</span></span><span class="delivery-links">${links.map((l, i) =>
    (i ? html`<span class="delivery-sep" aria-hidden="true">·</span>${l}` : l))}</span>`;
}

// The idle row: the key hint (none on a phone: no keyboard keys there).
function idleTemplate(hint = IDLE_HINT) {
  return html`<span class="delivery-where idle"><span class="long">${hint}</span><span class="short"></span></span>`;
}

// The row on the page: the key hint while idle, the line while the turn
// runs (its clock ticking every TICK_MS), nothing outside a session; the
// armed choice is kept here. No page globals: the page passes its hooks.
//   read()           deliveryLine's inputs but now and armed (the turn's
//                    phase, gen, tool, cutAfter, serverGen, canQueue, model)
//   composerEmpty()  nothing typed and no image chips: a link arms
//   send(delivery)   send the composer's line with +delivery+ ("cut", "queue")
const TICK_MS = 500;

// +note()+: a bundle's armed button's words, shown in place of all this, or null.
// +history+: the viewer walks a prompt history with ↑ (the idle hint says so).
export function createDeliveryControl({ el, read, composerEmpty, send, now = () => Date.now(), history = true,
  note = () => null, setTimer = (fn, ms) => setInterval(fn, ms), clearTimer = (t) => clearInterval(t) }) {
  // "off" (no session: the row is gone), "idle" or "running".
  let mode = "off";
  let armed = null;
  let timer = null;
  let line = null;

  const click = (which) => {
    if (mode !== "running" || !line?.[which]?.enabled) return;
    if (!composerEmpty()) {
      armed = null;
      mark();
      send(which);
      return;
    }
    armed = armed === which ? null : which;
    refresh();
  };

  // For a phone's CSS (index.html): whether a choice is armed while the
  // turn runs ("1" or ""): the line shows then. Not the queue chip's
  // pressed look: a participant's turn draws it with nothing armed.
  const mark = () => {
    el.dataset.armed = mode === "running" && armed ? "1" : "";
  };

  function refresh() {
    // The box holds something else than a message (message_actions.js): its
    // words in the row, no cut or queue, the row as an idle one.
    const other = mode === "off" ? null : note();
    el.classList.toggle("running", mode === "running" && !other);
    if (other) {
      armed = null;
      mark();
      render(idleTemplate(other), el);
      return;
    }
    if (mode !== "running") {
      mark();
      if (mode === "idle") render(idleTemplate(history ? IDLE_HINT : IDLE_HINT_NO_HISTORY), el);
      return;
    }
    line = deliveryLine({ ...read(), now: now(), armed });
    // A choice no longer possible (a tool started) disarms.
    armed = line.armed;
    mark();
    render(deliveryLineTemplate(line, { onCut: () => click("cut"), onQueue: () => click("queue") }), el);
  }

  return {
    // +next+: "off", "idle" or "running".
    show(next) {
      if (next !== mode) {
        mode = next;
        el.hidden = mode === "off";
        if (mode === "running") timer ??= setTimer(refresh, TICK_MS);
        else {
          clearTimer(timer);
          timer = null;
          armed = null;
          line = null;
        }
      }
      refresh();
    },
    refresh,
    click,
    armed: () => armed,
    // What this send goes in as while the turn runs ("cut", "queue" or
    // null), the armed choice let go; idle, none.
    take() {
      const was = mode === "running" && line ? line.enter : armed;
      if (armed) {
        armed = null;
        refresh();
      }
      return was || null;
    },
    // Esc: the armed choice goes.
    disarm() {
      if (!armed) return false;
      armed = null;
      refresh();
      return true;
    },
    line: () => line,
  };
}
