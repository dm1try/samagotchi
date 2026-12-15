// "Don't send to the model…": the selection bar's pill and its one small
// question (messages-edit P4c; the design:
// ~/.claude/plans/messages-edit.mockup.html, sections 4 and 5).
//
// Selecting text in an answer, a message of yours or a tool row offers one
// more pill in the bar (annotate_bar.js +extra+). It names the entry by its
// ref (the show's data-ref on a bubble, the row's data-tool-id: "t41",
// "step:t41"); an item the page can't name yet (a live bubble before its
// turn's tail read, a row of the running turn, an older session's derived
// id) shows no pill. On an entry already not sent (it holds a Model's view
// form of an edit, llm_forms.js) the pill reads "Not sent: show the edit"
// and opens the list at that edit.
//
// The question (a popover at the selection; a bottom sheet on a phone, the
// chip popover's shell) asks why, says the cost, and "Don't send" sends
// `/edits drop REF "NOTE"` as a session command: during a turn it waits with
// the queued command's line ("queued: runs after this turn", commands.js),
// nothing new drawn. The cost comes from the worker: a dry run (POST
// …/edits with dry_run; chi web starts the worker when none runs, an
// action runs the session). Until it answers the line reads "counting…",
// and the button already works. Its words are the worker's
// (EditsCommand.dry_answer's cost, a refusal's why), never retyped here.
//
// The owner's page only (edits_wiring.js). A module of its own: the page's
// modules are cached at unversioned URLs, and a new export on an old module
// would blank the page.

import { html, nothing, render } from "./vendor/lit-html.js";
import { createChipPopover } from "./chip_popover.js";
import { createLatest } from "./latest.js";

// A ref a /edits drop line takes (EditsCommand::REF): a stored output id;
// a whole entry's ("#57:3fa2").
const TOOL_ID = /^t\d+$/;
const ENTRY = /^#\d+:[0-9a-f]{4}$/;
export const COUNTING = "counting…";

// The edit a part of the page shows as not sent (its Model's view form's
// data-edit), null when none: a bubble's own form, a row's stub or its
// left-out mark (not a dropped step's added note: that speaks for the
// steps after the row).
export function shownEdit(el) {
  const form = el?.querySelector?.(":scope > .llm-form:not(.llm-added)[data-edit], :scope > .llm-left[data-edit]");
  return form?.dataset.edit || null;
}

// What a selection's +source+ (annotations.js annotationSource) names:
// {kind: "answer"|"message"|"output", ref, step (a row's whole step), edit
// (shown as not sent)}, or null where the page can't name it. +live(el)+:
// whether +el+ belongs to the running turn (its rows' outputs aren't stored
// yet, its bubbles have no ref).
export function askTarget(source, { live = () => false } = {}) {
  const root = source?.root;
  if (!root || live(root)) return null;
  if (source.kind === "answer") {
    const ref = root.dataset?.ref;
    return ENTRY.test(ref || "") ? { kind: "answer", ref, step: null, edit: shownEdit(root) } : null;
  }
  if (source.kind === "user") {
    const bubble = root.closest?.(".bubble.user");
    const ref = bubble?.dataset.ref;
    return ENTRY.test(ref || "") ? { kind: "message", ref, step: null, edit: shownEdit(bubble) } : null;
  }
  if (source.kind === "tool") {
    const id = root.dataset?.toolId;
    return id && TOOL_ID.test(id) ? { kind: "output", ref: id, step: `step:${id}`, edit: shownEdit(root) } : null;
  }
  return null;
}

