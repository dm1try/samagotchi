import "./dom_shim.js";
import test from "node:test";
import assert from "node:assert/strict";
import { createSessionStore } from "../../../lib/samagotchi/web/public/session_store.js";
import { emptySessionState } from "../../../lib/samagotchi/web/public/session_state.js";
import { wireRunningNow } from "../../../lib/samagotchi/web/public/running_wiring.js";

test("the page's one task stopper: the open session's, by its worker's features; none without session_controls", () => {
  const store = createSessionStore({ initial: emptySessionState() });
  const wire = (can) => wireRunningNow({ viewer: { can: (name) => can && name === "session_controls" }, store });
  const { taskStop } = wire(true);
  const row = { tool: "task_wait", status: "running", view: { task_id: "t1" } };
  assert.equal(taskStop.target(row), null);
  store.update({ selected: "s1", current: { workerFeatures: ["task_stop"] } });
  assert.equal(taskStop.target(row), "t1");
  assert.equal(wire(false).taskStop, null);
});
