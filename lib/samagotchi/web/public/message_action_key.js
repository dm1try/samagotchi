// The armed message action's storage key (message_actions.js), kept as
// `<key>:<session>` beside the draft it belongs to and swept with it
// (session_prefs.js). A leaf module, as draft_keys.js: a new export of an old
// module would blank a page holding it cached.
export const MESSAGE_ACTION = "chi_message_action";
