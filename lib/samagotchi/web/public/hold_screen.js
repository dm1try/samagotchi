// A piece above the history (the away list) comes, folds or goes, and the
// text on the screen stays where it is: how far the box's top edge moved is
// added to its scroll (not how much lower the box is: a pending change of its
// bottom reserve, or its least height, moves that too or instead). The place is read before the change and written after
// it as a whole: at the end the browser has moved scrollTop itself by then.
//
// A conversation shorter than its box can't scroll: it moves down by the
// piece's height (docs/internals/web-frontend.md, While you were away).

// @param historyEl the scrolling box; one that isn't drawn is left alone
// @param change () => value: the DOM change, whole and at once
// @return the change's value
export function holdScreen(historyEl, change) {
  const top = historyEl.scrollTop;
  const drawn = historyEl.clientHeight > 0;
  const edge = historyEl.getBoundingClientRect().top;
  const value = change();
  const moved = historyEl.getBoundingClientRect().top - edge;
  if (!drawn || !historyEl.clientHeight || !moved) return value;
  historyEl.scrollTop = top + moved;
  // An eased follow (scroll.js easeScrollTo) writes the place itself each
  // frame, from where it began: it reads how far that moved.
  const { following } = historyEl.dataset;
  if (following !== undefined) historyEl.dataset.following = String((Number(following) || 0) + moved);
  return value;
}
