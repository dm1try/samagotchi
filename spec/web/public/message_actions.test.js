// The bundles' buttons on an answer (message_actions.js): what of a context
// read is drawn, when a button is off, the armed one (its chip, its session's,
// a reload's) and its send: the line, what stays when it fails.
import "./dom_shim.js";
import test from "node:test";
import assert from "node:assert/strict";
import { markupOf } from "./dom_shim.js";
import {
  actionChipTemplate, actionLine, actionRows, armedHint, createMessageActions, offReason,
} from "../../../lib/samagotchi/web/public/message_actions.js";

globalThis.CSS ??= { escape: (text) => String(text) };

const ASIDE = { key: "action:btw/aside", bundle: "btw", name: "aside", on: "answer", label: "Ask aside", title: "Ask a side question",
                command: "/btw about {turn}" };
const LIVE = { workerFeatures: ["message_actions"], bridgeUp: true, commandsLive: true, commands: [{ name: "/btw" }], owner: null };

function wipe() {
  for (let i = localStorage.length - 1; i >= 0; i--) {
    const key = localStorage.key(i);
    if (key?.startsWith("chi_message_action")) localStorage.removeItem(key);
  }
}

function harness({ current = {}, text = "why?", chips = [], sendCommand = async () => ({}), fresh = true, outcome = null } = {}) {
  if (fresh) wipe();
  const historyEl = document.createElement("div");
  historyEl.innerHTML = '<div class="bubble user" data-turn-id="t1"></div><div class="bubble output" data-answer-turn="t1"></div>';
  document.body.append(historyEl);
  const chipEl = document.createElement("div");
  const store = { selected: "s1", current: { ...LIVE, ...current }, update: ({ current: c }) => Object.assign(store.current, c) };
  const texts = { s1: text };
  const log = [];
  const calls = [];
  const sent = [];
  const button = { disabled: false };
  const actions = createMessageActions({
    chipEl, historyEl, store, clientId: "web:t",
    composer: {
      button, text: (id) => texts[id] ?? "", chips: () => chips, setText: (id, value) => { texts[id] = value; },
      sending: (id, line, what) => { log.push(`sending ${id} ${line}`); sent.push(what); return "id-1"; }, settle: (id) => { log.push(`settle ${id}`); return outcome; }, focus: () => log.push("focus"),
    },
    sendCommand: async (...args) => { calls.push(args); return sendCommand(...args); },
    onArm: () => log.push("onArm"), onChange: () => log.push("change"), toEnd: () => log.push("toEnd"),
    followWokenWorker: () => log.push("follow"), leaveGoneSession: (id, why) => log.push(`gone ${id} ${why}`),
    sent: (id) => log.push(`sent ${id}`), toast: (words) => log.push(`toast ${words}`),
  });
  actions.show("s1");
  actions.read({ message_actions: [ASIDE] });
  return { actions, chipEl, historyEl, store, texts, log, calls, sent, button, toasts: () => log.filter((l) => l.startsWith("toast ")) };
}

const buttonOf = (h, turn = "t1", answer = "The first line") => markupOf(h.actions.buttons(turn, answer));

test("actionRows: the rows this page can draw; null before a read or from an older chi web", () => {
  assert.deepEqual(actionRows({ message_actions: [ASIDE, { ...ASIDE, on: "prompt" }, { ...ASIDE, command: "" }, null] }), [ASIDE]);
  assert.ok(actionRows({}) === null);
  assert.ok(actionRows(null) === null);
});

test("actionLine: the turn's id, a newline, the text as typed", () => {
  assert.equal(actionLine("/btw about {turn}", "t1", "/model x\n$& two"), "/btw about t1\n/model x\n$& two");
});

test("offReason: a live worker from before the buttons, or without the command in its own list; never one that isn't up", () => {
  const off = "restart this session to use Ask aside";
  assert.ok(offReason(ASIDE, LIVE) === null);
  assert.equal(offReason(ASIDE, { ...LIVE, workerFeatures: ["revise"] }), off);
  assert.equal(offReason(ASIDE, { ...LIVE, commands: [{ name: "/model" }] }), off);
  assert.ok(offReason(ASIDE, { ...LIVE, commands: [{ name: "/model" }], commandsLive: false }) === null, "chi web's own list says nothing of the worker's");
  assert.ok(offReason(ASIDE, { ...LIVE, workerFeatures: [], commands: [], bridgeUp: false }) === null);
});

