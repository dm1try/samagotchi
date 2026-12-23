// The answer to a command just typed in this tab is seen from its top line,
// the rest a scroll away, wherever its bubble went: the stage's rows (a small
// scroller in the stage's own) or the history. One rule for every command;
// every other bubble (another client's command, a reminder, a replayed one)
// keeps the plain follow (bubbles.js placeFollowing; one drawn already, followFill).
import { easeScrollTo, keepFollowing, shouldFollowScroll } from "./scroll.js";

// The stage's rows' boxes, which stick to their end within STICK_PX (stage_place.js).
const ROWS = ".ts-extras, .ts-tail, .ts-queued";
const STICK_PX = 24;
const SCROLLERS = `${ROWS}, .ts-scroll`;
// The room over an answer the hand-off stops at.
const TOP_GAP = 8;

// Scrolls +box+ as little as shows +el+, never past its top; +end+: the lowest
// line of it another scroller lets show. Returns that line for the next one out.
function showIn(box, el, end = Infinity) {
  if (!box.clientHeight) return end;
  const css = getComputedStyle(box);
  const view = box.getBoundingClientRect();
  const top = view.top + (parseFloat(css.paddingTop) || 0);
  const bottom = view.bottom - (parseFloat(css.paddingBottom) || 0);
  const row = el.getBoundingClientRect();
  const over = row.top - top;
  const by = over < 0 ? over : Math.min(over, Math.max(0, Math.min(row.bottom, end) - bottom));
  // At once, and a running ease stops (it would take the scroll back).
  if (Math.abs(by) >= 1) easeScrollTo(box, box.scrollTop + by, { reduce: true });
  return bottom;
}

// Whether the reader is at the history's end, or at the last typed answer
// there (a tall one read from its top leaves the end below).
function readsEnd(historyEl) {
  if (shouldFollowScroll(historyEl)) return true;
  const last = historyEl.lastElementChild;
  if (!last?.dataset.typed) return false;
  const row = last.getBoundingClientRect();
  const view = historyEl.getBoundingClientRect();
  return row.bottom > view.top && row.top < view.bottom;
}

// Fills +div+, already in its box: a reader at that box's end stays there.
function followFill(historyEl, div, change) {
  const rows = div.closest(ROWS);
  keepFollowing(rows || historyEl, change, rows ? STICK_PX : undefined);
}

// Runs +change+ (it places or fills +div+, the bubble of +view+: commands.js
// commandView, or the page's own words, with no +own+), then shows the answer
// if it was typed here. A reader scrolled up in the history isn't moved.
export function showTyped(historyEl, div, view, change) {
  if (view.own === false && !view.replayed && div.isConnected) return void followFill(historyEl, div, change);
  const reads = readsEnd(historyEl);
  change();
  if (view.own === false || view.replayed) return;
  div.dataset.typed = "1";
  if (historyEl.contains(div)) {
    if (reads) showIn(historyEl, div);
    return;
  }
  let end;
  for (let box = div.parentElement; box; box = box.parentElement) {
    if (box.matches(SCROLLERS)) end = showIn(box, div, end);
  }
}

// Where the history's follow stops once the stage's +pieces+ are its last
// (stage_handoff.js): its end, or the top of a typed answer taller than the view.
export function followEnd(historyEl, pieces) {
  const end = historyEl.scrollHeight - historyEl.clientHeight;
  const last = pieces.at(-1);
  // offsetTop: a piece still arriving is drawn lower (.ts-arrive).
  return last?.dataset?.typed ? Math.min(end, Math.max(0, last.offsetTop - historyEl.offsetTop - TOP_GAP)) : end;
}
