// ── Annotate ───────────────────────────────────────────────────────────────
// Selecting text in an answer, thinking, a tool row or an own message shows
// "Annotate" and the presets (web.annotate_presets); Annotate appends the
// quote (with where it came from) to the composer, a preset the quote with
// its text as the note. Nothing is sent. The bar lives outside #history,
// which is re-rendered whole. The selection is read when it changes: a live
// bubble rewrites its text at every flush, which would collapse it by the time
// a button is clicked. With a mouse, the bar waits for the button's release:
// it doesn't follow a drag.
//
// A bundle's pills (chi.annotation) come after the presets: each prepares
// its command line with the selection (annotate_actions.js), at most 3
// inline, the rest behind "⋯". Last, "Copy link" where the page has a
// link for the selection (a claim link, claim_link.js). Then, set apart, one
// pill of the page's own (+extra+: the owner's "Don't send to the model…",
// edit_ask.js), when the selection's entry offers it.
//
// On a touch screen the bar docks above the composer instead: the OS's own
// selection menu (Copy, Look Up…) and the handles sit next to the selection,
// right where the bar would float.
//
// The quoting rules are annotations.js'; this is the bar.

import { annotateBarLeft, annotationSource, quoteBlock } from "./annotations.js";
import { presetNote } from "./annotate_presets.js";
import { actionEnabled, actionTitle, sameActions, selectionFields, splitInline } from "./annotate_actions.js";