test("a button: its words, its tooltip, the answer in its spoken name; markup in a bundle's words is text", () => {
  const h = harness();
  const drawn = buttonOf(h);
  assert.match(drawn, /data-message-action="action:btw\/aside"/);
  assert.match(drawn, /aria-label="Ask aside: The first line"/);
  assert.match(drawn, /title="Ask a side question"/);
  h.store.current.workerFeatures = [];
  assert.match(buttonOf(h), /disabled/);
  assert.match(buttonOf(h), /title="restart this session to use Ask aside"/);
  h.actions.read({ message_actions: [{ ...ASIDE, label: "<img src=x>" }] });
  assert.match(buttonOf(h), />&lt;img src=x&gt;<\/button>/);
});

test("arming: the chip and the hint, only that answer's button; a disabled one arms nothing; disarm keeps the text", () => {
  const h = harness();
  h.actions.arm(ASIDE.key, "t1", "The first line");
  assert.equal(h.chipEl.hidden, false);
  assert.match(h.chipEl.textContent, /Ask aside: The first line/);
  assert.equal(h.actions.hint(), armedHint("Ask aside"));
  assert.match(buttonOf(h), /message-action-btn armed[\s\S]*Ask aside…/);
  assert.doesNotMatch(buttonOf(h, "t2"), /armed/);
  assert.ok(h.log.includes("onArm"));
  h.actions.disarm();
  assert.deepEqual([h.chipEl.hidden, h.actions.hint(), h.texts.s1], [true, null, "why?"]);
  h.store.current.workerFeatures = [];
  h.actions.arm(ASIDE.key, "t1", "x");
  assert.ok(h.actions.armed() === null);
  assert.equal(markupOf(actionChipTemplate(null)), "");
});

test("the armed one is its session's: a switch and back, and a reload, bring it back", () => {
  const h = harness();
  h.actions.arm(ASIDE.key, "t1", "The first line");
  h.store.selected = "s2";
  h.actions.show("s2");
  assert.deepEqual([h.actions.armed(), h.chipEl.hidden], [null, true]);
  h.actions.show("");
  h.actions.show("s1");
  assert.equal(h.actions.armed().turn_id, "t1");
  const reloaded = harness({ fresh: false });
  assert.match(reloaded.chipEl.textContent, /Ask aside: The first line/);
  localStorage.setItem("chi_message_action:s1", "{broken");
  assert.ok(harness({ fresh: false }).actions.armed() === null);
});

test("send: the line with card: true; the box and the chip go once it was taken, text typed meanwhile stays", async () => {
  let taken;
  const h = harness({ text: "  /model x \n", sendCommand: () => new Promise((resolve) => { taken = resolve; }) });
  h.actions.arm(ASIDE.key, "t1", "a");
  const sending = h.actions.send();
  h.actions.send();
  assert.equal(h.calls.length, 1, "a second Enter doesn't send again");
  assert.deepEqual(h.calls[0], ["s1", "/btw about t1\n/model x", { clientId: "web:t", card: true, sendId: "id-1" }]);
  assert.deepEqual(h.sent[0], { kind: "command", send: "/btw about t1\n/model x", request: { card: true } });
  assert.ok(h.log.includes("toEnd"));
  assert.ok(h.actions.armed(), "until the answer");
  h.texts.s1 = "typed since";
  taken({});
  await sending;
  assert.deepEqual([h.actions.armed(), h.texts.s1, h.button.disabled], [null, "typed since", false]);
  assert.ok(localStorage.getItem("chi_message_action:s1") === null);
  assert.ok(h.log.includes("follow"));
  const plain = harness();
  plain.actions.arm(ASIDE.key, "t1", "a");
  await plain.actions.send();
  assert.equal(plain.texts.s1, "");
});

test("send: a switch while it waits clears that session's own, not the open one's", async () => {
  let taken;
  const h = harness({ sendCommand: () => new Promise((resolve) => { taken = resolve; }) });
  h.actions.arm(ASIDE.key, "t1", "a");
  const sending = h.actions.send();
  h.store.selected = "s2";
  h.actions.show("s2");
  taken({});
  await sending;
  assert.equal(h.texts.s1, "");
  assert.ok(!h.log.includes("follow"));
  h.actions.show("s1");
  assert.ok(h.actions.armed() === null);
});

