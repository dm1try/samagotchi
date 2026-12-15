// The conversation's two views (messages-edit P4b; the design:
// ~/.claude/plans/messages-edit.mockup.html, section 1). Everything: the
// conversation as it happened, the same as before, no marks on rows; a
// session opens with it. The Model's view: the same page, each edited part
// showing what the model reads in its place (llm_forms.js draws both forms
// inside the item, llm_view.css picks one by body.llm-model), the steps the
// model doesn't get gone, and a line pinned above the history (#llmViewLine,
// outside #history) that says so, with List and Everything on it.
//
// Kept per session, per browser (session_prefs.js, llm_view_key.js LLM_VIEW).
//
// Fresh rows (design 8): rows drawn live carry no edit data, and a ✂ event
// (an edit applied: a turn's forget, a plugin's drop) changes what the model
// reads of rows already drawn. So the page notes each ✂ event (+noteEdit+);
// with one since the rows were drawn, the switch to the Model's view, and a
// turn's end while it is on, read the session again first (+resync+: a
// fresh render that keeps the reader's place). Everything reads nothing.
// Otherwise a switch is a class change: no request, no redraw, the reader's
// place kept (reader_place.js).
//
// A module of its own: the page's modules are cached at unversioned URLs,
// and a new export on an old module would blank the page.

import { html, nothing, render } from "./vendor/lit-html.js";
import { capturePlace, restorePlace } from "./reader_place.js";
import { shouldFollowScroll } from "./scroll.js";
import { read, write, forget } from "./session_prefs.js";
import { LLM_VIEW } from "./llm_view_key.js";

export const MODEL = "model";
export const EVERYTHING = "everything";
export const BODY_CLASS = "llm-model";

// The pinned line's words for +count+ edits in force (the chip's number).
export function lineWords(count) {
  const n = Number(count) || 0;
  return n > 0 ? `all ${n} edit${n === 1 ? "" : "s"}` : "";
}

// @param historyEl #history; lineEl #llmViewLine (the pinned line)
// @param session() the open session's id; count() its edits in force
// @param resync({place}) a fresh render of the open session (session_sync.js), a promise; +place+ the
//   reader's place taken before the class changed the layout
// @param openList() opens the list of edits (the chip's panel)
// @param onChange() the view changed (the chip's state, the panel's switch)
// @param walkLine() the pinned line while walking through the edits (edits_walk.js walkLineTemplate's), else null
// @param onStep(dir) ‹ (-1) or › (+1) on that line; onShow(view) a view is about to show (a walk's end)
export function createLlmView({ historyEl, lineEl, body = document.body, session, count = () => 0, resync, openList = () => {},
  onChange = () => {}, walkLine = () => null, onStep = () => {}, onShow = () => {} }) {
  let stale = false;
  let shownFor = null;

  const on = () => body.classList.contains(BODY_CLASS);

  function drawLine() {
    if (!lineEl) return;
    const shown = on() && !!session();
    lineEl.hidden = !shown;
    if (!shown) return render(nothing, lineEl);
    const walk = walkLine();
    if (walk) return render(walk, lineEl);
    const words = lineWords(count());
    render(html`<span class="llm-line-what"><b>Model's view</b>${words ? ` · ${words}` : ""}</span><span class="llm-line-acts"><button type="button" class="llm-line-link" data-llm-act="list">List</button><button type="button" class="llm-line-link" data-llm-act="everything">Everything</button></span>`, lineEl);
  }

  // The class, with the reader's place kept: the edited parts above the
  // viewport change height (a step left out, a stub for a long answer).
  function setClass(model) {
    if (on() === model) return;
    const follow = shouldFollowScroll(historyEl);
    const place = follow ? null : capturePlace(historyEl);
    body.classList.toggle(BODY_CLASS, model);
    if (place) restorePlace(historyEl, place);
    else if (follow) historyEl.scrollTop = historyEl.scrollHeight;
  }

  lineEl?.addEventListener("click", (e) => {
    const act = e.target.closest?.("[data-llm-act]")?.dataset.llmAct;
    if (act === "list") openList();
    if (act === "everything") show(EVERYTHING);
    if (act === "prev" || act === "next") onStep(act === "prev" ? -1 : 1);
  });

  // Shows +view+ for the open session and keeps it (Everything: the key
  // goes, it is the default). The Model's view after a ✂ event reads the
  // session again first, the class set before the render (the place is put
  // back against the new layout).
  async function show(view) {
    const id = session();
    if (!id) return;
    onShow(view);
    const model = view === MODEL;
    if (model) write(LLM_VIEW, id, MODEL);
    else forget(LLM_VIEW, id);
    if (model && stale) {
      // The place as the reader sees it now, before the class moves the layout.
      const place = shouldFollowScroll(historyEl) ? null : capturePlace(historyEl);
      body.classList.add(BODY_CLASS);
      drawLine();
      onChange();
      stale = false;
      await resync({ place });
      return;
    }
    setClass(model);
    drawLine();
    onChange();
  }

  return {
    on,
    show,
    // A ✂ event: the rows drawn before it may read otherwise in the Model's view.
    noteEdit() { stale = true; },
    // A turn ended: with the Model's view on and a ✂ event since the rows were
    // drawn, read the session again.
    turnEnded() {
      if (!on() || !stale) return null;
      stale = false;
      return resync();
    },
    // The open session's view was drawn from a fresh read, or another session
    // opened: its view setting applies (a session never set: Everything).
    sessionShown() {
      const id = session();
      if (id !== shownFor) {
        shownFor = id;
        stale = false;
        body.classList.toggle(BODY_CLASS, !!id && read(LLM_VIEW, id) === MODEL);
      }
      drawLine();
    },
    drawLine,
  };
}
