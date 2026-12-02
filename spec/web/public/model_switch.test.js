import { test } from "node:test";
import assert from "node:assert/strict";
import { freshLinkPick, modelSwitchable } from "../../../lib/samagotchi/web/public/model_switch.js";

const idle = (fields = {}) => ({ model: "fake", owner: null, continues: null, timing: { turnRecords: [{ id: "t1" }] }, ...fields });

test("modelSwitchable: an idle session the web owns, with the models list", () => {
  assert.equal(modelSwitchable(idle()), true);
  assert.equal(modelSwitchable(idle({ owner: "web" })), true);
});

test("modelSwitchable: every hide state", () => {
  assert.equal(modelSwitchable(null), false);
  assert.equal(modelSwitchable(idle(), { running: true }), false, "a turn runs");
  assert.equal(modelSwitchable(idle({ owner: "tui" })), false, "a terminal owns it");
  assert.equal(modelSwitchable(idle(), { archived: true }), false, "archived");
  assert.equal(modelSwitchable(idle(), { hasNext: true }), false, "a link with a next one");
  assert.equal(modelSwitchable(idle(), { available: false }), false, "no models list");
});

test("freshLinkPick: a link that may switch and has no turn yet", () => {
  const fresh = idle({ continues: "prev", timing: { turnRecords: [] } });
  assert.equal(freshLinkPick(fresh), true);
  assert.equal(freshLinkPick(idle()), false, "a turn ran");
  assert.equal(freshLinkPick(fresh, { running: true }), false);
  assert.equal(freshLinkPick(fresh, { hasNext: true }), false);
  assert.equal(freshLinkPick({ ...fresh, owner: "tui" }), false);
});
