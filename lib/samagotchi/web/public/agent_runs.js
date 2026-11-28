// The one owner of what agents write to each other and of the history's
// background items: delegate reports and peer answers (agent_rows.js draws
// their rows) and the quiet items (quiet_notes.js QUIET: a plugin's or
// chi's own line, a context note that starts nothing, an objectives line, a
// nudge). Only this module writes their closed state: a report's or a peer
// answer's `.folded` (and `.under-row`), a quiet item's `.quiet-hidden`, and
// their rows' state.
//
// - A report or a peer answer in #history, finished and keyed (answer_fold.js
//   answerKey; a live merged report has none until a reload: it stays open
//   with no row), gets a row: a sibling just before its bubble, closed by
//   default, opened by hand kept per session in the fold store's `open`
//   list (answer_fold.js readOpened / writeOpened, the same keys and cap).
//   A tap opens or closes it, animated unless the viewer prefers no motion.
//   A peer answer's bubble under its row is `.under-row` (CSS drops its own
//   head and summary, which the row says).
// - A stretch of quiet items side by side among #history's children (the
//   turn's timing line passes through it, anything else ends it) gets one
//   notes row before its first item: "▸ 3 notes · names ⚠ 1", closed; its
//   items are `.quiet-hidden`. Its open state is the row's `open` class,
//   never stored.
//
// Never a wrapper: every row is a sibling tied to its item by WeakMaps, so
// the bubbles stay direct children of #history where every walker expects
// them; a row something was placed after goes back before its item. A
// folded bubble's arrival (`ts-arrive`) plays on its row: a hidden element
// never fires animationend, so it would slide in the first time it opens.
//
// One observer on #history settles every path that fills it (a reload's
// render, a live turn's end, the stage's hand-off); a settle that changes
// nothing writes nothing (the copy, answer-fold, Revise and objectives
// observers see class and subtree writes). A jump into a closed item opens
// it through history_reveal.js; the row follows the bubble's class.
//
// A module of its own: static JS is cached at unversioned URLs, and a new
// export on an old module would blank the page. It imports only names
// answer_fold.js and quiet_notes.js exported in the last release.
import { animateHeight, canAnimate } from "./details_motion.js";
import { answerKey, keepRowInView, readOpened, writeOpened } from "./answer_fold.js";
import { HIDDEN_CLASS, PASS, QUIET, ROW_CLASS as NOTES_CLASS, rowLabel, rowTemplate } from "./quiet_notes.js";
import { render } from "./vendor/lit-html.js";
import { AGENT_ITEMS, drawAgentRow, isPeer, makeAgentRow } from "./agent_rows.js";

// The row class every report and peer answer row carries beside
// answer_fold.js's own `.answer-fold` (whose walkers pass over it).
export const AGENT_ROW = "agent-row";
const NOTES = `.${NOTES_CLASS}`;
const ARRIVE = "ts-arrive";
const UNDER_ROW = "under-row";
// Not done yet: still streaming.
const UNFINISHED = ".streaming";
// The classes this module writes on the items: a change to only these is
// its own (no settle); `folded` alone is a jump's open (the row follows).
const OWN = new Set([HIDDEN_CLASS, UNDER_ROW, ARRIVE]);

// A report or a peer answer that takes part: finished and keyed.
const agentItem = (el) => el.matches(AGENT_ITEMS) && !el.matches(UNFINISHED) && !!answerKey(el);

// The notes stretches over +children+ (in order): [{ items }]. A report's or
// a peer answer's row and bubble end one, as anything else does. Pure.
export function notesRuns(children) {
  const runs = [];
  let run = null;
  for (const el of children) {
    if (el.nodeType !== 1 || el.matches(NOTES) || el.matches(PASS)) continue;
    if (!el.matches(QUIET)) {
      run = null;
      continue;
    }
    if (!run) runs.push((run = { items: [] }));
    run.items.push(el);
  }
  return runs;
}

