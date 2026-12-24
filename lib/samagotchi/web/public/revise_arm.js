// The composer's armed Revise ({turn_id, label}: the answer the next message
// rewrites), shown as its chip; Verify's lifecycle (an emptied composer,
// another session, the send's ack let go of it). Set only through set(): it
// redraws the chip and the answers' buttons (revise_stack.js).
//
// @param chipEl       #reviseChip (or null)
// @param historyEl    #history, for a restored one's label
// @param unavailable  () => the worker predates Revise (the feature gate)
// @param text         the chip's words then (a participant's page has its own)
// @param decorate     () redraws the answers' buttons
// @param onArm        () one was armed: another module's armed state goes
// @param focus        () the message box takes the focus (the chip's ✕)
// @return {anchor(), set(anchor), restore(anchor), clear(anchor), sending(), redraw()}
import { render } from "./vendor/lit-html.js";
import { answerLabel, reviseChipTemplate } from "./revise_stack.js";

export function createReviseArm({ chipEl, historyEl, unavailable, text, decorate = () => {}, onArm = () => {}, focus = () => {} }) {
  let armed = null;

  function redraw() {
    if (chipEl) {
      render(reviseChipTemplate(armed, { unavailable: unavailable(), text, onClear: () => { set(null); focus(); } }), chipEl);
      chipEl.hidden = !armed;
    }
    decorate();
  }

  function set(anchor) {
    if (anchor === armed) return;
    armed = anchor;
    if (anchor) onArm();
    redraw();
  }

  // A restored Revise turn's draft ({turn_id}): armed again, its label from
  // the answer it names.
  function restore(anchor) {
    if (!anchor?.turn_id) return;
    const answer = historyEl.querySelector(`.bubble.output[data-answer-turn="${CSS.escape(anchor.turn_id)}"]`);
    set({ turn_id: anchor.turn_id, label: answerLabel(answer) });
  }

  return {
    anchor: () => armed, set, restore, redraw,
    // A send's ack for the one it took, not one armed since.
    clear: (anchor) => { if (armed === anchor) set(null); },
    // Not while the gate refuses (the chip says so; the line goes as a plain message).
    sending: () => (unavailable() ? null : armed),
  };
}
