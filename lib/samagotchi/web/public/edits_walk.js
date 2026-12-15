// Walking through the edits (messages-edit P4c; the design:
// ~/.claude/plans/messages-edit.mockup.html, section 3). "Show in the
// conversation" on an opened edit of the list closes the panel, switches to
// the Model's view as it was after that edit (the first k edits in force by
// their order number, LLMContextBatch.list's; chi's own stubs of outdated
// outputs, which have none, are applied at every step), jumps to its place
// and rings it. The pinned line says where you are ("Model's view · after
// edit 12 of 37"); ‹ and › go to the edit before and after.
//
// It is not a full history: it walks the edits in force now, in the order
// they were applied (design 8). Each step is a class change on what is
// drawn (llm-later on a form, its bubble, a left-out step: llm_view.css then
// shows the original), no request and no redraw. The forms are the show's
// (llm_forms.js data-edit, data-order); a dropped step's note (llm-added)
// speaks for its edits by id, so the list's id → order says when it shows.
// A redraw while walking (a resync) is stepped again.
//
// A module of its own: the page's modules are cached at unversioned URLs,
// and a new export on an old module would blank the page.

import { html, nothing } from "./vendor/lit-html.js";
import { revealInHistory } from "./history_reveal.js";

export const LATER = "llm-later";
export const RING = "llm-sel";
export const BODY_CLASS = "llm-walk";
const NOTE_MAX = 48;

// The list's numbered edits in order ({id, order, who, turn, note, items}).
export function walkEdits(list) {
  const edits = (Array.isArray(list?.turns) ? list.turns : []).flatMap((t) => (Array.isArray(t.edits) ? t.edits : []));
  return edits.filter((e) => Number.isInteger(e?.order)).sort((a, b) => a.order - b.order);
}

// The pinned line's words at +edit+ of +total+: {where, who, note}.
export function walkWords(edit, total) {
  const note = String(edit?.note || "").replace(/\s+/g, " ").trim();
  const cut = note.length > NOTE_MAX ? `${note.slice(0, NOTE_MAX - 1).trimEnd()}…` : note;
  return {
    where: `after edit ${edit?.order} of ${total}`,
    who: [edit?.who, Number.isInteger(edit?.turn) ? `turn ${edit.turn}` : null].filter(Boolean).join(", "),
    note: cut ? `"${cut}"` : "",
  };
}

// The pinned line while walking (llm_view.js draws it in #llmViewLine).
export function walkLineTemplate(step) {
  const w = walkWords(step.edit, step.total);
  const first = step.index <= 0;
  const last = step.index >= step.total - 1;
  return html`<span class="llm-line-what"><b>Model's view</b> · ${w.where}${w.who ? html`<span class="llm-walk-who"> · ${w.who}</span>` : nothing}${w.note ? html`<span class="llm-walk-note"> · <span class="q">${w.note}</span></span>` : nothing}</span><span class="llm-line-acts"><button type="button" class="llm-walk-nav" data-llm-act="prev" aria-label="The edit before" title="The edit before" ?disabled=${first}>‹</button><button type="button" class="llm-walk-nav" data-llm-act="next" aria-label="The edit after" title="The edit after" ?disabled=${last}>›</button><button type="button" class="llm-line-link" data-llm-act="list">List</button><button type="button" class="llm-line-link" data-llm-act="everything">Everything</button></span>`;
}

const orderOf = (el) => Number(el.dataset.order);

// The page as it was after the edit numbered +k+: every form of a later
// edit (and its bubble, its left-out step, a dropped step's note that only
// later edits speak for) classed LATER; +orders+ the list's id → order.
// +k+ null: none (the view as it is now).
export function applyStep(root, k, orders = new Map()) {
  const later = (n) => k !== null && Number.isFinite(n) && n > k;
  for (const el of root.querySelectorAll(".llm-form[data-order], .llm-left[data-order]")) {
    const on = later(orderOf(el));
    el.classList.toggle(LATER, on);
    const bubble = el.parentElement?.classList.contains("llm-edited") ? el.parentElement : null;
    if (bubble) bubble.classList.toggle(LATER, on);
  }
  for (const el of root.querySelectorAll(".llm-added[data-edit]")) {
    const ids = el.dataset.edit.split(/\s+/).filter(Boolean);
    el.classList.toggle(LATER, ids.length > 0 && ids.every((id) => later(orders.get(id))));
  }
  for (const gen of root.querySelectorAll(".gen.llm-left-step")) {
    const marks = [...gen.querySelectorAll(".llm-left")];
    gen.classList.toggle(LATER, marks.length > 0 && marks.every((m) => m.classList.contains(LATER)));
  }
}

