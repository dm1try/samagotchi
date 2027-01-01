// The Model's view's forms of an edited part (messages-edit P4b; the
// design: ~/.claude/plans/messages-edit.mockup.html, section 1): what the
// model reads in its place, drawn inside the item that is already there
// (a bubble, a tool row), next to what it was. Everything (the page's
// first view) shows the item as it happened, with no mark: the form is
// hidden there. body.llm-model (llm_view.js) shows the forms in place of
// the originals (llm_view.css). No new direct child of #history.
//
// The data is the owner's show's (Web::MessageDisplay#with_forms,
// LLMContextForms): an item's +llm+ ({text, edit, order, who, kind}: a
// whole entry the model reads as one stub line, or a masked text under
// its "(edited by …)" line), a tool row's +edit.llm+ ({text} its stub,
// {added} the line a dropped step's note adds after it, {left_out} a step
// the model doesn't get at all). The words are the server's (the lib's
// stubs), never retyped here.
//
// A module of its own: the page's modules are cached at unversioned URLs,
// and a new export on an old module would blank the page.

import { html, nothing } from "./vendor/lit-html.js";

// The kinds whose form is a stub line (the bubble then looks like one).
const STUBS = new Set(["drop", "forget", "cut"]);

// Whether +llm+ is an item's form to draw.
export function hasForm(llm) {
  return !!llm && typeof llm === "object" && typeof llm.text === "string";
}

// The classes an edited bubble adds: llm-edited, and llm-stub for a stub.
export function formClasses(llm) {
  if (!hasForm(llm)) return "";
  return ` llm-edited${STUBS.has(llm.kind) || !llm.kind ? " llm-stub" : ""}`;
}

// The edit's data on the form (the panel's Show in the conversation and
// its stepping read them later).
function editAttrs(llm) {
  return { edit: llm.edit ? String(llm.edit) : nothing, order: Number.isInteger(llm.order) ? String(llm.order) : nothing };
}

// A bubble's form: a masked text's "(edited by …)" line set apart, then
// the text; a stub's one line.
export function bubbleFormTemplate(llm) {
  if (!hasForm(llm)) return nothing;
  const { edit, order } = editAttrs(llm);
  const text = String(llm.text);
  const cut = llm.kind === "replace" ? text.indexOf("\n") : -1;
  const body = cut > 0 ? html`<span class="llm-by">${text.slice(0, cut)}</span>${text.slice(cut)}` : text;
  return html`<div class="llm-form" data-edit=${edit} data-order=${order}>${body}</div>`;
}

// A tool row's form (+edit+: the row's mark, its +llm+): its stub, the line
// a dropped step's note adds, or the mark of a row the model doesn't get.
export function rowFormTemplate(edit) {
  const llm = edit && typeof edit === "object" ? edit.llm : null;
  if (!llm || typeof llm !== "object") return nothing;
  const { edit: id, order } = editAttrs(llm);
  if (llm.left_out) return html`<span class="llm-left" hidden data-edit=${id} data-order=${order}></span>`;
  if (typeof llm.text === "string") return html`<div class="llm-form llm-row-text" data-edit=${id} data-order=${order}>${llm.text}</div>`;
  if (typeof llm.added === "string") {
    const of = Array.isArray(llm.for) && llm.for.length ? llm.for.join(" ") : nothing;
    return html`<div class="llm-form llm-added" data-edit=${of}>${llm.added}</div>`;
  }
  return nothing;
}

// Whether the model doesn't get step +gen+ (a step is left out whole: its
// rows all carry llm.left_out); turn_block.js marks its <details> so.
export function leftOutStep(gen) {
  const rows = gen?.tools || [];
  return rows.length > 0 && rows.every((row) => row?.edit?.llm?.left_out);
}

// What the model is sent of a turn's work, for the turn's summary line in the
// Model's view (turn_block.js): +turn+ without the steps it doesn't get
// and how many those are; null when it gets them all.
export function sentWork(turn) {
  const left = (turn?.gens || []).filter(leftOutStep).length;
  if (!left) return null;
  return { turn: { ...turn, gens: turn.gens.filter((gen) => !leftOutStep(gen)) }, left };
}

// The Model's view's summary line of a turn's work: what it is sent, counted
// by +summary+ (turn_model.js blockSummary), and the steps left out, plainly.
export function sentSummaryText(sent, summary) {
  return `${summary(sent.turn)} · ${sent.left} step${sent.left === 1 ? "" : "s"} left out`;
}

// The Model's view's words for an outline's fold of +gens+ ("3 steps · 1 left
// out"); null when the model gets them all.
export function sentFoldText(gens) {
  const left = gens.filter(leftOutStep).length;
  if (!left) return null;
  const sent = gens.length - left;
  return `${sent} step${sent === 1 ? "" : "s"} · ${left} left out`;
}

// A finished turn's refs on its live bubbles (the tail read's refs, from
// Bridge#tail_frame: {opening, answer}, in every session since P4c): the
// prompt bubble (data-turn-id) and the answer (data-answer-turn) drawn live
// carry none until then. The Model's view and the list find parts by them.
export function stampTurnRefs(root, turnId, refs) {
  if (!root || !turnId || !refs || typeof refs !== "object") return;
  const id = String(turnId);
  // The newest match: a turn id can come again (a repeated id's turn), and the turn that just ended is the last.
  const opening = refs.opening && [...root.querySelectorAll(".bubble.user[data-turn-id]")].findLast((el) => el.dataset.turnId === id);
  if (opening && !opening.dataset.ref) opening.dataset.ref = String(refs.opening);
  const answer = refs.answer && [...root.querySelectorAll(".bubble[data-answer-turn]")].findLast((el) => el.dataset.answerTurn === id);
  if (answer && !answer.dataset.ref) answer.dataset.ref = String(refs.answer);
}
