// Running now's page parts, wired in one call from app.js: the page's one
// task stopper (task_stop.js), which the stage's "stop task" buttons share.
//
// The owner's only (viewer.can("session_controls")): a participant's page
// gets none of it.
//
// A module of its own: the page's modules are cached at unversioned URLs,
// and a new export on an old module would blank the page.

import { createTaskStopper } from "./task_stop.js";

const NONE = Object.freeze({ taskStop: null });

// @param store the session store (session_store.js)
// @return {taskStop}: the stopper for the stage's rows (null: no Stop there)
export function wireRunningNow({ viewer, store }) {
  if (!viewer.can("session_controls")) return NONE;
  const taskStop = createTaskStopper({ sessionId: () => store.selected, features: () => store.current.workerFeatures });
  return { taskStop };
}
