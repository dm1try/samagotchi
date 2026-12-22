// Where the away list lies and the room it has (away_view.js; the rule is in
// docs/internals/web-frontend.md, While you were away). In a session it is
// the first thing in #stage and takes its height from the history; on the
// start page it lies over the free space above the message box (away.css).

// What a list leaves of the conversation above the message box (and an open
// question or a running turn, which float above it: --dock-h has them).
export const CONVERSATION_PX = 160;
// What the one line leaves of it: it stays beside an open question too.
export const LINE_CONVERSATION_PX = 80;
// The history's own space over and under what floats on it (index.html).
const RESERVE_PADDING_PX = 32;
const OVER_BOX_PX = 12;

// @return {free, most, line} in px: +free+ what a list may take by itself,
//   +most+ what one opened by hand may, +line+ what the one line may; null while the place isn't on the screen
//   (All sessions, a page)
export function awayPlace({ el, centerEl, historyEl, dockEl, noticeEl, inSession }) {
  if (!centerEl.clientHeight) return null;
  if (!inSession) {
    const box = noticeEl && !noticeEl.hidden ? noticeEl : dockEl;
    const free = Math.floor(box.getBoundingClientRect().top - centerEl.getBoundingClientRect().top - centerEl.clientTop) - OVER_BOX_PX;
    return { free, most: free, line: free };
  }
  const reserve = (parseFloat(historyEl.style.getPropertyValue("--dock-h")) || 160) + RESERVE_PADDING_PX;
  // Exact, not each rounded: their sum stays when the list takes half a pixel more.
  const whole = historyEl.getBoundingClientRect().height + el.getBoundingClientRect().height;
  // #history never gets smaller than CONVERSATION_PX (its min-height): more would push it under the page's edge.
  return {
    free: Math.floor(whole - reserve - CONVERSATION_PX), most: Math.floor(whole - Math.max(reserve, CONVERSATION_PX)),
    line: Math.floor(whole - Math.max(reserve + LINE_CONVERSATION_PX, CONVERSATION_PX)),
  };
}