// Moves a folded bubble's arrival onto +row+.
function arriveOn(row, el) {
  if (!el.classList.contains(ARRIVE)) return;
  el.classList.remove(ARRIVE);
  row.classList.add(ARRIVE);
  row.addEventListener("animationend", () => row.classList.remove(ARRIVE), { once: true });
}

// @param historyEl the history (#history), also its scroller
// @param sessionId () => the open session's id
// @param projectRoot () => the open session's project root, or null
// @param motion (bubble) => whether an open or close animates (canAnimate)
// @return {settle()} (the observer runs it; specs call it)
export function installAgentRuns({ historyEl, sessionId = () => null, projectRoot = () => null, motion = canAnimate }) {
  const doc = historyEl.ownerDocument;
  // Each item's row, and each row's item.
  const rowOf = new WeakMap();
  const bubbleOf = new WeakMap();
  // Each notes stretch's first item's row, and each row's first item.
  const notesOf = new WeakMap();
  const firstOf = new WeakMap();
  // The words a notes row was last drawn with.
  const drawn = new WeakMap();

  // ---- A report's or a peer answer's row ----

  function ensureRow(bubble, stored) {
    let row = rowOf.get(bubble);
    if (!row) {
      row = makeAgentRow(doc, bubble);
      row.classList.add(AGENT_ROW);
      rowOf.set(bubble, row);
      bubbleOf.set(row, bubble);
      // The stored choice, once: after that the bubble's class is the state
      // (a jump that opens it, history_reveal.js, isn't saved).
      const folded = !stored().includes(answerKey(bubble));
      if (folded) bubble.classList.add("folded");
      if (isPeer(bubble)) bubble.classList.add(UNDER_ROW);
      if (folded) arriveOn(row, bubble);
    }
    if (bubble.previousElementSibling !== row) historyEl.insertBefore(row, bubble);
    drawAgentRow(row, bubble);
    return row;
  }

  // ---- A notes row ----

  function makeNotesRow(first) {
    const row = doc.createElement("button");
    row.type = "button";
    row.className = NOTES_CLASS;
    row.setAttribute("aria-expanded", "false");
    arriveOn(row, first);
    return row;
  }

  // A notes row already in the stretch's span (between its items, or just
  // before its first) that no other stretch took: its first item changed.
  function rowInSpan(items, taken) {
    const last = items[items.length - 1];
    const before = items[0].previousElementSibling;
    if (before?.matches(NOTES) && firstOf.has(before) && !taken.has(before)) return before;
    for (let el = items[0]; el && el !== last; el = el.nextElementSibling) {
      if (el.matches(NOTES) && firstOf.has(el) && !taken.has(el)) return el;
    }
    return null;
  }

  function drawNotesRow(row, items, shown) {
    const label = rowLabel(items);
    const words = JSON.stringify(label);
    if (drawn.get(row) !== words) {
      render(rowTemplate(label), row);
      drawn.set(row, words);
    }
    const open = row.classList.contains("open");
    const expanded = open ? "true" : "false";
    if (row.getAttribute("aria-expanded") !== expanded) row.setAttribute("aria-expanded", expanded);
    if (row.classList.contains("warn") !== label.warn > 0) row.classList.toggle("warn", label.warn > 0);
    for (const item of items) {
      shown.add(item);
      if (item.classList.contains(HIDDEN_CLASS) === !open) continue;
      item.classList.toggle(HIDDEN_CLASS, !open);
      if (!open && item.classList.contains(ARRIVE)) item.classList.remove(ARRIVE);
    }
  }

  function settle() {
    let opened = null;
    const stored = () => (opened ??= readOpened(sessionId()));
    const live = new Set();
    for (const el of [...historyEl.children]) if (agentItem(el)) live.add(ensureRow(el, stored));
    // Rows whose bubble left (a re-render, a replaced bubble) go with it; a
    // bubble still here that no longer takes part shows as it is.
    for (const row of historyEl.querySelectorAll(`:scope > .${AGENT_ROW}`)) {
      if (live.has(row)) continue;
      const bubble = bubbleOf.get(row);
      row.remove();
      if (bubble?.parentElement !== historyEl) continue;
      bubble.classList.remove("folded", UNDER_ROW);
      rowOf.delete(bubble);
    }

    const taken = new Set();
    const shown = new Set();
    for (const { items } of notesRuns(historyEl.children)) {
      const first = items[0];
      let row = notesOf.get(first);
      if (!row || row.parentElement !== historyEl || taken.has(row)) row = rowInSpan(items, taken);
      if (!row) row = makeNotesRow(first);
      if (firstOf.get(row) !== first) {
        firstOf.set(row, first);
        notesOf.set(first, row);
      }
      if (first.previousElementSibling !== row) historyEl.insertBefore(row, first);
      taken.add(row);
      drawNotesRow(row, items, shown);
    }
    for (const row of historyEl.querySelectorAll(`:scope > ${NOTES}`)) if (!taken.has(row)) row.remove();
    // An item no stretch holds any more (it changed kind): shown again.
    for (const el of historyEl.querySelectorAll(`:scope > .${HIDDEN_CLASS}`)) if (!shown.has(el)) el.classList.remove(HIDDEN_CLASS);
  }

  // Ours: a row this module made (its own inserts never settle again).
  const ours = (n) => n.nodeType !== 1 || bubbleOf.has(n) || firstOf.has(n);
  // A class change on one of #history's children that isn't only ours: it
  // may change what the child is (a note opens a turn now, a report
  // finished streaming).
  function classChanged(record) {
    const now = new Set(record.target.classList);
    const was = new Set(String(record.oldValue ?? "").split(/\s+/).filter(Boolean));
    const diff = [...now].filter((c) => !was.has(c)).concat([...was].filter((c) => !now.has(c)));
    return diff.some((c) => !OWN.has(c) && c !== "folded");
  }

  new MutationObserver((records) => {
    let again = false;
    const redraw = new Set();
    for (const r of records) {
      if (r.type === "childList") {
        if (r.target === historyEl) {
          if ([...r.addedNodes, ...r.removedNodes].some((n) => !ours(n))) again = true;
        } else {
          // Inside an item (its text drawn later): its row's words follow.
          const item = r.target.closest?.(AGENT_ITEMS);
          if (item && rowOf.has(item)) redraw.add(item);
        }
        continue;
      }
      const el = r.target;
      if (el.parentElement !== historyEl || ours(el)) continue;
      if (r.attributeName !== "class") again = true;
      else if (classChanged(r)) again = true;
      else if (rowOf.has(el)) redraw.add(el);
    }
    if (again) settle();
    else for (const el of redraw) if (el.parentElement === historyEl) drawAgentRow(rowOf.get(el), el);
  }).observe(historyEl, {
    childList: true, subtree: true, attributes: true, attributeOldValue: true, attributeFilter: ["class", "data-turn-id", "data-line-key"],
  });
  settle();

  historyEl.addEventListener("click", (e) => {
    const notes = e.target.closest?.(NOTES);
    if (notes && notes.parentElement === historyEl && firstOf.has(notes)) {
      e.preventDefault();
      notes.classList.toggle("open", !notes.classList.contains("open"));
      settle();
      return;
    }
    const row = e.target.closest?.(`.${AGENT_ROW}`);
    const bubble = row && bubbleOf.get(row);
    if (!bubble) return;
    e.preventDefault();
    const folded = !bubble.classList.contains("folded");
    const flip = () => keepRowInView(historyEl, row, () => {
      bubble.classList.toggle("folded", folded);
      drawAgentRow(row, bubble);
    });
    if (!motion(bubble)) flip();
    else if (folded) animateHeight(bubble, bubble.offsetHeight, 0, { fade: true }).then(flip);
    else {
      flip();
      animateHeight(bubble, 0, bubble.offsetHeight, { fade: true });
    }
    writeOpened(sessionId(), answerKey(bubble), !folded, { root: projectRoot() });
  });

  return { settle };
}
