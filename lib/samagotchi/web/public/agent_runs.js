// The one owner of what agents write to each other and of the history's
// background items: delegate reports and peer answers (agent_rows.js draws
// their rows), a finished turn's steps block in a run (STEPS) and the quiet
// items (quiet_notes.js QUIET: a plugin's or chi's own line, a context note
// including one that opens a wake turn, an objectives line, a nudge). This
// module alone writes their closed state: a report's or a peer answer's `.folded` (and
// `.under-row`), their `.quiet-hidden`, a block's `.in-line`, and the state
// of their rows and lines.
//
// Three levels of the same content (docs/internals/web-frontend.md, The notes
// rows and the run line): a segment in a shared line, a row, the full text.
// - A report or a peer answer in #history, finished and keyed (answer_fold.js
//   answerKey; a live merged report has none until a reload: it stays open
//   with no row, and ends a run), gets a row; a report or a closed opening
//   of one short line (opening_words.js takesRow) none: it shows as it is
//   and ends a run, as short as its row would be. A row is: a sibling just before its
//   bubble, closed by default, opened by hand kept per session in the fold
//   store's `open` list (answer_fold.js readOpened / writeOpened, the same
//   keys and cap). A tap opens or closes it, animated unless the viewer
//   prefers no motion. A peer answer's bubble under its row is `.under-row`
//   (CSS drops its own head and summary, which the row says).
// - A run is those items and the quiet items side by side among #history's
//   children (the turn's timing line passes through it; anything else ends
//   it: a typed prompt, chi's answer, a card, a time divider). A run of
//   quiet items only gets today's notes row (a button, "▸ 3 notes · names ⚠
//   1"); a run of one report or one peer answer only, its row; anything else
//   one line of segments (a div, `.quiet-notes.agent-line`): "1 report ·
//   Claude: changes · 3 notes ⚠ 1", one segment per kind (segments). A tap on
//   a segment shows that kind's rows (or the notes, as they are) under the
//   line, one segment open at a time; a tap on a row opens its text. A
//   segment of one closed opening says its sender and first line
//   ("schedule: Read the CI log…"), as a peer's does.
// - A finished turn's steps block (done, ended completed, handed off, with a
//   call) in a run that holds a report or a peer answer is the segment "N
//   calls" (the calls turn_block.js stamped, data-calls); under the line it
//   is its own row, as today: its summary line with the working set's
//   footprint (one tap deeper than outside a line), a tap on it opens the
//   steps. A block alone or beside notes only keeps today's look; a
//   cancelled, failed or running one ends a run. An objectives line after a
//   block passes through a run, as the timing line does.
// The line's and the notes row's open state is their own (the line's
// `data-open`, the row's `open` class), never stored: a reload draws them
// closed, and a row opened by hand inside a line shows open once its segment
// is.
//
// Never a wrapper: every row and line is a sibling tied to its item by
// WeakMaps, so the bubbles stay direct children of #history where every
// walker expects them (the line has the notes row's class, the item rows
// answer_fold.js's: what passes over those passes over them); a row or line
// something was placed after goes back before its item. A folded or hidden
// item's arrival (`ts-arrive`) plays on its row or line: a hidden element
// never fires animationend, so it would slide in the first time it opens.
//
// One observer on #history settles every path that fills it (a reload's
// render, a live turn's end, the stage's hand-off); a settle that changes
// nothing writes nothing (the copy, answer-fold, Revise and objectives
// observers see class and subtree writes). A jump into a hidden item opens
// its segment (revealRun, history_reveal.js) and the item; the row follows
// the bubble's class.
//
// A module of its own: static JS is cached at unversioned URLs, and a new
// export on an old module would blank the page. It imports only names
// answer_fold.js and quiet_notes.js exported in the last release, and
// opening_words.js.
import { animateHeight, canAnimate } from "./details_motion.js";
import { answerKey, keepRowInView, readOpened, writeOpened } from "./answer_fold.js";
import { HIDDEN_CLASS, PASS, QUIET, ROW_CLASS as NOTES_CLASS, rowLabel, rowTemplate } from "./quiet_notes.js";
import { html, nothing, render } from "./vendor/lit-html.js";
import { verdictWord } from "./peer_exchange.js";
import { AGENT_ITEMS, PEERS, REPORTS, drawAgentRow, drawNoteRow, isPeer, makeAgentRow, makeNoteRow, peerName, peerVerdict } from "./agent_rows.js";
import { bubbleCopyText } from "./copy.js";
import { isDelegateReport, openingLine, takesRow } from "./opening_words.js";