test("chi had the line already: taken, it lets go as ever; one that didn't get through keeps the text and the chip", async () => {
  const ran = harness({ sendCommand: async () => ({ known: true, state: "done", outcome: "completed" }) });
  ran.actions.arm(ASIDE.key, "t1", "a");
  await ran.actions.send();
  assert.deepEqual([ran.actions.armed(), ran.texts.s1, ran.toasts()], [null, "", ["toast Ask aside already ran"]]);
  const cut = harness({ sendCommand: async () => ({ known: true, state: "unknown", command_id: "c1" }) });
  cut.actions.arm(ASIDE.key, "t1", "a");
  await cut.actions.send();
  assert.equal(cut.texts.s1, "why?");
  assert.ok(cut.actions.armed());
  assert.match(cut.toasts()[0], /can't say how it ended/);
});

test("resent: the button a line of an earlier page was armed with lets go, on view or not; another one stays", () => {
  const first = harness();
  first.actions.arm(ASIDE.key, "t1", "a");
  const h = harness({ fresh: false });
  h.actions.resent("s1", "/btw about t9\nwhy?");
  assert.ok(h.actions.armed());
  h.actions.resent("s1", "/btw about t1\nwhy?");
  assert.ok(h.actions.armed() === null);
  assert.ok(localStorage.getItem("chi_message_action:s1") === null);
  localStorage.setItem("chi_message_action:s2", JSON.stringify({ key: ASIDE.key, turn_id: "t1", label: "Ask aside" }));
  h.actions.resent("s2", "/btw about t1\nwhy?");
  assert.ok(localStorage.getItem("chi_message_action:s2") === null);
});

test("a failed send keeps the text and the chip, and says why", async () => {
  const fails = (code) => async () => { throw Object.assign(new Error("boom"), { code }); };
  const unknown = harness({ sendCommand: fails("unknown_command") });
  unknown.actions.arm(ASIDE.key, "t1", "a");
  await unknown.actions.send();
  assert.deepEqual(unknown.toasts(), ["toast Not sent: btw didn't load in this session"]);
  assert.deepEqual([unknown.texts.s1, unknown.actions.armed().turn_id, unknown.button.disabled], ["why?", "t1", false]);
  const gone = harness({ sendCommand: fails("not_found") });
  gone.actions.arm(ASIDE.key, "t1", "a");
  await gone.actions.send();
  assert.ok(gone.log.includes("gone s1 not_found"));
  const offline = harness({ sendCommand: fails(undefined) });
  offline.actions.arm(ASIDE.key, "t1", "a");
  await offline.actions.send();
  assert.match(offline.toasts()[0], /boom/);
  const under = harness({ sendCommand: fails(undefined), outcome: "under" });
  under.actions.arm(ASIDE.key, "t1", "a");
  await under.actions.send();
  assert.match(under.toasts()[0], /chi may already have it/);
});

test("images and an empty box send nothing; the images stay", async () => {
  const chips = [{ name: "a.png" }];
  const h = harness({ chips });
  h.actions.arm(ASIDE.key, "t1", "a");
  await h.actions.send();
  assert.deepEqual([h.calls, h.toasts(), chips.length], [[], ["toast Ask aside takes text only"], 1]);
  const empty = harness({ text: " \n" });
  empty.actions.arm(ASIDE.key, "t1", "a");
  await empty.actions.send();
  assert.deepEqual(empty.calls, []);
});

test("refused: its answer gone, its button gone or the worker too old; the chip says so and Send is off", async () => {
  const h = harness();
  h.actions.arm(ASIDE.key, "t1", "a");
  assert.equal(h.actions.blocked(), false);
  h.historyEl.querySelector("[data-answer-turn]").dataset.answerTurn = "t9";
  h.actions.drawn();
  assert.match(h.chipEl.innerHTML, /revise-chip refused/);
  assert.match(h.chipEl.textContent, /that answer is no longer in this conversation/);
  assert.equal(h.actions.blocked(), true);
  await h.actions.send();
  assert.deepEqual(h.calls, []);
  h.historyEl.replaceChildren();
  h.actions.drawn();
  assert.equal(h.actions.blocked(), false, "a history not drawn yet says nothing");
  h.actions.read({ message_actions: [] });
  assert.match(h.chipEl.textContent, /no longer available/);
  h.actions.read({ message_actions: [ASIDE] });
  h.store.current.workerFeatures = [];
  h.actions.drawn();
  assert.match(h.chipEl.textContent, /restart this session to use Ask aside/);
});

test("before the session's buttons are read an armed one waits: its chip shows, a send says so", async () => {
  const h = harness();
  h.actions.arm(ASIDE.key, "t1", "a");
  h.actions.read({});
  assert.equal(h.actions.blocked(), false);
  await h.actions.send();
  assert.deepEqual([h.calls, h.toasts()], [[], ["toast Ask aside isn't ready yet: try again in a moment"]]);
});