// Where +edit+ shows on the page: the part its form is in (a bubble, a
// row), else the row that carries its dropped step's note, else what its
// items name (a ref, a tool id), else its first row's turn opening. null
// when none is drawn.
export function editPlace(root, edit) {
  const id = String(edit?.id || "");
  if (!id) return null;
  const forms = [...root.querySelectorAll(".llm-form[data-edit], .llm-left[data-edit]")].filter((el) => el.dataset.edit === id);
  const shown = forms.find((el) => !el.classList.contains("llm-left"));
  if (shown) return shown.closest(".activity-row") || shown.parentElement;
  const noted = [...root.querySelectorAll(".llm-added[data-edit]")].find((el) => el.dataset.edit.split(/\s+/).includes(id));
  if (noted) return noted.closest(".activity-row") || noted.parentElement;
  for (const item of Array.isArray(edit?.items) ? edit.items : []) {
    const ref = String(item?.ref || "");
    const tool = ref.replace(/^step:/, "") || String(item?.id || "");
    const byRef = ref && [...root.querySelectorAll("[data-ref]")].find((el) => el.dataset.ref === ref);
    if (byRef) return byRef;
    const row = tool && [...root.querySelectorAll(".activity-row[data-tool-id]")].find((el) => el.dataset.toolId === tool);
    if (row) return openingOf(row) || row;
  }
  const left = forms[0];
  return left ? openingOf(left) : null;
}

// The opening (the prompt bubble) of the turn +el+ is in.
function openingOf(el) {
  let node = el.closest(".turn-work") || el.closest("#history > *");
  while (node && !(node.matches?.(".bubble.user, .bubble.note.turn-start"))) node = node.previousElementSibling;
  return node || null;
}

// @param historyEl #history; view the conversation's views (llm_view.js):
//   show(view), drawLine(); openList() the panel
export function createEditsWalk({ historyEl, view, body = document.body, win = window }) {
  let state = null;
  let ringed = null;
  let observer = null;
  let pending = false;

  function ring(el) {
    ringed?.classList.remove(RING);
    ringed = el || null;
    ringed?.classList.add(RING);
  }

  function paint({ jump = false } = {}) {
    if (!state) return;
    const edit = state.edits[state.index];
    applyStep(historyEl, edit.order, state.orders);
    const place = editPlace(historyEl, edit);
    ring(place);
    if (jump && place) show(place);
    view.drawLine?.();
  }

  // What hides +el+ opens (a finished block's outline folds its quiet steps: it opens on the ref:reveal event, as
  // refs.js showRow asks; then history_reveal.js), then it scrolls to the middle.
  function show(el) {
    const View = el.ownerDocument?.defaultView || win;
    const reveal = new View.CustomEvent("ref:reveal", { bubbles: true, detail: {} });
    el.dispatchEvent(reveal);
    revealInHistory(el);
    const scroll = () => el.scrollIntoView?.({ block: "center" });
    if (reveal.detail?.until) reveal.detail.until.then(scroll);
    else scroll();
  }

  // A redraw of #history while walking (a resync): the new nodes are stepped again, the ring put back.
  function watch() {
    if (observer || !win.MutationObserver) return;
    observer = new win.MutationObserver(() => {
      if (!state || pending) return;
      pending = true;
      win.requestAnimationFrame(() => { pending = false; paint(); });
    });
    observer.observe(historyEl, { childList: true });
  }

  function end() {
    if (!state) return;
    state = null;
    observer?.disconnect();
    observer = null;
    ring(null);
    applyStep(historyEl, null);
    body.classList.remove(BODY_CLASS);
    view.drawLine?.();
  }

  return {
    // Shows the Model's view as it was after +id+ (an edit of +list+, the panel's GET …/edits), at its place.
    async start(id, list) {
      const edits = walkEdits(list);
      const index = edits.findIndex((e) => e.id === id);
      if (index < 0) return false;
      state = { edits, index, total: edits.length, orders: new Map(edits.map((e) => [e.id, e.order])), starting: true };
      body.classList.add(BODY_CLASS);
      watch();
      try {
        await view.show("model");
      } finally {
        if (state) state.starting = false;
      }
      paint({ jump: true });
      return true;
    },
    // ‹ (-1) and › (+1).
    step(dir) {
      if (!state) return;
      const next = Math.max(0, Math.min(state.total - 1, state.index + dir));
      if (next === state.index) return;
      state.index = next;
      paint({ jump: true });
    },
    end,
    // A view chosen by hand (the switch, Everything) ends the walk; the walk's own switch doesn't.
    viewChosen() {
      if (state && !state.starting) end();
    },
    // What the pinned line draws while walking, null otherwise.
    line: () => (state ? { edit: state.edits[state.index], index: state.index, total: state.total } : null),
    walking: () => !!state,
  };
}