// The row class every report and peer answer row carries beside
// answer_fold.js's own `.answer-fold` (whose walkers pass over it); a row
// under a line also has IN_LINE.
export const AGENT_ROW = "agent-row";
export const LINE_CLASS = "agent-line";
const IN_LINE = "in-line";
const NOTES = `.${NOTES_CLASS}`;
const ARRIVE = "ts-arrive";
const UNDER_ROW = "under-row";
// Not done yet: still streaming.
const UNFINISHED = ".streaming";
// The classes this module writes on the items: a change to only these is
// its own (no settle); `folded` alone is a jump's open (the row follows).
const OWN = new Set([HIDDEN_CLASS, UNDER_ROW, ARRIVE, IN_LINE]);
// A finished turn's steps block that ended completed (turn_block.js): a
// cancelled or failed one stays out of every line, and so does a running
// one. A turn opened in the history mid-turn (stage_asking.js openTurn marks
// its block data-opened-turn, stage_handoff.js clears it) ends before its
// hand-off: it joins at the hand-off, not at its end.
const STEPS = '.turn-work.done[data-end="completed"]:not([data-opened-turn])';
// Its tool calls, as turn_block.js stamps them at the turn's end (a block
// without a count stays out of the line).
const callsOf = (el) => Number(el.dataset.calls) || 0;
// revise_stack.js HIDDEN_CLASS: an item of a superseded version, folded.
const STACKED = "stack-hidden";
// Passed over by a run, never ending one, and left on view: the turn's
// timing line (quiet_notes.js PASS) and an objectives line after a block
// (objectives_moves.js), so a turn draws the same with or without a move.
const PASS_BY = `${PASS}, .obj-moves, .obj-nomove`;

// A report or a peer answer that takes part: finished and keyed; a report
// or a closed opening only when it is more than one short line (a peer
// answer's row carries its verdict, so it always takes part).
const agentItem = (el) => el.matches(AGENT_ITEMS) && !el.matches(UNFINISHED) && !!answerKey(el) &&
  (el.matches(PEERS) || takesRow(bubbleCopyText(el)));
// Ours: an agent row or a line / notes row (they never take part).
const ownRow = (el) => el.matches(`.${AGENT_ROW}, ${NOTES}`);

const plural = (n, word) => `${n} ${word}${n === 1 ? "" : "s"}`;

// The kinds of item a run holds, in the line's order (the owner: the order
// is free; the rank that truncates first at a narrow width is CSS's, by each
// segment's `seg-<kind>` class). Per kind: +selector+, the elements it is
// (the reveal for a jump and the observer's text watch match the union);
// +takes(el)+, whether one of those takes part now; +key(el)+, its segment
// ("report", "peer:<name>", "calls", "notes"); +label(items)+, its
// segment's words {label, warn}; +row+, what stands for an item under its
// line: "agent" (a row of its own before it, agent_rows.js, which it keeps
// outside a line too), "note" (a compact row inside a line only) or "self"
// (the item is its own row: a steps block's summary line, footprint and
// all, as today). A "self" item takes part only in a run that holds an
// "agent" one (a report or a peer answer; owner decision (b)): beside notes
// only, or alone, a block stays as it is (agentRuns).
const KINDS = [
  { kind: "report", selector: REPORTS, takes: agentItem, key: () => "report", row: "agent", label: reportSegment },
  { kind: "peer", selector: PEERS, takes: agentItem, key: (el) => `peer:${peerName(el)}`, row: "agent", label: peerSegment },
  { kind: "calls", selector: STEPS, takes: (el) => callsOf(el) > 0, key: () => "calls", row: "self", label: callsSegment },
  { kind: "notes", selector: QUIET, takes: () => true, key: () => "notes", row: "note",
    label: (items) => ({ label: plural(items.length, "note"), warn: rowLabel(items).warn }) },
];
// Every kind's elements: an item, or what holds one.
const ITEMS = KINDS.map((k) => k.selector).join(", ");
// +el+'s kind (by its selector), or undefined.
const kindOf = (el) => KINDS.find((k) => el.matches(k.selector));
// +el+'s kind when it takes part in a run now, else undefined.
const takingKind = (el) => {
  const kind = kindOf(el);
  return kind?.takes(el) ? kind : undefined;
};

