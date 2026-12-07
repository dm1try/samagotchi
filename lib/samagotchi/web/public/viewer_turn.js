// What the viewer may do with the running turn and the answers, from their
// privileges (viewer.js) and the data present: the "any" privilege first,
// then the "own" one and turnMine() — turn_started's `mine`, which only a
// participant's stream carries (participant_main.js; false without it). The
// owner's list holds both of each pair, so they never get the narrower
// behaviour. app.js reads these where it wires the stage, the delivery
// line, the composer, the stream and the Revise stacks.
// See docs/internals/web-frontend.md (The viewer, Privileges).
//
// A module of its own: static JS is cached at unversioned URLs, and a new
// export on an old module would blank the page.
import { reviseWorkerUnavailable } from "./revise_stack.js";
import { PARTICIPANT_REVISE_UNAVAILABLE, participantMayRevise, participantReviseUnavailable } from "./participant_revise.js";

// @param viewer       viewer.js's
// @param participant  participant_main.js's (a grant's page), or null
export function createViewerTurn({ viewer, participant = null }) {
  const can = (name) => viewer.can(name);
  const turnMine = () => !!participant?.turnMine();
  // The running turn as the delivery line reads it (participant_main.js
  // deliveryTurn), a message going in only with steer_own_turn; null
  // without the module.
  function ownTurnLine() {
    const turn = participant?.deliveryTurn();
    return turn ? { ...turn, steer: turn.steer && can("steer_own_turn") } : null;
  }
  const reviseAny = can("revise");
  return {
    turnMine,
    // Stop turn on this turn (stage_view.js canCancel).
    canCancel: () => can("stop_any_turn") || (can("stop_own_turn") && turnMine()),
    // The stage's waiting look for the owner's question: without
    // answer_cards (the cards are theirs who answer them).
    ownerWait: () => (can("answer_cards") ? null : participant?.ownerWait() ?? null),
    // delivery_line.js's viewerTurn: none with steer_any_turn (the owner's line).
    viewerTurn: () => (can("steer_any_turn") ? null : ownTurnLine()),
    // A message sent now goes into the running turn (composer_mode.js steers).
    steers: () => can("steer_any_turn") || !!ownTurnLine()?.steer,
    // The stream's handlers with a grant page's reading (participant_main.js);
    // its waits only without answer_cards.
    wrapHandlers: (handlers) => (participant ? participant.wrapHandlers(handlers, { waits: !can("answer_cards") }) : handlers),
    // Revise's worker gate and its words; without revise, the own-turn
    // Revise's (participant_revise.js).
    reviseGate: reviseAny ? reviseWorkerUnavailable : participantReviseUnavailable,
    reviseOffText: reviseAny ? undefined : PARTICIPANT_REVISE_UNAVAILABLE,
    // revise_stack.js's mayRevise: every answer with revise, else their own.
    mayRevise: reviseAny ? undefined : participantMayRevise(() => participant?.closed() ?? false),
  };
}