// What the list (GET …/edits) says is not sent: its edits' items by ref
// ("#57:3fa2", "step:t52") and output id ("t41") → the edit's id. Rows and
// bubbles drawn before a ✂ event carry no form (llm_forms.js), so the page
// reads this list after one (edits_wiring.js) and asks it too. A step's
// item names its first call ("step:t52") and, from P4c on, every result's
// id (+ids+): each row of the step finds it by its own id or its step ref.
export function notSentIndex(list) {
  const index = new Map();
  for (const turn of Array.isArray(list?.turns) ? list.turns : []) {
    for (const edit of Array.isArray(turn?.edits) ? turn.edits : []) {
      for (const item of Array.isArray(edit?.items) ? edit.items : []) {
        if (item?.ref) index.set(String(item.ref), edit.id);
        if (item?.id) index.set(String(item.id), edit.id);
        for (const id of Array.isArray(item?.ids) ? item.ids : []) {
          index.set(String(id), edit.id);
          index.set(`step:${id}`, edit.id);
        }
      }
    }
  }
  return index;
}

// +target+ with its edit from +index+ (notSentIndex) when its forms name none.
export function withListedEdit(target, index) {
  if (!target || target.edit || !index?.size) return target;
  const edit = index.get(target.ref) || (target.step && index.get(target.step)) || null;
  return edit ? { ...target, edit } : target;
}

// The pill for +target+: {label, short (a phone's), title, edit}.
export function pillWords(target) {
  if (!target) return null;
  if (target.edit) return { label: "Not sent: show the edit", short: "Not sent: show the edit", title: "The model is not sent this: open its edit in the list", edit: target.edit };
  return { label: "Don't send to the model…", short: "Don't send…", title: `Stop sending this ${target.kind} to the model`, edit: null };
}

// The question's words for +target+ (+whole+: a row's whole step chosen).
export function askWords(target, { whole = false, running = false } = {}) {
  const noun = whole ? "step" : target.kind;
  return {
    title: `Don't send this ${noun} to the model`,
    why: `Why: the model reads this note in place of the ${noun}.`,
    stays: `The ${noun} stays on this page and in the session. The list of edits can restore it.`,
    button: running ? "Don't send (after this turn)" : "Don't send",
  };
}

// A word as a session line names it (WorkingSetSteer.quote): quoted, with
// its quotes and backslashes escaped, so a note that starts like a ref
// ("t41 was…") stays the note.
export function quoteWord(word) {
  return `"${String(word).replace(/["\\]/g, (c) => `\\${c}`)}"`;
}

// The line "Don't send" runs: `/edits drop REF "NOTE"` (the note on one line).
export function dropLine(ref, note) {
  const text = String(note ?? "").replace(/\s+/g, " ").trim();
  return `/edits drop ${ref}${text ? ` ${quoteWord(text)}` : ""}`;
}

// The cost line from a dry run's answer: the refusal's why when the drop
// can't be made, else the worker's cost sentence. {text, refused}.
export function costWords(answer) {
  const refused = Array.isArray(answer?.refused) ? answer.refused : [];
  if (refused.length) return { text: refused.map((r) => r?.why).filter(Boolean).join("; ") || "can't be dropped", refused: true };
  return { text: typeof answer?.cost === "string" && answer.cost ? answer.cost : "", refused: false };
}

