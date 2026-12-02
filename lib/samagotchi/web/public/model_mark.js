// A /model switch's mark (lib/samagotchi/model_switch_mark.rb): a hook
// notice of hook "model" outside any turn, "model: gemma-4 → qwen-3.5 ·
// Dec 3, 09:31". The page draws it as a quiet centred divider where the
// switch happened (bubbles.js hookNoticeTemplate), live and after a reload
// alike, and never folds it into a notes row (quiet_notes.js QUIET): it is
// where the conversation changed model. A served follow's "model:" row is a
// turn's own (in_turn) and stays a row.
//
// A new module: the page's modules are cached at unversioned URLs
// (docs/internals/web-frontend.md).

export const MODEL_MARK_CLASS = "model-mark";

// +data+: a live hook_notice event (between_turns) or a reload's CardStore
// entry (in_turn false).
export function isModelMark(data) {
  return !!data && data.hook === "model" && (data.between_turns === true || data.in_turn === false);
}
