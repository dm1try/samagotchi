// The turns of the history whose final answer can be acted on: the answer of
// a turn that ended, neither stopped nor failed, of a turn a prompt opened
// (not one chi woke by itself). One rule for every button in the row under an
// answer (revise_stack.js draws the row): Revise adds its own exclusions
// (a Verify turn's answer, whose a participant may revise), a bundle's
// buttons (message_actions.js) none. A replaced version has no row at all:
// revise_stack.js folds it.
//
// Pure over historyTurns' list (revise_stack.js). A module of its own: static
// JS is cached at unversioned URLs, and a new export on an old module would
// blank the page.

const UNFINISHED = ".streaming";

// @param turns historyTurns' list
// @param run null when no turn runs, else {turnId} (a null id: the newest
//   prompt's turn counts as the running one)
// @return Set of the turns (the list's own objects)
export function answerTurns(turns, run = null) {
  const lastOpening = turns.filter((t) => !t.wake).at(-1);
  return new Set(turns.filter((turn) => {
    if (!turn.id || turn.wake || !turn.answer || turn.answer.matches(UNFINISHED) || turn.stopped) return false;
    return !(run && (turn === lastOpening || (run.turnId && run.turnId === turn.id)));
  }));
}