// @param session() the open session's id
// @param dryRun(id, ops) POST …/edits {ops, dry_run: true}, a promise of the answer
// @param run(line) runs a session command (the composer's: its line drawn, queued during a turn)
// @param running() whether a turn runs
export function createEditAsk({ session, dryRun, run, running = () => false, doc = document, win = window }) {
  // The anchor the popover is placed at: the selection's box, kept after the selection is gone.
  const anchor = doc.createElement("div");
  anchor.className = "edit-ask-anchor";
  anchor.setAttribute("aria-hidden", "true");
  doc.body.appendChild(anchor);
  // Its shell needs a host for its delegated chip click: none here.
  const host = doc.createElement("div");
  let target = null;
  let whole = false;
  let note = "";
  let cost = null;
  let busy = false;
  const latest = createLatest(session);

  const shell = createChipPopover({
    id: "editAsk", className: "ctx-popover edit-ask", width: 380, el: host, anchor: ".edit-ask-anchor", openers: ".edit-ask-anchor, #annotateBar",
    sheet: true, label: "Don't send to the model", session,
    summary: () => (target && session() ? {} : null),
    show: () => paint(),
    onClose: () => {
      latest.drop();
      target = null;
    },
    onAct: (act) => onAct(act),
    doc, win,
  });

  function count() {
    if (!target) return;
    const still = latest.begin();
    cost = null;
    const ref = whole ? target.step : target.ref;
    dryRun(session(), [{ op: "drop", refs: [ref] }]).then((answer) => {
      if (!still()) return;
      cost = costWords(answer);
      paint();
    }, (e) => {
      if (!still()) return;
      cost = { text: `Can't count: ${e?.message || e}`, refused: false, failed: true };
      paint();
    });
  }

  function paint() {
    if (!target) return;
    const words = askWords(target, { whole, running: running() });
    const choice = target.step ? html`<span class="seg" role="group" aria-label="What"><button type="button" class=${whole ? "" : "on"} aria-pressed=${String(!whole)} data-act="part:output">this output</button><button type="button" class=${whole ? "on" : ""} aria-pressed=${String(whole)} data-act="part:step">the whole step</button></span>` : nothing;
    const line = cost ? cost.text : COUNTING;
    const blocked = busy || !!cost?.refused;
    render(html`<div class="more-grip" aria-hidden="true"></div><div class="ea-title"><strong>${words.title}</strong></div>${choice}
      <input class="ea-why" type="text" name="chi-edit-note" autocomplete="off" aria-label="Why" placeholder="Why (the model reads it)" .value=${note} @input=${(e) => { note = e.target.value; }} @keydown=${onKey}>
      <div class="ea-fine">${words.why}</div>
      <div class=${`ea-cost${cost ? "" : " counting"}${cost?.refused || cost?.failed ? " refused" : ""}`} aria-live="polite">${line}</div>
      <div class="ea-fine">${words.stays}</div>
      <div class="ea-foot"><button type="button" class="ws-act-b ea-cancel" data-act="close">Cancel</button><button type="button" class="ws-act-b ea-send" data-act="send" ?disabled=${blocked}>${words.button}</button></div>`, shell.pop);
    shell.replace?.();
  }

  function onKey(e) {
    if (e.key === "Enter" && !e.isComposing) {
      e.preventDefault();
      send();
    }
  }

  function onAct(act) {
    if (act === "send") return send();
    if (act.startsWith("part:")) {
      const next = act === "part:step";
      if (next === whole) return null;
      whole = next;
      paint();
      return count();
    }
    return null;
  }

  async function send() {
    if (!target || busy || cost?.refused) return;
    const line = dropLine(whole ? target.step : target.ref, note);
    busy = true;
    try {
      shell.close();
      await run(line);
    } finally {
      busy = false;
    }
  }

  return {
    // Opens the question for +t+ (askTarget's) at +rect+ (the selection's box).
    open(t, rect) {
      if (!t || !session()) return;
      if (shell.isOpen()) shell.close();
      target = t;
      whole = false;
      note = "";
      cost = null;
      busy = false;
      const r = rect || { left: win.innerWidth / 2, top: win.innerHeight / 2, width: 0, height: 0 };
      Object.assign(anchor.style, { left: `${r.left}px`, top: `${r.top}px`, width: `${Math.max(1, r.width)}px`, height: `${Math.max(1, r.height)}px` });
      shell.open(anchor);
      // The dry run after the question shows: it may wait for a worker to start.
      count();
      if (!shell.pop.classList.contains("sheet")) shell.pop.querySelector(".ea-why")?.focus({ preventScroll: true });
    },
    close: () => { if (shell.isOpen()) shell.close(); },
    isOpen: () => shell.isOpen(),
    // A turn started or ended: the button's words follow.
    redraw: () => { if (shell.isOpen()) paint(); },
  };
}
