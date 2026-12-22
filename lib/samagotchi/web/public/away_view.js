// "While you were away" on the page (#away): the list, the one line it folds
// to, and "all seen" (docs/internals/web-frontend.md, While you were away).
// What is in it is chi web's; here is only how much of it this page shows:
//
// - It starts as one line when a session was opened from it already, when
//   the owner typed, sent or opened something here since they came back,
//   when they had scrolled up, or without room for three rows. Working folds
//   it, a tap on the line opens it whatever the reason was.
// - Drawn between presses only (press_guard.js), and with the conversation's
//   text held in place (hold_screen.js). It never takes the focus.
// - Once the list is fixed the rows on screen only leave; what else chi web
//   has is counted, and there at the next unfolding.

import { html, nothing, render } from "./vendor/lit-html.js";
import { repeat } from "./vendor/directives/repeat.js";
import {
  FINISHED_SHOWN, ageWord, groupsOf, lineParts, rowAge, rowLines, sameBreak, settled, sinceText, startsFolded, waitsCount, without,
} from "./away_model.js";
import { holdScreen } from "./hold_screen.js";

export const LABEL = "While you were away";
// The head and three rows, on a desktop and on a phone (away.css).
const THREE_ROWS_PX = { desktop: 160, phone: 204 };
// A session's last row left by an answer or a line here: the owner is at
// this page if they touched it this recently.
const HERE_MS = 60_000;
// Under this even a list opened by hand is the line (a phone's keyboard).
const LEAST_PX = 80;
// Rows open nothing for this long after "+N more" brought some under the
// finger: the second tap of a double one was not for them.
const NEW_ROWS_MS = 350;