// The calls segment: "N calls", the calls of its blocks on view (one a
// folded Revise version hides doesn't count, unless all are hidden).
function callsSegment(items) {
  const shown = items.filter((el) => !el.classList.contains(STACKED));
  return { label: plural((shown.length ? shown : items).reduce((n, el) => n + callsOf(el), 0), "call"), warn: 0 };
}

// The reports' segment: one closed opening says its sender and first line,
// "<origin label>: <first line>" (its origin label alone without one; CSS
// cuts it, `seg-said` giving way first); else "N reports" when all are
// delegate reports, "N messages" when any is an opening.
function reportSegment(items) {
  const [first] = items;
  if (items.length === 1 && !isDelegateReport(first)) {
    const sender = first.querySelector(":scope > .origin-label")?.textContent.replace(/\s+/g, " ").trim() || "agent";
    const line = openingLine(bubbleCopyText(first));
    return { label: line ? `${sender}: ${line}` : sender, warn: 0, said: true };
  }
  return { label: plural(items.length, items.every(isDelegateReport) ? "report" : "message"), warn: 0 };
}

// A peer's segment: "<name>: <verdict>" ("<name> answered" without one,
// "<name> ×N" for several).
function peerSegment(items) {
  const name = peerName(items[0]);
  const verdict = items.length === 1 ? verdictWord(peerVerdict(items[0])) : "";
  return { label: items.length > 1 ? `${name} ×${items.length}` : verdict ? `${name}: ${verdict}` : `${name} answered`, warn: 0 };
}

// The runs over +children+ (#history's, in order): [[item, …]]. +ownRow+
// tells this module's own rows (passed over). A run without a report or a
// peer answer is cut at its steps blocks, which leave it (they stay as they
// are). Pure but for the items' DOM.
export function agentRuns(children, { isOwn = ownRow } = {}) {
  const runs = [];
  let run = null;
  for (const el of children) {
    if (el.nodeType !== 1 || isOwn(el) || el.matches(PASS_BY)) continue;
    if (!takingKind(el)) {
      run = null;
      continue;
    }
    if (!run) runs.push((run = []));
    run.push(el);
  }
  return runs.flatMap((items) => {
    if (items.some((el) => kindOf(el).row === "agent")) return [items];
    const cut = [[]];
    for (const el of items) {
      if (kindOf(el).row === "self") cut.push([]);
      else cut.at(-1).push(el);
    }
    return cut.filter((part) => part.length);
  });
}

// An item's segment: "report", "peer:<name>" (one per peer, by the name its
// segment says), "calls", "notes".
export function segmentKey(el) {
  return (kindOf(el) || KINDS.at(-1)).key(el);
}

// A run's segments, in the mock-up's order (KINDS': reports, then each peer
// as it first comes, then the calls, then the notes): [{key, kind, items,
// label, warn, said?}]. A report segment "N reports" ("N messages" with an
// opening, one opening's "<sender>: <first line>", said); a peer's "<name>: <verdict>"
// ("<name> answered" without one, "<name> ×N" for several); the calls' "N
// calls"; the notes' "N notes" with its warn count (the `warn` class,
// rowLabel's).
export function segments(items) {
  const by = new Map();
  for (const el of items) {
    const kind = kindOf(el) || KINDS.at(-1);
    const key = kind.key(el);
    if (!by.has(key)) by.set(key, { key, kind: kind.kind, items: [], of: kind });
    by.get(key).items.push(el);
  }
  const rank = (seg) => KINDS.indexOf(seg.of);
  return [...by.values()].sort((a, b) => rank(a) - rank(b)).map(({ of, ...seg }) => ({ ...seg, ...of.label(seg.items) }));
}

// The line's segments as buttons (lit keeps them, so the focus stays on a
// redraw). +open+: the open segment's key, or null.
export function lineTemplate(segs, open) {
  return segs.map((s) => html`<button type="button" class=${`qn-seg seg-${s.kind}${s.said ? " seg-said" : ""}`} data-seg=${s.key}
    aria-expanded=${open === s.key ? "true" : "false"}>${s.label}${s.warn > 0 ? html`<span class="qn-warn">⚠ ${s.warn}</span>` : nothing}</button>`);
}

