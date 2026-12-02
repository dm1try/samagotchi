import "./dom_shim.js";
import { test } from "node:test";
import assert from "node:assert/strict";
import { freshLinkPick, MODEL_SWITCH_SELECTOR, modelSwitchable, wireModelSwitch } from "../../../lib/samagotchi/web/public/model_switch.js";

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

test("wireModelSwitch: a click on the bar's name (or inside it) opens the list, given the name's selector", () => {
  const el = document.createElement("div");
  el.innerHTML = '<button data-model-switch><span class="mn-text">qwen</span></button><span class="ctx">ctx</span>';
  const opened = [];
  wireModelSwitch({ el, open: (from) => opened.push(from) });
  el.querySelector(".mn-text").click();
  el.querySelector(".ctx").click();
  assert.deepEqual(opened, [MODEL_SWITCH_SELECTOR]);
});
