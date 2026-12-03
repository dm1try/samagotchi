import "./dom_shim.js";
import { test } from "node:test";
import assert from "node:assert/strict";
import {
  dropAnsweredBlock, freshLinkPick, MODEL_SWITCH_SELECTOR, modelSwitchable, pickReply, registerPick, wireModelSwitch, workerMarks,
} from "../../../lib/samagotchi/web/public/model_switch.js";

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

const view = (line, fields = {}) => ({ own: true, line, confirm: null, failed: false, busy: false, waiting: false, ...fields });

test("pickReply: a picked switch's question shows, its applied --yes draws nothing; typed lines are never touched", () => {
  registerPick("s1", "/model qwen");
  assert.equal(pickReply("s1", view("/model gemma")), null, "a typed line");
  assert.equal(pickReply("s1", view("/model qwen", { own: false })), null, "another tab's");
  assert.equal(pickReply("s1", view("/model qwen", { confirm: "/model qwen --yes" })), null, "the question: the block");
  assert.equal(pickReply("s1", view("/model qwen"), { queued: true }), null, "a queued event uses up nothing");
  assert.equal(pickReply("s1", view("/model qwen --yes", { waiting: true }), { queued: true }), "skip", "queued after a turn: its ran decides");
  assert.equal(pickReply("s1", view("/model qwen --yes")), "skip", "applied: the mark is the trace");
  assert.equal(pickReply("s1", view("/model qwen --yes")), null, "once");
});

test("pickReply: an error, a busy, a switch at once and an older worker draw their lines", () => {
  registerPick("s1", "/model a");
  assert.equal(pickReply("s1", view("/model a")), null, "switched at once (no reply yet: no mark)");
  registerPick("s1", "/model b");
  pickReply("s1", view("/model b", { confirm: "/model b --yes" }));
  assert.equal(pickReply("s1", view("/model b --yes", { failed: true })), null);
  registerPick("s1", "/model c");
  pickReply("s1", view("/model c", { confirm: "/model c --yes" }), { marks: false });
  assert.equal(pickReply("s1", view("/model c --yes"), { marks: false }), null, "an older worker: today's lines");
  // Another session's registration goes when one is made here.
  registerPick("s1", "/model d");
  registerPick("s2", "/model e");
  assert.equal(pickReply("s1", view("/model d --yes", { line: "/model d --yes" })), null);
});

test("workerMarks: only a live worker without model_mark predates the mark", () => {
  assert.equal(workerMarks(["model_mark"], true), true);
  assert.equal(workerMarks(["restart"], true), false);
  assert.equal(workerMarks(["restart"], false), true);
  assert.equal(workerMarks(null, true), true);
});

test("dropAnsweredBlock: the block whose button sent the line goes", () => {
  const history = document.createElement("div");
  history.innerHTML = '<div class="bubble command cache-confirm"><div class="command-line">/model x</div><button data-confirm-line="/model x --yes"></button></div>'
    + '<div class="bubble command"><div class="command-line">/help</div></div>';
  dropAnsweredBlock([...history.querySelectorAll(".bubble.command")], "/model x --yes");
  assert.equal(history.children.length, 1);
  assert.equal(history.textContent, "/help");
});
