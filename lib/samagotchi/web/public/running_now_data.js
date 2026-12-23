// chi web's routes of Running now (the contract: spec/shared/running_now.json).
// A module of its own: data.js is cached at an unversioned URL, and a new
// export there would blank the page.
import { methodApi } from "./method_api.js";

const path = (id) => `/api/sessions/${encodeURIComponent(id)}/running`;

// What the session runs now: {session_id, live, jobs, services, other_threads}.
export function getRunning(id, opts = {}) {
  return methodApi("GET", path(id), undefined, opts);
}

// Stops the row +rowId+ ("task:…", "turn:…", "command:…"): 202 when asked;
// 409 when it is over, or can't be stopped.
export function stopRunning(id, rowId, opts = {}) {
  return methodApi("POST", `${path(id)}/stop`, { id: rowId }, opts);
}