// @param presets the presets: each a text (annotate_presets.js
//   parsePresets) or {label, text} (verify_preset.js)
// @param canAnnotate () => whether the open session takes annotations (one
//   is open and the composer can send)
// @param roots () => the elements a selection may start in (the history,
//   the stage)
// @param isLive (root) => whether a source root is still streaming (refused
//   until its step closes)
// @param onQuote (text) runs with the quote (and a preset's note) to append
//   to the composer; the selection is cleared and the bar hidden first
// @param disabledPreset (preset) → a reason to disable it, else null
// @param offeredPreset (preset, source, range) → whether the selection
//   offers it (default: every preset); one not offered is hidden, not
//   disabled (Verify outside a turn's final answer: verify_target.js)
// @param actions () => the open session's annotation actions
//   (annotate_actions.js annotationActions), read on every selection
// @param running () => whether a turn runs (a send pill may wait for it)
// @param onAction (action, fields) runs with a clicked pill's action and the
//   selection's {quote, text, source}; the selection is cleared and the bar
//   hidden first
// @param dock () => the element the bar docks above on a touch screen
//   (the composer's dock); without one, or when it isn't laid out, the
//   bar docks at the bottom of the window
// @param source (node) => where a selection starting at +node+ came from,
//   {kind, root, …}, or null where the page isn't annotatable
//   (annotations.js annotationSource by default)
// @param quote (text, source) => the quote block for the selected +text+
//   (annotations.js quoteBlock by default), or null for no text
// @param link (source, range) => the selection's link, {url, title}, or
//   null for no "Copy link" (the default); +range+ the selection clipped
//   to +source+'s root
// @param onLink (link) runs on "Copy link"; the selection is cleared and
//   the bar hidden first
// @param extra (source) => the last pill for the selection, {label, short
//   (a docked bar's), title}, or null for none (the default)
// @param onExtra (pill, rect) runs on that pill with the selection's box
//   (its last line's); the selection is cleared and the bar hidden first
// @param doc, win the page's document and window
// @return {schedule(), hide(), el}; schedule() re-reads the selection on the
//   next frame (call it on scroll)
export function createAnnotateBar({
  presets, canAnnotate, roots, isLive, onQuote, onPreset = () => {}, disabledPreset = () => null,
  offeredPreset = () => true,
  actions = () => [], running = () => false, onAction = () => {},
  dock = () => null, source: sourceOf = annotationSource, quote = quoteBlock, link = () => null, onLink = () => {},
  extra = () => null, onExtra = () => {},
  doc = globalThis.document, win = globalThis.window,
}) {
  const bar = doc.createElement("div");
  bar.id = "annotateBar";
  bar.hidden = true;
  bar.setAttribute("role", "toolbar");
  bar.setAttribute("aria-label", "Annotate");
  function button(text, cls) {
    const btn = doc.createElement("button");
    btn.type = "button";
    btn.className = cls;
    btn.textContent = text;
    return btn;
  }
  bar.appendChild(button("Annotate", "annotate-main"));
  presets.forEach((preset, i) => {
    const { label, text } = presetParts(preset);
    const btn = button(label, "annotate-preset");
    btn.dataset.index = String(i);
    btn.title = text;
    bar.appendChild(btn);
  });
  const presetButtons = [...bar.children].slice(1, presets.length + 1);
  function markPresets() {
    presetButtons.forEach((btn, i) => {
      btn.hidden = !!pendingSource && !offeredPreset(presets[i], pendingSource, pendingRange);
      const reason = disabledPreset(presets[i]);
      btn.disabled = !!reason;
      btn.title = reason || presetParts(presets[i]).text;
    });
  }
  // The plugin pills: a separator, the inline ones, then ⋯ and the list
  // it opens. Redrawn only when the session's actions change.
  const group = doc.createElement("span");
  group.className = "annotate-actions";
  group.hidden = true;
  bar.appendChild(group);
  const linkBtn = button("Copy link", "annotate-link");
  linkBtn.hidden = true;
  bar.appendChild(linkBtn);
  // The page's own last pill (+extra+), after a separator.
  const extraSep = doc.createElement("span");
  extraSep.className = "annotate-sep annotate-extra-sep";
  extraSep.setAttribute("aria-hidden", "true");
  extraSep.hidden = true;
  bar.appendChild(extraSep);
  const extraBtn = button("", "annotate-extra");
  extraBtn.hidden = true;
  bar.appendChild(extraBtn);
  doc.body.appendChild(bar);
  const touch = win.matchMedia?.("(pointer: coarse)");
  let pendingQuote = null;
  let pendingFields = null;
  let pendingSource = null;
  let pendingRange = null;
  let pendingLink = null;
  let pendingExtra = null;
  let drawn = [];
  let moreList = null;
  let pressed = false;

  function drawActions(list) {
    drawn = list;
    moreList = null;
    group.hidden = !list.length;
    if (!list.length) return group.replaceChildren();
    const sep = doc.createElement("span");
    sep.className = "annotate-sep";
    sep.setAttribute("aria-hidden", "true");
    const pill = (action, i) => {
      const btn = button(action.label, "annotate-action");
      btn.dataset.action = String(i);
      if (action.send) btn.dataset.sends = "";
      return btn;
    };
    const { inline, more } = splitInline(list);
    const nodes = [sep, ...inline.map(pill)];
    if (more.length) {
      const toggle = button("⋯", "annotate-more");
      toggle.title = "More actions";
      toggle.setAttribute("aria-label", "More actions");
      moreList = doc.createElement("div");
      moreList.className = "annotate-more-list";
      moreList.hidden = true;
      more.forEach((action, j) => moreList.appendChild(pill(action, inline.length + j)));
      nodes.push(toggle, moreList);
    }
    group.replaceChildren(...nodes);
  }

  // Each pill's state for whether a turn runs (a send pill may wait).
  function markActions() {
    const now = running();
    const all = [...group.children, ...(moreList ? moreList.children : [])];
    for (const btn of all) {
      if (btn.dataset?.action === undefined) continue;
      const action = drawn[Number(btn.dataset.action)];
      btn.disabled = !actionEnabled(action, now);
      btn.title = actionTitle(action, now);
    }
  }

  function hide() {
    pendingQuote = null;
    pendingFields = null;
    pendingSource = null;
    pendingRange = null;
    pendingLink = null;
    pendingExtra = null;
    if (moreList) moreList.hidden = true;
    bar.hidden = true;
  }

  function update() {
    if (pressed) return hide();
    const sel = win.getSelection();
    if (!canAnnotate() || !sel || sel.isCollapsed || !sel.rangeCount) return hide();
    const range = sel.getRangeAt(0);
    if (!roots().some((root) => root.contains(range.startContainer))) return hide();
    const source = sourceOf(range.startContainer);
    // A running turn's narration box shows complete sentences and its thinking
    // is appended by delta; a selection in either is refused while the step is
    // live — the quote lands once it closes (then on the full text).
    if (!source || isLive(source.root)) return hide();
    // Clip to where the selection starts: one tool row, one bubble.
    const clipped = range.cloneRange();
    if (!source.root.contains(range.endContainer)) clipped.setEnd(source.root, source.root.childNodes.length);
    const raw = clipped.toString();
    const block = quote(raw, source);
    if (!block) return hide();
    pendingQuote = block;
    pendingFields = selectionFields(raw, source);
    pendingSource = source;
    pendingRange = clipped;
    pendingLink = link(source, clipped) || null;
    linkBtn.hidden = !pendingLink;
    linkBtn.title = pendingLink?.title || "";
    drawExtra(source);
    const list = actions() || [];
    if (!sameActions(list, drawn)) drawActions(list);
    markPresets();
    markActions();
    bar.hidden = false;
    if (touch?.matches) return placeDocked();
    bar.classList?.remove("docked");
    const rects = clipped.getClientRects();
    const rect = rects.length ? rects[rects.length - 1] : clipped.getBoundingClientRect();
    // Measured at the left edge: a fixed element's shrink-to-fit width is
    // capped by what's right of it, so at the last (right) spot it would
    // measure wrapped.
    bar.style.left = "8px";
    const w = bar.offsetWidth;
    const h = bar.offsetHeight;
    const maxTop = win.innerHeight - h - 8;
    const top = Math.min(rect.bottom + 6, maxTop);
    bar.style.top = `${Math.max(top, 8)}px`;
    bar.style.left = `${annotateBarLeft(rect, w, win.innerWidth)}px`;
    // Not over a copy button (this bubble's, one inside it, the next
    // bubble's).
    const box = bar.getBoundingClientRect();
    const bubble = source.root.closest(".bubble");
    const near = [bubble, bubble?.nextElementSibling].filter(Boolean);
    for (const btn of near.flatMap((el) => [...el.querySelectorAll(".copy-btn")])) {
      const r = btn.getBoundingClientRect();
      if (r.bottom < box.top || r.top > box.bottom || r.right < box.left || r.left > box.right) continue;
      bar.style.top = `${Math.max(Math.min(r.bottom + 4, maxTop), 8)}px`;
      break;
    }
  }

  function drawExtra(source) {
    pendingExtra = extra(source) || null;
    extraSep.hidden = !pendingExtra;
    extraBtn.hidden = !pendingExtra;
    if (!pendingExtra) return;
    const docked = !!touch?.matches;
    extraBtn.textContent = docked && pendingExtra.short ? pendingExtra.short : pendingExtra.label;
    extraBtn.title = pendingExtra.title || "";
  }

  // Above the composer, across the window: away from the selection.
  function placeDocked() {
    bar.classList?.add("docked");
    bar.style.left = "8px";
    const h = bar.offsetHeight;
    const box = dock()?.getBoundingClientRect();
    const above = box && box.height ? box.top : win.innerHeight;
    bar.style.top = `${Math.max(above - h - 8, 8)}px`;
  }

  let raf = false;
  function schedule() {
    if (raf) return;
    raf = true;
    win.requestAnimationFrame(() => { raf = false; update(); });
  }
  doc.addEventListener("selectionchange", schedule);
  win.addEventListener("resize", schedule);
  // A mouse press outside the bar holds the bar back until the release (the
  // gate is in update(), so a scroll mid-drag doesn't show it either). No
  // hide() here: a click that keeps the selection (a copy button) mustn't
  // flicker it. Every way a release can go missing ends the hold.
  doc.addEventListener("pointerdown", (e) => {
    if (e.pointerType === "mouse" && e.button === 0 && !(e.target && bar.contains(e.target))) pressed = true;
  }, true);
  const release = () => {
    if (!pressed) return;
    pressed = false;
    schedule();
  };
  for (const type of ["pointerup", "pointercancel", "blur", "dragend", "contextmenu"]) win.addEventListener(type, release);
  win.addEventListener("pointermove", (e) => { if ((e.buttons & 1) === 0) release(); });
  // Keep the selection when a button is pressed.
  bar.addEventListener("mousedown", (e) => e.preventDefault());
  bar.addEventListener("click", (e) => {
    const btn = e.target.closest("button");
    if (!btn || !pendingQuote) return;
    if (btn.className === "annotate-more") {
      moreList.hidden = !moreList.hidden;
      return;
    }
    if (btn === extraBtn) {
      const pill = pendingExtra;
      const rects = pendingRange?.getClientRects?.() || [];
      const last = rects.length ? rects[rects.length - 1] : pendingRange?.getBoundingClientRect?.();
      // A selection scrolled out of sight (the bar docks then): the bar's own box.
      const box = !last || last.bottom < 0 || last.top > win.innerHeight ? bar.getBoundingClientRect() : last;
      const rect = box ? { left: box.left, top: box.top, width: box.width, height: box.height } : null;
      win.getSelection()?.removeAllRanges();
      hide();
      if (pill) onExtra(pill, rect);
      return;
    }
    if (btn === linkBtn) {
      const target = pendingLink;
      win.getSelection()?.removeAllRanges();
      hide();
      if (target) onLink(target);
      return;
    }
    if (btn.dataset.action !== undefined) {
      const action = drawn[Number(btn.dataset.action)];
      if (!action || btn.disabled) return;
      const fields = pendingFields;
      win.getSelection()?.removeAllRanges();
      hide();
      onAction(action, fields);
      return;
    }
    const preset = btn.dataset.index === undefined ? null : presets[Number(btn.dataset.index)];
    if (btn.disabled || btn.hidden || (preset && disabledPreset(preset))) return;
    const text = preset ? presetNote(pendingQuote, presetParts(preset).text) : pendingQuote;
    const fields = { ...pendingFields, source: pendingSource, range: pendingRange };
    win.getSelection()?.removeAllRanges();
    hide();
    if (preset) onPreset(preset, fields);
    onQuote(text);
  });

  return { schedule, hide, refresh: markPresets, el: bar };
}

// A preset's button label and note: a text is both.
function presetParts(preset) {
  return typeof preset === "string" ? { label: preset, text: preset } : { label: preset.label, text: preset.text };
}