// Moves a folded or hidden item's arrival onto +row+.
function arriveOn(row, el) {
  if (!el?.classList.contains(ARRIVE)) return;
  el.classList.remove(ARRIVE);
  row.classList.add(ARRIVE);
  row.addEventListener("animationend", () => row.classList.remove(ARRIVE), { once: true });
}

// Each item in a line, its line; each line, how to open the segment of an
// item of it (and the item, a note). Module-wide, so revealRun needs no installed instance.
const lineOfItem = new WeakMap();
const openSegment = new WeakMap();

// +el+ (or the item that holds it, or the item an agent row stands for)
// hidden behind a closed line: that line's segment for it opens. True when
// it did. A jump goes through history_reveal.js revealInHistory, which calls
// this before quiet_notes.js revealQuiet (a notes row's).
export function revealRun(el) {
  if (!el?.closest) return false;
  // The outermost item that a line holds (a notice inside a steps block:
  // the block).
  let item = null;
  for (let at = el.closest(ITEMS); at; at = at.parentElement?.closest(ITEMS)) if (lineOfItem.has(at)) item = at;
  if (!item && el.classList?.contains(AGENT_ROW)) item = el.nextElementSibling;
  const line = item && lineOfItem.get(item);
  if (!line?.isConnected || !item.classList.contains(HIDDEN_CLASS)) return false;
  openSegment.get(line)?.(item);
  return true;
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
  // Each run's first item's notes row or line, and each one's first item.
  const headOf = new WeakMap();
  const firstOf = new WeakMap();
  // The words a notes row or a line was last drawn with.
  const drawn = new WeakMap();
  // Inside a line, each note's compact row and each row's note; the notes
  // opened under their rows (never stored).
  const noteRowOf = new WeakMap();
  const noteOf = new WeakMap();
  const openNotes = new WeakSet();
  // How each item row was last drawn ("<folded>|<in line>"), and the items
  // whose text changed since (the observer's): a settle redraws only those.
  const rowDrawn = new WeakMap();
  const dirty = new Set();

  const setClass = (el, name, on) => {
    if (el.classList.contains(name) !== on) el.classList.toggle(name, on);
  };
  // +el+ shown or hidden by its run; a hidden one loses its arrival.
  function setShown(el, on, shown) {
    shown.add(el);
    setClass(el, HIDDEN_CLASS, !on);
    if (!on && el.classList.contains(ARRIVE)) el.classList.remove(ARRIVE);
  }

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
    return row;
  }

  // Draws an item's row when its state or its text changed since it was.
  function drawRowOf(bubble, inLine) {
    const row = rowOf.get(bubble);
    const sig = `${bubble.classList.contains("folded")}|${inLine}`;
    if (rowDrawn.get(row) === sig && !dirty.has(bubble)) return;
    drawAgentRow(row, bubble, { inLine });
    rowDrawn.set(row, sig);
  }

  // A note's compact row inside a line, just before it.
  function ensureNoteRow(el) {
    let row = noteRowOf.get(el);
    if (!row) {
      row = makeNoteRow(doc);
      row.classList.add(AGENT_ROW, IN_LINE);
      noteRowOf.set(el, row);
      noteOf.set(row, el);
    }
    if (el.previousElementSibling !== row) historyEl.insertBefore(row, el);
    const sig = String(openNotes.has(el));
    if (rowDrawn.get(row) !== sig || dirty.has(el)) {
      drawNoteRow(row, el, openNotes.has(el));
      rowDrawn.set(row, sig);
    }
    return row;
  }

  // ---- A run's head: a notes row (button) or a line (div) ----

  // The head that stands before +first+ (its row when it has one).
  const before = (first) => rowOf.get(first) || noteRowOf.get(first) || first;

  function makeHead(first, items, line) {
    const head = doc.createElement(line ? "div" : "button");
    if (line) {
      head.className = `${NOTES_CLASS} ${LINE_CLASS}`;
      head.setAttribute("role", "group");
      head.setAttribute("aria-label", "agent run");
      openSegment.set(head, (item) => {
        head.dataset.open = segmentKey(item);
        if (kindOf(item)?.row === "note") openNotes.add(item);
        settle();
      });
    } else {
      head.type = "button";
      head.className = NOTES_CLASS;
      head.setAttribute("aria-expanded", "false");
    }
    // The run's arrival plays on its head (its items are hidden).
    for (const el of items) {
      arriveOn(head, el);
      arriveOn(head, rowOf.get(el));
    }
    return head;
  }

  // A head already in the run's span (between its items, or just before its
  // first) that no other run took: the run's first item changed.
  function headInSpan(items, taken) {
    const last = items[items.length - 1];
    const prev = before(items[0]).previousElementSibling;
    if (prev?.matches(NOTES) && firstOf.has(prev) && !taken.has(prev)) return prev;
    for (let el = before(items[0]); el && el !== last; el = el.nextElementSibling) {
      if (el.matches(NOTES) && firstOf.has(el) && !taken.has(el)) return el;
    }
    return null;
  }

  // The run's head, of the kind it needs now: a notes row that becomes a line
  // (a report joined) gives its open state and its focus to the notes
  // segment, and back.
  function ensureHead(items, line, taken) {
    const first = items[0];
    let head = headOf.get(first);
    if (!head || head.parentElement !== historyEl || taken.has(head)) head = headInSpan(items, taken);
    if (head && head.classList.contains(LINE_CLASS) !== line) {
      const old = head;
      const focused = old.contains(doc.activeElement);
      const notesOpen = line ? old.classList.contains("open") : old.dataset.open === "notes";
      head = makeHead(first, items, line);
      if (notesOpen && line) head.dataset.open = "notes";
      else if (notesOpen) head.classList.add("open");
      old.replaceWith(head);
      if (focused) queueMicrotask(() => (head.querySelector('[data-seg="notes"]') || head).focus?.());
    }
    if (!head) head = makeHead(first, items, line);
    if (firstOf.get(head) !== first) {
      firstOf.set(head, first);
      headOf.set(first, head);
    }
    if (before(first).previousElementSibling !== head) historyEl.insertBefore(head, before(first));
    taken.add(head);
    return head;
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
    setClass(row, "warn", label.warn > 0);
    for (const item of items) setShown(item, open, shown);
  }

  function drawLine(line, items, shown, live, inLine) {
    const segs = segments(items);
    const open = segs.some((s) => s.key === line.dataset.open) ? line.dataset.open : null;
    if (!open && "open" in line.dataset) delete line.dataset.open;
    const words = JSON.stringify([segs.map((s) => [s.key, s.label, s.warn, !!s.said]), open]);
    if (drawn.get(line) !== words) {
      render(lineTemplate(segs, open), line);
      drawn.set(line, words);
    }
    setClass(line, "warn", segs.some((s) => s.warn > 0));
    for (const seg of segs) {
      const on = seg.key === open;
      for (const el of seg.items) {
        lineOfItem.set(el, line);
        const row = rowOf.get(el);
        if (kindOf(el).row === "self") {
          // Its own row: shown under the line with its segment.
          setClass(el, IN_LINE, true);
          inLine.add(el);
          setShown(el, on, shown);
        } else if (kindOf(el).row === "agent") {
          setClass(row, IN_LINE, true);
          drawRowOf(el, true);
          setShown(row, on, shown);
          setShown(el, on, shown);
        } else {
          // A note: its compact row; the note itself once its row is open.
          const noteRow = ensureNoteRow(el);
          live.add(noteRow);
          setShown(noteRow, on, shown);
          setShown(el, on && openNotes.has(el), shown);
        }
      }
    }
  }

  // The Revise stub nearest before +el+ (the version it folds), or null.
  function stubBefore(el) {
    for (let at = el.previousElementSibling; at; at = at.previousElementSibling) if (at.matches(".stack-stub")) return at;
    return null;
  }

  function settle() {
    let opened = null;
    const stored = () => (opened ??= readOpened(sessionId()));
    const live = new Set();
    for (const el of [...historyEl.children]) if (takingKind(el)?.row === "agent") live.add(ensureRow(el, stored));
    const taken = new Set();
    const shown = new Set();
    // The items that are their own row under a line this time (steps blocks).
    const inLine = new Set();
    for (const items of agentRuns(historyEl.children)) {
      const agents = items.filter((el) => rowOf.has(el));
      if (items.length === 1 && agents.length === 1) {
        // One report or one peer answer: its own row, no line.
        const [el] = items;
        lineOfItem.delete(el);
        setClass(rowOf.get(el), IN_LINE, false);
        drawRowOf(el, false);
        setShown(rowOf.get(el), true, shown);
        setShown(el, true, shown);
        continue;
      }
      const line = items.some((el) => kindOf(el).row !== "note");
      const head = ensureHead(items, line, taken);
      if (line) drawLine(head, items, shown, live, inLine);
      else {
        for (const el of items) lineOfItem.delete(el);
        drawNotesRow(head, items, shown);
      }
      // A run inside a superseded Revise version that is folded to its stub
      // (revise_stack.js hides every item): its head goes with them; a
      // segment that had the focus gives it to the stub.
      const stacked = items.every((el) => el.classList.contains(STACKED));
      if (stacked && !head.classList.contains(HIDDEN_CLASS) && head.contains(doc.activeElement)) stubBefore(head)?.focus();
      setShown(head, !stacked, shown);
    }
    for (const head of historyEl.querySelectorAll(`:scope > ${NOTES}`)) if (!taken.has(head)) head.remove();
    // An item that was its own row under a line and is in none now.
    for (const el of historyEl.querySelectorAll(`:scope > .${IN_LINE}:not(.${AGENT_ROW})`)) {
      if (inLine.has(el)) continue;
      el.classList.remove(IN_LINE);
      lineOfItem.delete(el);
    }
    // Rows whose item left (a re-render, a replaced bubble) or left its line
    // (a note's) go; a bubble still here that no longer takes part shows as
    // it is.
    for (const row of historyEl.querySelectorAll(`:scope > .${AGENT_ROW}`)) {
      if (live.has(row)) continue;
      row.remove();
      if (noteOf.has(row)) {
        noteRowOf.delete(noteOf.get(row));
        noteOf.delete(row);
        continue;
      }
      const bubble = bubbleOf.get(row);
      if (bubble?.parentElement !== historyEl) continue;
      bubble.classList.remove("folded", UNDER_ROW);
      rowOf.delete(bubble);
    }
    dirty.clear();
    // An item no run holds any more (it changed kind): shown again.
    for (const el of historyEl.querySelectorAll(`:scope > .${HIDDEN_CLASS}`)) if (!shown.has(el)) el.classList.remove(HIDDEN_CLASS);
  }

  // Ours: a row or head this module made (its own inserts never settle again).
  const ours = (n) => n.nodeType !== 1 || bubbleOf.has(n) || noteOf.has(n) || firstOf.has(n);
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
          // Inside an item (its text drawn later): its row's words follow; a
          // report's text may now take a row it didn't (takesRow).
          const item = r.target.closest?.(ITEMS);
          if (item && (rowOf.has(item) || noteRowOf.has(item))) redraw.add(item);
          else if (item?.parentElement === historyEl && item.matches(REPORTS)) again = true;
        }
        continue;
      }
      const el = r.target;
      if (el.parentElement !== historyEl || ours(el)) continue;
      if (r.attributeName !== "class") again = true;
      else if (classChanged(r)) again = true;
      else if (rowOf.has(el)) redraw.add(el);
    }
    for (const el of redraw) dirty.add(el);
    if (again || redraw.size) settle();
  }).observe(historyEl, {
    childList: true, subtree: true, attributes: true, attributeOldValue: true, attributeFilter: ["class", "data-turn-id", "data-line-key", "data-opened-turn"],
  });
  settle();

  historyEl.addEventListener("click", (e) => {
    const seg = e.target.closest?.("[data-seg]");
    const line = seg?.parentElement;
    if (seg && line?.parentElement === historyEl && firstOf.has(line)) {
      e.preventDefault();
      if (line.dataset.open === seg.dataset.seg) delete line.dataset.open;
      else line.dataset.open = seg.dataset.seg;
      settle();
      // A row that held the focus went hidden with its segment: the focus
      // goes to the segment tapped.
      if (doc.activeElement?.closest?.(`.${HIDDEN_CLASS}`)) seg.focus();
      return;
    }
    const noteRow = e.target.closest?.(".note-row");
    if (noteRow && noteOf.has(noteRow)) {
      e.preventDefault();
      const note = noteOf.get(noteRow);
      if (openNotes.has(note)) openNotes.delete(note);
      else openNotes.add(note);
      settle();
      return;
    }
    const notes = e.target.closest?.(NOTES);
    if (notes && notes.parentElement === historyEl && firstOf.has(notes)) {
      if (notes.classList.contains(LINE_CLASS)) return;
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
      drawRowOf(bubble, row.classList.contains(IN_LINE));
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
