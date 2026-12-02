// The session's model from a control: one rule for "may /model run here
// from a click" (the info bar's model name, a fresh chain link's picker),
// read by start_page.js and info_bar_model.js.
//
// A new module: the page's modules are cached at unversioned URLs, and a new
// export of an old one leaves a cached copy without it
// (docs/internals/web-frontend.md).

import { freshLink } from "./chains.js";

// Whether a control may switch the open session's model (+state+: its
// session_state.js fields): never while a turn runs (a typed /model still
// queues for its end), in a session a terminal owns (the web can't send
// there), in an archived session or a link that was continued (a /model
// would wake a link whose next one runs: change the model on the newest
// link), nor without the page's models list (+available+: the list is in
// and the picker can open from the bar).
export function modelSwitchable(state, { running = false, hasNext = false, archived = false, available = true } = {}) {
  if (!state || !available || running || hasNext || archived) return false;
  return state.owner !== "tui";
}

// A fresh chain link's picker (the composer's #modelPick in a session): a
// link that may switch and has no turn yet (chains.js freshLink).
export function freshLinkPick(state, { running = false, hasNext = false } = {}) {
  return modelSwitchable(state, { running, hasNext }) && freshLink(state, { running });
}
