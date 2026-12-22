// Running now, as plain data (the design: ~/.claude/plans/running-work/mockup.html;
// the contract: spec/shared/running_now.json): who may open the list from the
// session bar's status chip.
//
// Pure. A module of its own: the page's modules are cached at unversioned
// URLs, and a new export on an old module would blank the page.

import { workerPredates } from "./worker_features.js";

// Whether the status chip of the session with these fields (session_state.js)
// opens the list. Not a terminal's session (its chi has no Bridge) nor an
// older worker's. With no worker it does: chi web answers from disk.
export function runningNowOpens({ owner, workerFeatures, bridgeUp }) {
  return owner !== "tui" && !workerPredates(workerFeatures, bridgeUp, "running_now");
}
