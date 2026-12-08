// The running turn's and the answers' controls by privilege (viewer_turn.js):
// the "any" privilege first, then the "own" one and the turn's `mine`.
import test from "node:test";
import assert from "node:assert/strict";
import "./dom_shim.js";
import { createViewerTurn } from "../../../lib/samagotchi/web/public/viewer_turn.js";
import { PARTICIPANT_REVISE_UNAVAILABLE } from "../../../lib/samagotchi/web/public/participant_revise.js";

const viewerOf = (names) => ({ can: (name) => names.includes(name) });
const OWNER = ["stop_any_turn", "stop_own_turn", "steer_any_turn", "steer_own_turn", "revise", "revise_own_turn", "answer_cards"];
const OWN = ["stop_own_turn", "steer_own_turn", "revise_own_turn"];
// participant_main.js's surface, with the running turn's owner set by the test.
function participantOf({ mine = false, steer = mine, wait = null } = {}) {
  return {
    turnMine: () => mine, ownerWait: () => wait, closed: () => false,
    deliveryTurn: () => ({ own: mine, steer, by: null }),
    wrapHandlers: (handlers, opts) => ({ ...handlers, opts }),
  };
}

test("the owner's list: Stop turn and the steer on any turn, the cards answer the waits, every answer revisable", () => {
  const turn = createViewerTurn({ viewer: viewerOf(OWNER), participant: participantOf({ wait: "question" }) });
  assert.equal(turn.canCancel(), true);
  assert.equal(turn.steers(), true);
  assert.equal(turn.viewerTurn(), null);
  assert.equal(turn.ownerWait(), null);
  assert.equal(turn.wrapHandlers({}).opts.waits, false);
  assert.equal(turn.mayRevise, undefined);
  assert.equal(turn.reviseOffText, undefined);
});

test("the own names: Stop turn and the steer on their own turn only; the waiting look; their own Revise and its words", () => {
  const theirs = createViewerTurn({ viewer: viewerOf(OWN), participant: participantOf({ mine: true, wait: "approval" }) });
  assert.equal(theirs.canCancel(), true);
  assert.equal(theirs.steers(), true);
  assert.deepEqual(theirs.viewerTurn(), { own: true, steer: true, by: null });
  assert.equal(theirs.ownerWait(), "approval");
  assert.equal(theirs.wrapHandlers({}).opts.waits, true);
  assert.equal(typeof theirs.mayRevise, "function");
  assert.equal(theirs.reviseOffText, PARTICIPANT_REVISE_UNAVAILABLE);
  const other = createViewerTurn({ viewer: viewerOf(OWN), participant: participantOf({ mine: false }) });
  assert.equal(other.canCancel(), false);
  assert.equal(other.steers(), false);
  // Without steer_own_turn their own turn queues the message.
  const noSteer = createViewerTurn({ viewer: viewerOf(["stop_own_turn"]), participant: participantOf({ mine: true }) });
  assert.equal(noSteer.viewerTurn().steer, false);
  assert.equal(noSteer.steers(), false);
});

test("no grant page (no participant module): the own names alone never act, the turn is no one's own", () => {
  const turn = createViewerTurn({ viewer: viewerOf(OWN), participant: null });
  assert.equal(turn.canCancel(), false);
  assert.equal(turn.steers(), false);
  assert.equal(turn.viewerTurn(), null);
  assert.equal(turn.ownerWait(), null);
  const handlers = { a: 1 };
  assert.equal(turn.wrapHandlers(handlers), handlers);
});
