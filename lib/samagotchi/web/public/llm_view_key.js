// The Model's view's storage key (llm_view.js, messages-edit P4b): a leaf
// module, so session_prefs.js sweeps it with the view settings without a new
// export of its own (a new export on an old module would blank a page holding
// it cached: docs/internals/web-frontend.md).
//
// LLM_VIEW: a session's view, as `<key>:<session>` (session_prefs.js): "model"
// for the Model's view; none for Everything, the view a session opens with.
export const LLM_VIEW = "chi_llm_view";