// @param el #away
// @param historyEl the conversation's scrolling box (held in place)
// @param press press_guard.js's
// @param asks away_asks.js's ({open, close})
// @param place () => {free, most, line} or null (away_place.js)
// @param narrow () => boolean: a phone's width
// @param selected () => the open session's id or null
// @param atEnd () => the reader is at the conversation's end
// @param draft (id) => {text, here}: this browser's unsent text of a session
// @param project (row) => the folder's name of a session this page doesn't
//   have (its scope is another project), else null
// @param go (row, here) => void: open the row's session (here: it is open)
// @param leave (row) => void: open a session this page doesn't have
// @param toBox () => void: the focus to the message box
// @param touchedAgo () => ms since the owner touched the page, or null
// @return {take(list, {look, own}), worked(), opened(id, {touch}), redraw(), has(id)}
//   has(): a row of that session is listed; without an id: there is a list
export function createAwayView({ el, historyEl, press, asks, place, narrow = () => false, selected, atEnd, draft, project, go, leave,
  toBox = () => {}, touchedAgo, now = () => Date.now() }) {
  let list = null;
  // The break the list is about: when it began (ms), whether it ever held
  // something to go through. Kept when the list goes: chi web's file may
  // only have been busy, and the list comes back as it was.
  let since = null;
  let counted = false;
  // null: not decided yet (the place isn't on the screen).
  let folded = null;
  let byHand = false;
  // The list was on screen since it unfolded. One that then loses its room
  // is the line until the room is back; one that came without it stays that.
  let listed = false;
  let seen = false;
  // The rows on screen, and the finished ones behind "+N more".
  let rows = [];
  let behind = new Set();
  let workedAt = null;
  let moreAt = -Infinity;
  // The sessions whose unsent text this browser had.
  const hadDraft = new Set();

  // Every row chi web has, the finished ones over FINISHED_SHOWN behind "+N more".
  function allRows() {
    rows = list.rows;
    behind = new Set(rows.filter((row) => row.group === "finished").slice(FINISHED_SHOWN).map((row) => row.id));
  }

  function draftOf(id) {
    const own = draft(id);
    if (own.here) hadDraft.add(id);
    return { ...own, gone: !own.here && hadDraft.has(id) };
  }

  const line = ({ who, text }) => html`${who ? html`<span class="who">${who}</span> ` : nothing}<bdi>${text}</bdi>`;
  function rowTemplate(row) {
    const [first, second] = rowLines(row, draftOf(row.id));
    const elsewhere = project(row);
    const name = row.parent || row.name;
    const words = [first, second].filter(Boolean).map((l) => [l.who, l.text].filter(Boolean).join(" "));
    return html`<button type="button" class="aw-row" data-id=${row.id} title=${[row.parent ? `${name} \u203a ${row.name}` : name, ...words].join("\n")}
      @click=${() => tap(row)}><span class="nm"><bdi>${name}</bdi></span><span class="tx">${elsewhere ? html`<span class="who"><bdi>${elsewhere}</bdi> \u00b7</span> ` : nothing}${line(first)}</span><span
      class="age">${ageWord(rowAge(row), now())}</span>${second ? html`<span class="l2">${line(second)}</span>` : nothing}</button>`;
  }
  function moreTemplate() {
    const held = rows.filter((row) => behind.has(row.id)).length;
    if (held) return html`<button type="button" class="aw-more" @click=${showMore}>+${held + list.more} more</button>`;
    return list.more ? html`<div class="aw-over">and ${list.more} more</div>` : nothing;
  }
  function listTemplate() {
    return html`<div class="aw-head"><strong>${LABEL}</strong><span>${sinceText(list.since_s, now())}</span><button type="button" class="aw-x" @click=${close}>Close</button></div>${
      groupsOf(rows).map((g) => html`<div class=${`aw-g ${g.group}`}>${g.title}</div>${
        repeat(g.rows.filter((row) => !behind.has(row.id)), (row) => row.id, rowTemplate)}${g.group === "finished" ? moreTemplate() : nothing}`)}`;
  }
  function lineTemplate() {
    const words = lineParts(seen ? {} : list.counts)
      .map((part, i) => html`${i ? html`<span>\u00b7</span>` : nothing}${part.need ? html`<b>${part.text}</b>` : html`<span>${part.text}</span>`}`);
    const label = html`${LABEL}:\u00a0${words}`;
    return html`${seen ? html`<span class="op">${label}</span>`
      : html`<button type="button" class="op" aria-expanded="false" @click=${unfold}>${label}</button>`}<button type="button" class="aw-x" @click=${close}>Close</button>`;
  }

  function paint(kind) {
    el.className = { list: "away", line: "aw-line", none: "" }[kind];
    el.hidden = kind === "none";
    render({ list: listTemplate, line: lineTemplate, none: () => nothing }[kind](), el);
  }

  // The list open in +room+; not +byHand+ and too little for three rows: false.
  function paintList({ free, most }) {
    paint("list");
    const least = Math.min(el.scrollHeight, THREE_ROWS_PX[narrow() ? "phone" : "desktop"]);
    if (!byHand && free < least) return false;
    const px = byHand ? Math.max(free, Math.min(most, least)) : free;
    if (px < Math.min(least, LEAST_PX)) return false;
    const room = `${px}px`;
    if (el.style.getPropertyValue("--aw-room") !== room) el.style.setProperty("--aw-room", room);
    return true;
  }

  function draw() {
    if (!list && !seen) {
      if (!el.hidden) holdScreen(historyEl, () => paint("none"));
      return;
    }
    const room = place();
    if (!room) return;
    holdScreen(historyEl, () => {
      if (list) {
        folded ??= startsFolded({ opened: list.opened, sinceMs: now() - since, workedAgo: workedAt === null ? null : now() - workedAt, atEnd: atEnd() });
        if (!folded && paintList(room)) {
          listed = true;
          return;
        }
        if (!listed) folded = true;
      }
      paint("line");
      // Not even the line leaves the conversation its room (a phone's keyboard).
      if (el.offsetHeight > room.line) paint("none");
    });
  }
  const redraw = () => press.after(draw);

  function forget() {
    list = null;
    rows = [];
  }

  function take(next, { look = false, own = false } = {}) {
    if (!next) {
      // A page behind isn't told of a list its look alone made.
      if (!list || (!list.fixed && !look && !own)) return;
      const ago = touchedAgo();
      const here = ago !== null && ago < HERE_MS && list.rows.some((row) => row.id === selected());
      // One that waited until now was answered, not looked through.
      seen = counted && (own || here) && !list.rows.some((row) => row.group === "need");
      forget();
      return redraw();
    }
    const began = now() - next.since_s * 1000;
    if (!sameBreak(since, began)) {
      since = began;
      folded = null;
      byHand = counted = listed = false;
      rows = [];
    }
    const onScreen = listed && rows.length > 0;
    list = next;
    seen = false;
    counted ||= waitsCount(next) > 0;
    if (onScreen && next.fixed) rows = settled(rows, next.rows);
    else allRows();
    redraw();
  }

  function fold() {
    if (!list || folded) return;
    folded = true;
    byHand = listed = false;
  }

  // The owner typed here.
  function worked() {
    workedAt = now();
    if (!list || folded) return;
    fold();
    redraw();
  }

  // The owner opened session +id+ here, or wrote in it.
  function opened(id, { touch = true } = {}) {
    workedAt = now();
    seen = false;
    if (list) {
      fold();
      list = without(list, id);
      if (!waitsCount(list)) {
        seen = counted;
        forget();
      }
    }
    redraw();
    asks.open(id, { touch });
  }

  // A press by the keyboard, whose button goes with it: the focus goes to
  // row +id+ (null: the first), or to the message box once nothing is left.
  function keepingFocus(change, id = null) {
    const inside = el.contains(el.ownerDocument.activeElement);
    change();
    if (!inside || el.contains(el.ownerDocument.activeElement)) return;
    const listed = [...el.querySelectorAll(".aw-row")];
    const to = listed.find((one) => one.dataset.id === id) || listed[0] || el.querySelector("button");
    if (to) to.focus({ preventScroll: true });
    else toBox();
  }
  function unfold() {
    folded = false;
    byHand = true;
    allRows();
    keepingFocus(redraw);
  }
  function showMore() {
    const first = rows.find((row) => behind.has(row.id))?.id;
    behind.clear();
    moreAt = now();
    keepingFocus(redraw, first);
  }
  function close() {
    const over = !list;
    seen = false;
    forget();
    keepingFocus(redraw);
    if (!over) asks.close();
  }
  function tap(row) {
    if (now() - moreAt < NEW_ROWS_MS) return;
    if (project(row)) return leave(row);
    const here = row.id === selected();
    opened(row.id);
    go(row, here);
  }

  // A click on it leaves the focus (the message box, a phone's keyboard) as it is.
  el.addEventListener("mousedown", (e) => { if (e.target.closest?.("button")) e.preventDefault(); });

  return { take, worked, opened, redraw, has: (id) => !!list && (id === undefined || list.rows.some((row) => row.id === id)) };
}
