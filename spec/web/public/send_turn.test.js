// The composer's send (send_turn.js) over stand-in hooks: the start page's
// create, the echo and the ack, a fast failure's restore, chips added
// meanwhile, a switch while the send is in flight, and each error's place.
// The routes are composer.js' (composer.test.js), the restore rules
// restore.js'.
import "./dom_shim.js";
import test from "node:test";
import assert from "node:assert/strict";
import { createSendTurn } from "../../../lib/samagotchi/web/public/send_turn.js";
import { routeComposerLine } from "../../../lib/samagotchi/web/public/composer.js";
import { createSessionStore } from "../../../lib/samagotchi/web/public/session_store.js";
import { sendTurn as sendTurnRequest } from "../../../lib/samagotchi/web/public/data.js";
import { createDrafts } from "../../../lib/samagotchi/web/public/drafts.js";
import { watchLeaving } from "../../../lib/samagotchi/web/public/page_leaving.js";


function failure(code, message = "boom", body = null) {
  return Object.assign(new Error(message), { status: 409, code, body });
}

// +sendTurn+ / +createIdleSession+: the data.js stand-ins (each call logged).
// +opened(id)+: what select waits for, the page on the session already.
// The composer as app.js passes it (drafts.js' calls, by the draft's key;
// each logged in +drafts+).
function harness({ open = "s1", text = "hello", chips = [], state = {}, running = false, pendingPick = null,
                   verify = null, revise = null, messageActions = null, toolkitPicked = false, sendTurn = async () => ({ enqueued_id: "e1" }),
                   createIdleSession = async () => ({ id: "new1" }), commands = true, opened = async () => {}, uploading = async () => {},
                   readStats = async () => ({ text: "turns:            2" }), leaveHistory = () => null, continueSession = null } = {}) {
  // world.state reads the page's session store; setting it is a session
  // switch (forgetSession's replaceCurrent).
  const store = createSessionStore({ initial: { owner: "worker", commands: [], firstPreview: "first", ...state } });
  // The page's drafts (drafts.js) over a textarea and a stand-in mount: the
  // box and +world.chips+ are the draft on view; a switch (world.selected =)
  // swaps them as forgetSession does.
  for (let i = localStorage.length - 1; i >= 0; i--) {
    const key = localStorage.key(i);
    if (key === "chi_start_draft" || /^chi_(composer_draft|draft_id|unanswered):/.test(key)) localStorage.removeItem(key);
  }
  const promptEl = document.createElement("textarea");
  let mountChips = [];
  const mount = { leaveHistory: () => leaveHistory(), chips: () => mountChips, setChips: (list) => { mountChips = list; } };
  let selected = open;
  const win = new EventTarget();
  const realDrafts = createDrafts({ promptEl, view: mount, shownKey: () => selected ?? "", leaving: watchLeaving(win) });
  realDrafts.show(open ?? "");
  promptEl.value = text;
  mountChips = chips;
  const world = {
    get selected() { return selected; },
    set selected(id) { selected = id; realDrafts.show(id ?? ""); },
    get chips() { return mountChips; },
    set chips(list) { mountChips = list; },
    get state() { return store.current; },
    set state(fields) { store.replaceCurrent(fields); },
  };
  const log = [];
  const calls = [];
  // Each turn's send_id, left out of +calls+ (random).
  const sendIds = [];
  // The lines chi web took, as the page's away list is told of them.
  const taken = [];
  const toasts = [];
  // The toasts' buttons, and the session each command went to.
  const actions = [];
  const commandsTo = [];
  const typedLines = [];
  const bubbles = [];
  const historyEl = document.createElement("div");
  const button = { disabled: false };
  const sentIds = new Set();
  const earlyRestores = new Map();
  // The page's redraws, registered as app.js registers them.
  store.on("composer", () => log.push("composerMode"));
  store.on("infoBar", () => log.push("infoBar"));
  let cleared = 0;
  const drafts = [];
  // The drafts' moves and the selects, in the order they happened.
  const seq = [];
  // The real drafts by key, each call logged.
  const draftsBag = {
    button,
    fit: () => {},
    openForVisit: () => log.push("openForVisit"),
    focus: () => log.push("focus"),
    text: (key) => { drafts.push(["text", key]); return realDrafts.text(key); },
    chips: (key) => { drafts.push(["chips", key]); return realDrafts.chips(key); },
    setText: (key, value) => { drafts.push(["setText", key, value]); realDrafts.setText(key, value); },
    putChips: (key, list) => { drafts.push(["putChips", key, list.map((c) => c.name)]); realDrafts.putChips(key, list); },
    clear: (key) => { drafts.push(["clear", key]); cleared += 1; realDrafts.clear(key); },
    move: (from, to) => { drafts.push(["move", from, to]); seq.push(`move ${from} → ${to}`); realDrafts.move(from, to); },
    sending: (key, line, opts) => { drafts.push(["sending", key, line]); return realDrafts.sending(key, line, opts); },
    settle: (key, line, ...rest) => { drafts.push(["settle", key, line]); return realDrafts.settle(key, line, ...rest); },
    hidden: (line) => realDrafts.hidden(line), ownText: (key) => realDrafts.ownText(key),
    uploading: (...args) => realDrafts.uploading(...args),
  };
  const sendTurnApi = createSendTurn({
    session: () => world.selected,
    store,
    running: () => running,
    clientId: "web:t1",
    sentIds,
    earlyRestores,
    api: {
      createIdleSession: async (opts) => { calls.push(["create", opts]); return createIdleSession(opts); },
      uploadImage: async (id, _file, name) => { calls.push(["upload", id, name]); await uploading(); return { file: `${name}.png` }; },
      sendTurn: async (...args) => { const [id, prompt, { sendId, ...opts }] = args; sendIds.push(sendId); calls.push(["turn", id, prompt, opts]); return sendTurn(...args); },
      getStats: async (id) => { calls.push(["stats", id]); return readStats(id); },
    },
    verify: () => verify,
    clearVerify: (anchor) => { if (verify === anchor) verify = null; },
    restoreVerify: (anchor) => { verify = anchor; },
    revise: () => revise,
    clearRevise: (anchor) => { if (revise === anchor) revise = null; },
    restoreRevise: (anchor) => { revise = anchor; },
    messageActions,
    dir: "/proj",
    startPage: {
      pendingPick: () => pendingPick,
      chosenModel: () => "qwen",
      newChoices: () => ({ llm_context: undefined, thinking: "high" }),
      clearChoices: () => log.push("clearChoices"),
      toolkitRefused: (message) => { log.push(["toolkitRefused", message]); return toolkitPicked; },
    },
    takeDelivery: () => null,
    composer: draftsBag,
    historyEl,
    turnDom: { handOff: () => {}, holds: () => false },
    makeUserBubble: (prompt, opts) => {
      const el = document.createElement("div");
      if (opts.delivery) el.dataset.delivery = opts.delivery;
      historyEl.append(el);
      bubbles.push({ prompt, opts, el });
      return el;
    },
    bubbleById: () => null,
    addCommandBubble: (view) => log.push(["commandBubble", view]),
    addCreatedSession: (created) => log.push(`created ${created.id}`),
    select: async (id) => { log.push(`select ${id}`); seq.push(`select ${id}`); world.selected = id; world.state = { owner: null, commands: [] }; await opened(id); },
    showNotice: (text) => log.push(["notice", text]),
    followWokenWorker: () => log.push("follow"),
    refreshHistory: () => log.push("refreshHistory"),
    resync: async () => log.push("resync"),
    leaveGoneSession: (id, why) => log.push(`gone ${id} ${why}`),
    // +commands+ false: a viewer without session commands (viewer.js), as app.js passes it.
    sent: (id) => taken.push(`${id}, ${realDrafts.has(id) ? "with a draft" : "no draft"}`),
    runCommand: commands ? (command, id, line) => { commandsTo.push(id); typedLines.push(line); log.push(["command", command]); } : null,
    continueSession: continueSession && ((options) => continueSession(options, { world, realDrafts })),
    toast: (text, action, options) => { actions.push(action); toasts.push({ text, options }); },
    alert: (text) => log.push(["alert", text]),
  });
  // The keys the drafts were written by (setText, putChips, clear, move).
  const writes = () => drafts.filter(([op]) => !["text", "chips", "sending", "settle"].includes(op));
  return { send: sendTurnApi.send, world, log, calls, sendIds, toasts, bubbles, promptEl, button, sentIds, earlyRestores,
           win, actions, commandsTo, typedLines, arm: (next) => { ({ verify, revise } = next); }, store,
           cleared: () => cleared, verify: () => verify, revise: () => revise, drafts, writes, realDrafts, seq, taken };
}

test("a bundle's armed button takes the send before any route: a typed command is its text, the start page has none", async () => {
  const asked = [];
  const messageActions = { armed: () => ({ key: "action:btw/aside" }), send: async () => { asked.push("send"); } };
  for (const text of ["/model x", "/queue later", "plain"]) {
    const h = harness({ text, messageActions, running: true });
    await h.send({ delivery: "queue" });
    assert.deepEqual([h.calls, h.log, h.bubbles], [[], [], []], text);
    assert.equal(h.promptEl.value, text, "the box is the module's to empty");
  }
  assert.equal(asked.length, 3);
  const start = harness({ open: null, messageActions });
  await start.send();
  assert.equal(asked.length, 3);
  const none = harness({ messageActions: { armed: () => null, send: () => asked.push("no") } });
  await none.send();
  assert.deepEqual([none.calls.length, asked.length], [1, 3], "nothing armed: a message");
});

test("a line in a session: the echo, POST /turn with the tab's id, the composer emptied at the ack, the stream followed", async () => {
  const h = harness();
  await h.send();
  assert.deepEqual(h.calls, [["turn", "s1", "hello", { clientId: "web:t1", images: [], history: true, delivery: null }]]);
  assert.equal(h.bubbles.length, 1);
  assert.ok(h.bubbles[0].el.parentNode);
  assert.equal(h.bubbles[0].el.dataset.enqueuedId, "e1");
  assert.ok(h.sentIds.has("e1"));
  assert.equal(h.promptEl.value, "");
  assert.deepEqual(h.log, ["refreshHistory", "follow", "focus"]);
  assert.equal(h.button.disabled, false);
});

// The session bar's continue → as the page does it: the draft to the new link, which opens.
const continuesInto = (next, { stays = false, meanwhile = () => {} } = {}) => {
  const asked = [];
  const continueSession = async ({ id, task }, { world, realDrafts }) => {
    asked.push([id, task]);
    meanwhile(world);
    realDrafts.handOver(id, next, task ? null : "Continue where we left off.");
    if (!stays) { world.selected = next; world.state = { owner: "worker", commands: [{ name: "/title" }], firstPreview: "—" }; }
    return next;
  };
  return { asked, continueSession };
};

test("/continue TASK: the session goes on in a new one, and TASK with its images is that one's first message", async () => {
  const { asked, continueSession } = continuesInto("s2");
  const h = harness({ text: "/continue fix the login page\nand its test", chips: [{ name: "shot", file: {} }], continueSession });
  await h.send();
  assert.deepEqual(asked, [["s1", "fix the login page\nand its test"]]);
  assert.deepEqual(h.calls.map((c) => c.slice(0, 3)), [["upload", "s2", "shot"], ["turn", "s2", "fix the login page\nand its test"]]);
  assert.deepEqual([h.promptEl.value, h.world.chips, h.realDrafts.has("s1")], ["", [], false]);
});

test("/continue alone only continues; a refused one leaves the line in the box; a second Enter meanwhile is none", async () => {
  const bare = continuesInto("s2");
  const h = harness({ text: "/continue", continueSession: bare.continueSession });
  await h.send();
  assert.deepEqual([bare.asked, h.calls, h.promptEl.value], [[["s1", ""]], [], "Continue where we left off."]);

  let asked = 0;
  let refuse;
  const refused = harness({ text: "/continue fix it", continueSession: () => { asked += 1; return new Promise((resolve) => { refuse = () => resolve(null); }); } });
  const first = refused.send();
  await refused.send();
  refuse();
  await first;
  assert.deepEqual([asked, refused.calls, refused.promptEl.value], [1, [], "/continue fix it"]);
});

test("/continue TASK whose send fails: TASK is in the new session's box; typed on meanwhile, both are kept", async () => {
  const failing = harness({ text: "/continue fix it", sendTurn: async () => { throw failure("boom"); }, continueSession: continuesInto("s2").continueSession });
  await failing.send();
  assert.deepEqual([failing.world.selected, failing.promptEl.value], ["s2", "fix it"]);

  const more = harness({ text: "/continue fix it", continueSession: async (options, page) => {
    more.promptEl.value = "/continue fix it and the test";
    return continuesInto("s2").continueSession(options, page);
  } });
  await more.send();
  assert.deepEqual([more.calls[0][2], more.promptEl.value], ["fix it", "fix it and the test"]);
});

test("/continue TASK with another session on view by then: TASK still runs in the new one; a command TASK runs as one", async () => {
  const away = harness({ text: "/continue fix it", continueSession: continuesInto("s2", { stays: true, meanwhile: (world) => { world.selected = "s9"; } }).continueSession });
  await away.send();
  assert.deepEqual([away.calls[0].slice(0, 3), away.world.selected, away.realDrafts.has("s2")], [["turn", "s2", "fix it"], "s9", false]);

  const command = harness({ text: "/continue /title Login", continueSession: continuesInto("s2").continueSession });
  await command.send();
  assert.deepEqual([command.commandsTo, command.typedLines, command.calls], [["s2"], ["/title Login"], []]);
});

test("/continue yes and a participant's /continue are answered by the page, the line kept, nothing sent", async () => {
  for (const [text, commands] of [["/continue yes", true], ["/continue fix it", false]]) {
    const h = harness({ text, commands });
    await h.send();
    assert.deepEqual([h.calls, h.promptEl.value, h.log[0][0]], [[], text, "commandBubble"]);
  }
});

test("a Verify selection's anchor travels with edited text; an ordinary send has no anchor", async () => {
  const anchor = { turn_id: "123e4567-e89b-12d3-a456-426614174000", quote: "the claim" };
  const h = harness({ text: "edited verification prompt", verify: anchor });
  await h.send();
  assert.deepEqual(h.calls[0], ["turn", "s1", "edited verification prompt",
    { clientId: "web:t1", images: [], history: true, delivery: null, verify: anchor }]);
  assert.equal(h.verify(), null);

  const plain = harness();
  await plain.send();
  assert.deepEqual(plain.calls[0][3], { clientId: "web:t1", images: [], history: true, delivery: null });
});

test("an armed Revise: POST /turn carries revises {turn_id} only, it lets go at the ack; a Verify's echo is marked", async () => {
  const h = harness({ text: "shorter", revise: { turn_id: "t-v1", label: "The ticket" } });
  await h.send();
  assert.deepEqual(h.calls[0][3], { clientId: "web:t1", images: [], history: true, delivery: null, revises: { turn_id: "t-v1" } });
  assert.equal(h.revise(), null);
  assert.equal(h.bubbles[0].el.dataset.verify, undefined);
  const checked = harness({ verify: { turn_id: "t-src", quote: "q" } });
  await checked.send();
  assert.equal(checked.bubbles[0].el.dataset.verify, "1");
});

test("a Revise or a Verify into a running turn: its echo says it queues (the worker holds it for the turn's end)", async () => {
  const revise = harness({ running: true, revise: { turn_id: "t-v1", label: "x" } });
  await revise.send();
  assert.equal(revise.bubbles[0].opts.delivery, "queue");
  const verify = harness({ running: true, verify: { turn_id: "t-src", quote: "q" } });
  await verify.send();
  assert.equal(verify.bubbles[0].opts.delivery, "queue");
  const plain = harness({ running: true });
  await plain.send();
  assert.equal(plain.bubbles[0].opts.delivery, "next_step");
});

test("a refused Revise (409 revise_unavailable): its words in the history, the text and the chip kept", async () => {
  const detail = "this session's worker predates Revise turns; restart this session to use Revise";
  const h = harness({ revise: { turn_id: "t-v1", label: "x" },
                      sendTurn: async () => { throw failure("revise_unavailable", "refused", { error: "revise_unavailable", detail }); } });
  await h.send();
  assert.deepEqual(h.log.find((entry) => entry[0] === "commandBubble"), ["commandBubble", { label: null, line: "hello", text: detail, failed: true }]);
  assert.equal(h.promptEl.value, "hello");
  assert.deepEqual(h.revise(), { turn_id: "t-v1", label: "x" });
  assert.equal(h.toasts.length, 0);
});

test("a participant's refused Revise (403 revise_not_own, 409 revise_overtaken): the server's words, the text and the chip kept", async () => {
  for (const code of ["revise_not_own", "revise_overtaken"]) {
    const detail = `the server's words for ${code}`;
    const h = harness({ revise: { turn_id: "t-v1", label: "x" },
                        sendTurn: async () => { throw failure(code, "refused", { error: code, detail }); } });
    await h.send();
    assert.deepEqual(h.log.find((entry) => entry[0] === "commandBubble"), ["commandBubble", { label: null, line: "hello", text: detail, failed: true }]);
    assert.equal(h.promptEl.value, "hello");
    assert.deepEqual(h.revise(), { turn_id: "t-v1", label: "x" });
    assert.equal(h.toasts.length, 0);
  }
});

test("a Revise turn restored before its ack: its draft is armed again with its line", async () => {
  const h = harness({ revise: { turn_id: "t-v1", label: "x" } });
  h.earlyRestores.set("e1", { origin: { client_id: "web:t1", enqueued_id: "e1" }, prompt: "hello", revises: { turn_id: "t-v1" } });
  await h.send();
  assert.equal(h.promptEl.value, "hello");
  assert.deepEqual(h.revise(), { turn_id: "t-v1" });
});

test("the start page: an idle session with the picked model and choices, then the line as a turn in it", async () => {
  const h = harness({ open: null });
  await h.send();
  assert.deepEqual(h.calls[0], ["create", { dir: "/proj", model: "qwen", preview: "hello", llm_context: undefined, thinking: "high" }]);
  assert.equal(h.calls[1][0], "turn");
  assert.equal(h.calls[1][1], "new1");
  assert.deepEqual(h.log.slice(0, 3), ["clearChoices", "created new1", "select new1"]);
});

test("the start page: a private command as the first line gives the new session no preview", async (t) => {
  document.body.dataset.privateCommands = "/callback";
  t.after(() => { delete document.body.dataset.privateCommands; });
  const previewOf = async (text) => {
    const h = harness({ open: null, text });
    await h.send();
    return [h.calls[0][0], h.calls[0][1].preview];
  };
  assert.deepEqual(await previewOf("/callback http://x?code=1"), ["create", undefined]);
  assert.deepEqual(await previewOf("hello"), ["create", "hello"]);
});

test("the start page: a warning the new conversation couldn't save is a toast that stays; without one, none", async () => {
  const warning = "host 'main' doesn't list model 'x'";
  const h = harness({ open: null, createIdleSession: async () => ({ id: "new1", model_warning: warning, notice_lines: [] }) });
  await h.send();
  assert.deepEqual(h.toasts, [{ text: warning, options: { sticky: true } }]);
  assert.equal(h.calls[1][0], "turn");

  const saved = harness({ open: null, createIdleSession: async () => ({ id: "new1", model_warning: null, notice_lines: [warning] }) });
  await saved.send();
  assert.deepEqual(saved.toasts, []);
});

test("the start page: a failed create is an alert; the line and the choices stay", async () => {
  const h = harness({ open: null, createIdleSession: async () => { throw new Error("no room"); } });
  await h.send();
  assert.deepEqual(h.log, [["alert", "no room"]]);
  assert.equal(h.promptEl.value, "hello");
  assert.equal(h.button.disabled, false);
});

test("the start page: a refused kit is said in the 🧰 list when one was picked, else an alert (config's default)", async () => {
  const refusal = Object.assign(new Error("toolkit.kits.web: bad groups"), { code: "toolkit_refused" });
  const picked = harness({ open: null, toolkitPicked: true, createIdleSession: async () => { throw refusal; } });
  await picked.send();
  assert.deepEqual(picked.log, [["toolkitRefused", "toolkit.kits.web: bad groups"]]);
  const none = harness({ open: null, createIdleSession: async () => { throw refusal; } });
  await none.send();
  assert.deepEqual(none.log, [["toolkitRefused", "toolkit.kits.web: bad groups"], ["alert", "toolkit.kits.web: bad groups"]]);
});

test("the start page's own reply is a notice; nothing is made or sent", async () => {
  const h = harness({ open: null, text: "/help" });
  await h.send();
  assert.equal(h.calls.length, 0);
  assert.deepEqual(h.log[0], ["notice", routeComposerLine("/help", { session: false }).reply]);
  assert.equal(h.cleared(), 1);
});

test("the start page: an offered command sent alone stays in the box with a space, for its words", async () => {
  document.body.dataset.startCommands = JSON.stringify([{ name: "/cap", description: "cap it: /cap 5" }]);
  try {
    const h = harness({ open: null, text: "/cap " });
    await h.send();
    assert.deepEqual([h.calls, h.log[0], h.cleared()], [[], ["notice", "/cap needs something after it here: /cap 5"], 0]);
    assert.equal(h.promptEl.value, "/cap ");
  } finally {
    delete document.body.dataset.startCommands;
  }
});

// In a session the page's own reply (a terminal's /archive, /exit; a typo's
// hint) is a command bubble with the line: nothing goes to the worker.
test("in a session the page's own reply is a command bubble: /archive's words, /modle's hint; nothing is sent", async () => {
  const commands = [{ name: "/model" }, { name: "/recap" }];
  for (const [text, reply] of [["/archive", /^\/archive: use the archive button in the session bar$/],
    ["/exit", /^\/exit: close the tab to leave/], ["/modle", /^Unknown command \/modle\. Did you mean \/model\?/]]) {
    const h = harness({ text, state: { commands } });
    await h.send();
    assert.deepEqual(h.calls, [], text);
    assert.equal(h.bubbles.length, 0, text);
    const bubble = h.log.find((entry) => entry[0] === "commandBubble");
    assert.equal(bubble[1].line, text);
    assert.match(bubble[1].text, reply);
    assert.equal(h.cleared(), 1, text);
  }
  // /recap off is the worker's: a command, not a reply.
  const recap = harness({ text: "/recap off", state: { commands } });
  await recap.send();
  assert.deepEqual(recap.log, [["command", "/recap off"]]);
});

// /stats: the owner's session shows the server's numbers (stats_command.js);
// a participant and the start page get the page's words, and nothing is read.
test("/stats in the owner's session is a bubble with the server's text; a failed read keeps the line", async () => {
  const h = harness({ text: "/stats", running: true });
  await h.send();
  assert.deepEqual(h.calls, [["stats", "s1"]]);
  assert.deepEqual(h.log.filter((entry) => entry[0] === "commandBubble"), [["commandBubble", { label: null, line: "/stats", text: "turns:            2" }]]);
  assert.equal(h.promptEl.value, "");
  assert.equal(h.button.disabled, false);

  const failed = harness({ text: "/stats", readStats: async () => { throw failure("worker_timeout", "no answer in time"); } });
  await failed.send();
  assert.deepEqual(failed.log.filter((entry) => entry[0] === "commandBubble"),
    [["commandBubble", { label: null, line: "/stats", text: "no answer in time", failed: true }]]);
  assert.equal(failed.promptEl.value, "/stats");
  assert.equal(failed.button.disabled, false);
  assert.deepEqual(failed.toasts, []);
});

test("/stats reads nothing for a participant or on the start page: the page's words", async () => {
  const words = "/stats: shows a session's numbers to its owner; open a session first";
  const participant = harness({ text: "/stats", commands: false });
  await participant.send();
  assert.deepEqual(participant.calls, []);
  assert.deepEqual(participant.log, [["commandBubble", { label: null, line: "/stats", text: words }]]);

  const start = harness({ open: null, text: "/stats" });
  await start.send();
  assert.deepEqual(start.calls, []);
  assert.deepEqual(start.log, [["notice", words]]);
});

test("a fresh link's pick in flight goes first; a terminal's session sends nothing", async () => {
  let release;
  const pick = new Promise((resolve) => { release = resolve; });
  const h = harness({ pendingPick: pick });
  const sending = h.send();
  await new Promise((resolve) => setImmediate(resolve));
  assert.equal(h.calls.length, 0);
  release(true);
  await sending;
  assert.equal(h.calls.length, 1);
  const tui = harness({ state: { owner: "tui" } });
  await tui.send();
  assert.equal(tui.calls.length, 0);
});

test("only the sent chips go at the ack: an image added while the send was in flight stays", async () => {
  const sent = { name: "a", file: {} };
  const later = { name: "b", file: {} };
  let h;
  h = harness({ chips: [sent], sendTurn: async () => { h.world.chips = [...h.world.chips, later]; return { enqueued_id: "e1" }; } });
  await h.send();
  assert.deepEqual(h.calls[0], ["upload", "s1", "a"]);
  assert.deepEqual(h.world.chips, [later]);
});

test("a switch while the send is in flight: the ack's follow and restore stay with the session it went to", async () => {
  let h;
  h = harness({ sendTurn: async () => { h.world.selected = "s2"; return { enqueued_id: "e1" }; } });
  h.earlyRestores.set("e1", { origin: { client_id: "web:t1", enqueued_id: "e1" }, prompt: "hello" });
  await h.send();
  assert.ok(!h.log.includes("follow"));
  assert.ok(!h.log.includes("openForVisit"));
  // The restored line comes back into the draft of the session it went to, not the one on view.
  assert.equal(h.realDrafts.text("s1"), "hello");
  assert.equal(h.promptEl.value, "");
});

test("a switch while the send is in flight: the ack empties the draft it went from; the draft typed in the session opened stays", async () => {
  let h;
  h = harness({ chips: [{ name: "a", file: {} }], sendTurn: async () => {
    h.world.selected = "s2";
    h.promptEl.value = "typed in s2";
    h.realDrafts.syncFromView();
    return { enqueued_id: "e1" };
  } });
  await h.send();
  assert.equal(h.promptEl.value, "typed in s2");
  assert.equal(h.realDrafts.text("s1"), "");
  assert.deepEqual(h.realDrafts.chips("s1"), []);
  assert.deepEqual(h.writes(), [["setText", "s1", ""], ["putChips", "s1", []]]);
  h.world.selected = "s1";
  assert.equal(h.promptEl.value, "");
});

test("a switch during the image upload: what follows is the draft it went from too", async () => {
  let h;
  h = harness({ chips: [{ name: "a", file: {} }] });
  const upload = h.calls;
  h.world.selected = "s1";
  const sending = h.send();
  h.world.selected = "s2";
  await sending;
  assert.deepEqual(upload[0], ["upload", "s1", "a"]);
  assert.equal(h.calls.find((c) => c[0] === "turn")[1], "s1");
  assert.equal(h.realDrafts.text("s1"), "");
});

test("an ack naming a command after a switch clears the draft it went from, not the one on view", async () => {
  let h;
  h = harness({ sendTurn: async () => { h.world.selected = "s2"; h.promptEl.value = "mine"; return { command_id: "c1" }; } });
  await h.send();
  assert.equal(h.realDrafts.text("s1"), "");
  assert.equal(h.promptEl.value, "mine");
});

test("the start page: a made session takes the start page's draft, chips too, before the page opens it", async () => {
  const chip = { name: "a", file: {} };
  const h = harness({ open: null, chips: [chip] });
  await h.send();
  assert.deepEqual(h.writes()[0], ["move", "", "new1"]);
  assert.deepEqual(h.seq, ["move  → new1", "select new1"], "the draft moves before the page opens the session");
  assert.deepEqual(h.calls.map((c) => c.slice(0, 3)), [["create", h.calls[0][1]], ["upload", "new1", "a"], ["turn", "new1", "hello"]].map((c) => c.slice(0, 3)));
  assert.equal(h.realDrafts.text(""), "");
  assert.equal(h.realDrafts.text("new1"), "");
  assert.deepEqual(h.realDrafts.chips("new1"), []);
});

test("the start page: a failed create keeps its draft on the start page", async () => {
  const h = harness({ open: null, createIdleSession: async () => { throw new Error("no room"); } });
  await h.send();
  assert.equal(h.realDrafts.text(""), "hello");
  assert.ok(!h.drafts.some(([op]) => op === "move"));
});

test("the line in flight: the saved copy leaves it out until the ack; a failure settles it back", async () => {
  let h;
  let savedMidSend;
  h = harness({ sendTurn: async () => { savedMidSend = localStorage.getItem("chi_composer_draft:s1"); return { enqueued_id: "e1" }; } });
  h.realDrafts.syncFromView();
  assert.equal(localStorage.getItem("chi_composer_draft:s1"), "hello");
  await h.send();
  assert.ok(savedMidSend === null, "a reload right after Send brings back no line already sent");
  assert.ok(localStorage.getItem("chi_composer_draft:s1") === null);
  const failing = harness({ sendTurn: async () => { throw failure("busy"); } });
  failing.realDrafts.syncFromView();
  await failing.send();
  assert.equal(localStorage.getItem("chi_composer_draft:s1"), "hello", "the line not sent is the saved draft again");
  assert.deepEqual(failing.drafts.filter(([op]) => op === "sending" || op === "settle").map((c) => c[0]).slice(0, 2), ["sending", "settle"]);
});

test("a turn restored before its ack: its line back in the composer, which opens", async () => {
  const h = harness();
  h.earlyRestores.set("e1", { origin: { client_id: "web:t1", enqueued_id: "e1" }, prompt: "hello" });
  await h.send();
  assert.equal(h.promptEl.value, "hello");
  assert.ok(h.log.includes("openForVisit"));
  assert.equal(h.earlyRestores.size, 0);
});

test("a turn restored before its ack while an older prompt is on view: its line goes under the person's own draft", async () => {
  let own = null;
  const h = harness({ text: "hello", leaveHistory: () => own, sendTurn: async () => {
    h.earlyRestores.set("e1", { prompt: "hello", origin: { client_id: "web:t1", enqueued_id: "e1" } });
    h.promptEl.value = "old prompt";
    own = "my draft";
    return { enqueued_id: "e1" };
  } });
  await h.send();
  assert.equal(h.promptEl.value, "my draft\nhello");
});

test("a Verify turn restored before its ack: its claim is armed again with its line", async () => {
  const anchor = { turn_id: "t-src", quote: "the cache key" };
  const h = harness({ verify: anchor });
  h.earlyRestores.set("e1", { origin: { client_id: "web:t1", enqueued_id: "e1" }, prompt: "hello", verify: anchor });
  await h.send();
  assert.equal(h.promptEl.value, "hello");
  assert.deepEqual(h.verify(), anchor);
});

test("an ack naming a command: the echo goes, the composer is cleared, no prompt bubble stays", async () => {
  const h = harness({ sendTurn: async () => ({ command_id: "c1" }) });
  await h.send();
  assert.ok(h.bubbles[0].el.parentNode === null);
  assert.equal(h.cleared(), 1);
  assert.deepEqual(h.log, ["follow", "focus"]);
});

test("an ack naming a command keeps the text typed since the send", async () => {
  const h = harness({ text: "/newer thing", sendTurn: async () => { h.promptEl.value = "typed since"; return { command_id: "c1" }; } });
  await h.send();
  assert.equal(h.promptEl.value, "typed since");
});

test("errors: a terminal took the session; elsewhere it is a toast", async () => {
  const h = harness({ sendTurn: async () => { throw failure("owned_by_tui"); } });
  h.earlyRestores.set("old", {});
  await h.send();
  assert.ok(h.bubbles[0].el.parentNode === null);
  assert.equal(h.earlyRestores.size, 0);
  assert.equal(h.world.state.owner, "tui");
  assert.ok(h.log.includes("composerMode"));
  assert.ok(h.log.includes("infoBar"), "the bar follows the owner too (its continue and stop, the title's ✎)");
  assert.equal(h.button.disabled, true);
  assert.equal(h.promptEl.value, "hello");
  let away;
  away = harness({ sendTurn: async () => { away.world.selected = "s2"; throw failure("owned_by_tui"); } });
  await away.send();
  assert.equal(away.toasts.length, 1);
  assert.match(away.toasts[0].text, /send to s1/);
  assert.equal(away.toasts[0].options.sticky, true);
});

test("errors: a deleted session goes to the start page; a /queue to a worker that can't queue is a failed bubble", async () => {
  const gone = harness({ sendTurn: async () => { throw failure("not_found"); } });
  await gone.send();
  assert.ok(gone.log.includes("gone s1 not_found"));
  const queue = harness({ sendTurn: async () => { throw failure("delivery_unavailable", "x", { detail: "can't queue" }); } });
  await queue.send();
  assert.deepEqual(queue.log.find((l) => l[0] === "commandBubble"),
                   ["commandBubble", { label: null, line: "hello", text: "can't queue", failed: true }]);
});

test("errors: a not-found send away from the open session moves its line to the start draft and toasts", async () => {
  let gone;
  gone = harness({ sendTurn: async () => {
    gone.world.selected = "s2";
    throw failure("not_found");
  } });
  await gone.send();
  assert.ok(gone.writes().some(([op, from, to]) => op === "move" && from === "s1" && to === ""));
  assert.equal(gone.realDrafts.text("s1"), "");
  assert.equal(gone.realDrafts.text(""), "hello");
  assert.equal(gone.log.includes("gone s1 not_found"), false);
  assert.equal(gone.toasts[0].text, "Session s1 is gone; your message is in the new-session draft");
  assert.equal(gone.toasts[0].options.sticky, true);
});

test("errors: anything else is a sticky toast; the line stays in the composer", async () => {
  const h = harness({ sendTurn: async () => { throw failure("boom", "server down"); } });
  await h.send();
  assert.equal(h.toasts.length, 1);
  assert.match(h.toasts[0].text, /server down/);
  assert.equal(h.promptEl.value, "hello");
});

// A participant's send with the owner's participants bundle not installed: chi web's 503 no_audience (sharing off).
// No special UI: the server's words in the sticky toast, the line kept for when the owner turns sharing back on.
test("errors: a participant's send refused as no_audience (503, sharing off) toasts the server's words; the line stays", async () => {
  const words = "sharing is off on this session owner's chi: ask them to turn it back on";
  const off = Object.assign(new Error(words), { status: 503, code: "no_audience", body: { error: "no_audience", detail: words } });
  const h = harness({ sendTurn: async () => { throw off; } });
  await h.send();
  assert.deepEqual(h.toasts.map((t) => [t.text, t.options.sticky]), [[`Can't send: ${words}`, true]]);
  assert.equal(h.promptEl.value, "hello");
});

// An unattended update restarts chi web under an open page: for a few seconds a request fails (the connection
// is refused, or a proxy answers its bare 502). The page keeps its draft; a Send then must fail where the owner
// sees it, with the text still in the composer so the same Send works once chi web is back.
test("a Send while chi web restarts fails visibly (a refused connection, a proxy's 502) and keeps the text; the retry works", async () => {
  for (const down of [
    () => Promise.reject(new TypeError("Failed to fetch")),
    () => Promise.resolve({ ok: false, status: 502, statusText: "Bad Gateway", redirected: false, type: "basic",
                            headers: { get: () => "text/plain" }, json: async () => { throw new SyntaxError("not json"); } }),
  ]) {
    let up = false;
    const fetchImpl = async (path) => {
      if (!up) return down();
      assert.match(path, /\/api\/sessions\/s1\/turn$/);
      return { ok: true, status: 202, redirected: false, headers: { get: () => "application/json" },
               json: async () => ({ enqueued_id: "e1" }) };
    };
    const h = harness({ text: "keep me", sendTurn: (id, prompt, opts) => sendTurnRequest(id, prompt, { ...opts, fetchImpl }) });

    await h.send();

    assert.equal(h.toasts.length, 1, "one visible error");
    assert.equal(h.toasts[0].options.sticky, true);
    assert.match(h.toasts[0].text, /^Can't send: (Failed to fetch|Bad Gateway \(502\))$/);
    assert.equal(h.promptEl.value, "keep me", "the composer keeps the text");
    assert.equal(h.bubbles[0].el.isConnected, false, "the echo of a line that never went is gone");
    assert.equal(h.button.disabled, false, "Send can be pressed again");
    assert.equal(h.cleared(), 0);
    assert.equal(h.log.includes("follow"), false);

    up = true; // chi web is back
    await h.send();
    assert.equal(h.toasts.length, 1, "no second error");
    assert.equal(h.promptEl.value, "", "the retried line went, and the composer let go of it");
    assert.deepEqual(h.log.filter((entry) => entry === "follow"), ["follow"]);
  }
});

test("into a running turn the echo says its delivery; a line with images waits for the turn's end", async () => {
  const h = harness({ running: true });
  await h.send({ delivery: "cut" });
  assert.equal(h.bubbles[0].opts.delivery, "cut");
  assert.equal(h.calls[0][3].delivery, "cut");
  const img = harness({ running: true, chips: [{ name: "a", file: {} }] });
  await img.send();
  assert.equal(img.bubbles[0].opts.delivery, "queue");
});

test("a viewer without session commands: a /command or ! line goes as a turn, the worker decides", async () => {
  for (const text of ["/model qwen", "!ls"]) {
    const h = harness({ text, state: { commands: [{ name: "/model" }] }, commands: false });
    await h.send();
    assert.deepEqual(h.calls, [["turn", "s1", text, { clientId: "web:t1", images: [], history: true, delivery: null }]], text);
    assert.equal(h.log.some((entry) => entry[0] === "command"), false, text);
  }
});

// ── The drafts: every read and write by the key the send started in ───────

test("drafts: the line and chips are read from the open session's draft; the ack writes that draft", async () => {
  const h = harness({ chips: [{ name: "a", file: {} }] });
  await h.send();
  assert.ok(h.drafts.some(([op, key]) => op === "text" && key === "s1"));
  assert.ok(h.drafts.filter(([op]) => op === "text" || op === "chips").every(([, key]) => key === "s1"));
  assert.deepEqual(h.writes(), [["setText", "s1", ""], ["putChips", "s1", []]]);
});

test("drafts: a switch during the send leaves the ack's writes with the session it went to", async () => {
  let h;
  h = harness({ sendTurn: async () => { h.world.selected = "s2"; return { enqueued_id: "e1" }; } });
  await h.send();
  assert.deepEqual(h.writes(), [["setText", "s1", ""], ["putChips", "s1", []]]);
});

test("drafts: an ack naming a command clears the draft it was sent from", async () => {
  let h;
  h = harness({ sendTurn: async () => { h.world.selected = "s2"; return { command_id: "c1" }; } });
  await h.send();
  assert.deepEqual(h.writes(), [["clear", "s1"]]);
});

test("drafts: the start page's reply clears the start page's draft", async () => {
  const h = harness({ open: null, text: "/help" });
  await h.send();
  assert.deepEqual(h.writes(), [["clear", ""]]);
});

// r2 B4: the draft is the one open when Send was pressed, not the one open
// once a fresh link's pick (its /model) is taken.
test("a switch while the fresh link's pick is in flight: the line and chips are read from and cleared in the draft Send was pressed in", async () => {
  let release;
  const pick = new Promise((resolve) => { release = resolve; });
  const chip = { name: "a", file: {} };
  const h = harness({ pendingPick: pick, chips: [chip], text: "from s1" });
  const sending = h.send();
  h.world.selected = "s2";
  h.promptEl.value = "typed in s2";
  h.realDrafts.syncFromView();
  release(true);
  await sending;
  assert.deepEqual(h.calls.map((c) => c.slice(0, 3)), [["upload", "s1", "a"], ["turn", "s1", "from s1"]]);
  assert.equal(h.realDrafts.text("s1"), "");
  assert.deepEqual(h.realDrafts.chips("s1"), []);
  assert.equal(h.promptEl.value, "typed in s2");
  assert.ok(h.drafts.filter(([op]) => op === "text" || op === "chips").every(([, key]) => key === "s1"));
});

test("a line chi web took is told of once its draft is empty: into the open session, a new one, as a command; a refused one isn't", async () => {
  const h = harness({ text: "hello" });
  await h.send();
  assert.deepEqual(h.taken, ["s1, no draft"]);
  const first = harness({ open: null, text: "hello" });
  await first.send();
  assert.deepEqual(first.taken, ["new1, no draft"]);

  const command = harness({ text: "hello", sendTurn: async () => ({ command_id: "c1" }) });
  await command.send();
  assert.deepEqual(command.taken, ["s1, no draft"]);

  const refused = harness({ text: "hello", sendTurn: async () => { throw new Error("no"); } });
  await refused.send();
  assert.deepEqual(refused.taken, []);
});

// ── Enter pressed again while a send waits ───────────────────────────────

const later = () => { let go; const wait = new Promise((resolve) => { go = resolve; }); return { wait, go }; };
const ticks = () => new Promise((resolve) => setImmediate(resolve));
const names = (calls) => calls.map(([what, to]) => (what === "create" ? what : `${what} ${to}`));

test("the start page: Enter again while the create waits, or while the page opens the session, makes one session and one turn", async () => {
  const create = later();
  const open = later();
  const h = harness({ open: null, createIdleSession: async () => { await create.wait; return { id: "new1" }; }, opened: () => open.wait });
  const first = h.send();
  await h.send();
  assert.deepEqual(names(h.calls), ["create"]);
  create.go();
  await ticks();
  assert.equal(h.world.selected, "new1");
  assert.equal(h.promptEl.value, "hello", "the new session's box still holds the line");
  await h.send();
  assert.deepEqual(names(h.calls), ["create"], "Enter in the new session while it opens");
  open.go();
  await first;
  assert.deepEqual(names(h.calls), ["create", "turn new1"]);
});

test("the start page: a command as the first line, Enter again while the session opens: it runs once", async () => {
  const open = later();
  const h = harness({ open: null, text: "!ls", opened: () => open.wait });
  const first = h.send();
  await ticks();
  await h.send();
  open.go();
  await first;
  assert.deepEqual(h.log.filter(([what]) => what === "command"), [["command", "!ls"]]);
});

test("the start page: Enter twice while a link's pick is in flight makes one session", async () => {
  const pick = later();
  const h = harness({ open: null, pendingPick: pick.wait });
  const sends = [h.send(), h.send()];
  pick.go(true);
  await Promise.all(sends);
  assert.deepEqual(names(h.calls), ["create", "turn new1"]);
});

test("the start page: another message while the first one's session is made is not sent, and a toast says so; the same text says nothing", async () => {
  const create = later();
  const h = harness({ open: null, createIdleSession: async () => { await create.wait; return { id: "new1" }; } });
  const first = h.send();
  await ticks();
  await h.send();
  h.promptEl.value = " ";
  await h.send();
  assert.deepEqual(h.toasts, [], "the same line, an empty box");
  h.promptEl.value = "a second message";
  await h.send();
  assert.deepEqual(h.toasts.map((t) => t.text), ["Your first message is still starting its session. This one was not sent; it stays in the box."]);
  create.go();
  await first;
  assert.deepEqual(names(h.calls), ["create", "turn new1"]);
  assert.equal(h.calls[1][2], "hello");
  assert.equal(h.promptEl.value, "a second message");
});

test("the start page: text changed while a link's pick is awaited is the text that goes, so a second Enter says nothing", async () => {
  const pick = later();
  const h = harness({ open: null, pendingPick: pick.wait });
  const first = h.send();
  h.promptEl.value = "changed";
  await h.send();
  pick.go(true);
  await first;
  assert.deepEqual([h.toasts, h.calls.at(-1)[2]], [[], "changed"]);
});

test("a command is handed on with the text it was typed as, not what the box holds once its session is there", async () => {
  const create = later();
  const h = harness({ open: null, text: "!ls ", createIdleSession: async () => { await create.wait; return { id: "new1" }; } });
  const first = h.send();
  await ticks();
  h.promptEl.value = "typed meanwhile";
  create.go();
  await first;
  assert.deepEqual([h.log.filter(([what]) => what === "command"), h.typedLines], [[["command", "!ls"]], ["!ls"]]);
  assert.equal(h.realDrafts.text("new1"), "typed meanwhile");
});

test("the start page sends again after a refused create, a failed open, an empty line and its own reply", async () => {
  let refuse = true;
  const refused = harness({ open: null, createIdleSession: async () => { if (refuse) throw new Error("no room"); return { id: "new1" }; } });
  await refused.send();
  refuse = false;
  await refused.send();
  assert.deepEqual(names(refused.calls), ["create", "create", "turn new1"]);

  let broken = true;
  const failed = harness({ open: null, opened: async () => { if (broken) throw new Error("no page"); } });
  await failed.send();
  broken = false;
  assert.equal(failed.promptEl.value, "hello", "the line is the new session's draft");
  await failed.send();
  assert.deepEqual(names(failed.calls), ["create", "turn new1"]);

  const typed = harness({ open: null, text: "  " });
  await typed.send();
  typed.promptEl.value = "/help";
  await typed.send();
  typed.promptEl.value = "hello";
  await typed.send();
  assert.deepEqual(names(typed.calls), ["create", "turn new1"]);
});

test("while a create waits, a line in an open session goes; the create's end leaves a terminal's session without a Send", async () => {
  const create = later();
  const h = harness({ open: null, createIdleSession: async () => { await create.wait; throw new Error("no room"); } });
  const first = h.send();
  h.world.selected = "s2";
  h.promptEl.value = "for s2";
  await h.send();
  assert.deepEqual(names(h.calls), ["create", "turn s2"]);
  h.world.state = { owner: "tui", commands: [] };
  create.go();
  await first;
  assert.equal(h.button.disabled, true);
});

test("a line in flight in one session stays guarded after a send in another", async () => {
  const slow = later();
  const h = harness({ sendTurn: async (id) => { if (id === "s1") await slow.wait; return { enqueued_id: `e-${id}` }; } });
  const first = h.send();
  h.world.selected = "s2";
  h.promptEl.value = "for s2";
  await h.send();
  h.world.selected = "s1";
  assert.equal(h.promptEl.value, "hello");
  await h.send();
  assert.deepEqual(names(h.calls), ["turn s1", "turn s2"]);
  slow.go();
  await first;
});

// ── The page went elsewhere before the line did ──────────────────────────

// The start page's send whose create answers with s2 on view, a draft typed there.
async function leftBehind(opts = {}) {
  const create = later();
  const h = harness({ open: null, createIdleSession: async () => { await create.wait; return { id: "new1" }; }, ...opts });
  const sending = h.send();
  h.world.selected = "s2";
  h.world.state = { owner: "worker", commands: [{ name: "/model" }], firstPreview: null };
  h.promptEl.value = "typed in s2";
  h.realDrafts.syncFromView();
  h.arm({ verify: { turn_id: "t2", quote: "q" }, revise: { turn_id: "t2", label: "x" } });
  create.go();
  await sending;
  return h;
}

test("another session opened while the create waits: the line goes to the new one, the page stays, a toast opens it", async () => {
  const h = await leftBehind({ running: true, chips: [{ name: "a", file: {} }] });
  assert.equal(h.world.selected, "s2", "no jump");
  assert.deepEqual(names(h.calls), ["create", "upload new1", "turn new1"]);
  assert.deepEqual(h.calls[2].slice(2), ["hello", { clientId: "web:t1", images: [{ file: "a.png", name: "a" }], history: true, delivery: null }],
    "nothing of s2 goes along: its Verify, its Revise, its running turn's delivery");
  assert.deepEqual([h.promptEl.value, h.realDrafts.text("new1"), h.realDrafts.text("")], ["typed in s2", "", ""]);
  assert.deepEqual([h.bubbles.length, h.store.current.firstPreview], [0, null], "no bubble in s2, its name its own");
  assert.deepEqual([h.verify().turn_id, h.revise().turn_id], ["t2", "t2"], "what is armed in s2 stays");
  assert.ok(!h.log.includes("focus") && !h.log.includes("follow"));
  assert.deepEqual(h.toasts.map((t) => t.text), ["Sent to the new session new1"]);
  assert.equal(h.actions[0].label, "Open");
  h.actions[0].run();
  assert.equal(h.world.selected, "new1");
});

test("another session opened while the new one opens: the same, the line stays with the new one", async () => {
  let h;
  h = harness({ open: null, opened: async () => { h.world.selected = "s2"; h.promptEl.value = "typed in s2"; } });
  await h.send();
  assert.deepEqual(names(h.calls), ["create", "turn new1"]);
  assert.deepEqual([h.bubbles.length, h.promptEl.value, h.toasts.length], [0, "typed in s2", 1]);
});

test("a command as the first line, the page elsewhere: it goes to the new session as a turn, the server runs it", async () => {
  for (const text of ["/model qwen", "!ls"]) {
    const h = await leftBehind({ text, sendTurn: async () => ({ command_id: "c1" }) });
    assert.deepEqual(h.calls.slice(1).map((c) => c.slice(0, 3)), [["turn", "new1", text]]);
    assert.deepEqual([h.commandsTo, h.realDrafts.text("new1"), h.promptEl.value], [[], "", "typed in s2"], text);
    assert.deepEqual(h.taken, ["new1, no draft"]);
  }
});

test("a send that fails with its session not on view: the line is that session's draft, a toast says so and opens it", async () => {
  const h = await leftBehind({ sendTurn: async () => { throw failure("boom", "server down"); } });
  assert.deepEqual([h.realDrafts.text("new1"), h.promptEl.value], ["hello", "typed in s2"]);
  assert.deepEqual(h.toasts, [{ text: "Can't send to new1: server down (your message is in its draft)", options: { sticky: true } }]);
  assert.equal(h.actions[0].label, "Open");
  assert.equal(h.world.state.owner, "worker");
});

test("a switch during the image upload: the turn carries what was armed where it was sent, not the other session's", async () => {
  const own = { turn_id: "t1", quote: "mine" };
  const h = harness({ chips: [{ name: "a", file: {} }], verify: own });
  const sending = h.send();
  h.world.selected = "s2";
  h.arm({ verify: { turn_id: "t2", quote: "other" }, revise: { turn_id: "t2", label: "x" } });
  await sending;
  const [, to, , opts] = h.calls.find(([what]) => what === "turn");
  assert.deepEqual([to, opts.verify, opts.revises], ["s1", own, undefined]);
  assert.equal(h.verify().turn_id, "t2");
});

test("a switch while a link's pick is in flight: a command goes to the session it was typed in, by that one's list", async () => {
  const pick = later();
  const h = harness({ text: "/recap off", state: { commands: [{ name: "/recap" }] }, pendingPick: pick.wait });
  const sending = h.send();
  h.world.selected = "s2";
  h.world.state = { owner: "worker", commands: [] };
  pick.go(true);
  await sending;
  assert.deepEqual([h.commandsTo, h.calls], [["s1"], []]);
});

// ── The page ends while a send waits ─────────────────────────────────────

const savedDraft = (id) => localStorage.getItem(`chi_composer_draft:${id}`);

const unanswered = () => Object.keys(localStorage).filter((key) => key.startsWith("chi_unanswered:")).map((key) => JSON.parse(localStorage.getItem(key)));

test("a reload while the send waits: the browser cuts it, and the line is kept to be sent again, not as a draft", async () => {
  let h;
  h = harness({ sendTurn: async () => { h.win.dispatchEvent(new Event("pagehide")); throw new TypeError("Failed to fetch"); } });
  h.realDrafts.syncFromView();
  await h.send();
  assert.ok(savedDraft("s1") === null, "the next load's box is empty");
  const [{ at: _at, ...entry }] = unanswered();
  assert.deepEqual(entry, { id: h.sendIds[0], session: "s1", who: "owner", kind: "turn", send: "hello", line: "hello",
                            request: { images: [], history: true, delivery: null } });
  h.win.dispatchEvent(new Event("pageshow"));
  assert.equal(h.promptEl.value, "hello", "back from the bfcache: still in the box");
  await h.send();
  assert.equal(h.sendIds[1], h.sendIds[0], "Enter there is the same send");
});

test("a send with no answer on a page that stays, and a 503: Enter again has the same id; an edit, an answer: a new one", async () => {
  const answers = [() => { throw new TypeError("Failed to fetch"); }, () => { throw Object.assign(failure("not_live"), { status: 503 }); }, () => ({ enqueued_id: "e1" })];
  const h = harness({ sendTurn: async () => answers.shift()() });
  await h.send();
  await h.send();
  assert.equal(unanswered().length, 0, "the line is the draft's");
  h.promptEl.value = "hello ";
  h.realDrafts.syncFromView();
  await h.send();
  assert.equal(new Set(h.sendIds).size, 1);
  answers.push(() => ({ enqueued_id: "e2" }), () => { throw failure("boom"); }, () => ({ enqueued_id: "e3" }));
  h.realDrafts.setText("s1", "hello");
  await h.send();
  h.realDrafts.setText("s1", "hello again");
  await h.send();
  h.realDrafts.setText("s1", "hello again!");
  h.realDrafts.setText("s1", "hello again");
  await h.send();
  assert.equal(new Set(h.sendIds).size, 4, "typed again, the same words are a new line");
});

test("chi had the line already: the echo goes, the box empties, the session is read again", async () => {
  for (const state of ["queued", "running", "done"]) {
    const h = harness({ sendTurn: async () => ({ enqueued_id: "e1", known: true, state }) });
    await h.send();
    assert.ok(!h.bubbles[0].el.isConnected && !h.bubbles[0].el.parentElement, state);
    assert.deepEqual([h.promptEl.value, h.log.includes("resync"), h.log.includes("follow")], ["", true, false], state);
    assert.ok(h.sentIds.has("e1"));
  }
});

test("chi had it and it didn't get through (taken back, failed): the text and what is armed stay, said, for a new id", async () => {
  for (const [state, words] of [["removed", /taken back/], ["failed", /had it already and it failed/]]) {
    const anchor = { turn_id: "t", quote: "q" };
    const h = harness({ verify: anchor, sendTurn: async () => ({ enqueued_id: "e1", known: true, state }) });
    await h.send();
    assert.deepEqual([h.promptEl.value, h.verify()], ["hello", anchor]);
    assert.match(h.toasts[0].text, words);
    assert.equal(h.historyEl?.children?.length ?? 0, 0);
    await h.send();
    assert.notEqual(h.sendIds[0], h.sendIds[1]);
  }
});

test("another Verify or Revise with the same text is another line", async () => {
  const h = harness({ sendTurn: async () => { throw failure("boom"); } });
  await h.send();
  h.arm({ verify: { turn_id: "t", quote: "q" }, revise: null });
  await h.send();
  await h.send();
  h.arm({ verify: null, revise: { turn_id: "t", label: "L" } });
  await h.send();
  assert.deepEqual([h.sendIds[1] === h.sendIds[2], new Set(h.sendIds).size], [true, 3]);
});

test("the server's own refusal as the page goes is a failed send: the line is the draft", async () => {
  let h;
  h = harness({ sendTurn: async () => { h.win.dispatchEvent(new Event("pagehide")); throw failure("boom"); } });
  await h.send();
  assert.equal(savedDraft("s1"), "hello");
});

test("the page ends while an image uploads: the turn was never sent, so the line stays the draft", async () => {
  const upload = later();
  const h = harness({ chips: [{ name: "a", file: {} }], uploading: () => upload.wait });
  h.realDrafts.syncFromView();
  const sending = h.send();
  await ticks();
  assert.equal(savedDraft("s1"), "hello");
  upload.go();
  await sending;
  assert.ok(savedDraft("s1") === null);
});

test("a failed line under what was typed meanwhile: the notice says chi may have it, unless it surely hasn't", async () => {
  const typedOver = async (error, over = {}) => {
    const h = harness({ text: "hello", sendTurn: async () => { h.promptEl.value = "since"; throw error; }, ...over });
    await h.send();
    return [h.promptEl.value, h.toasts.at(-1).text];
  };
  const down = Object.assign(new Error("no word yet (sent again unchanged, it won't run twice)"), { status: 504 });
  assert.deepEqual(await typedOver(down), ["since\nhello",
    "Your message is back in its draft, with the text that was there. chi may already have it: check the session before you send it"]);
  assert.deepEqual(await typedOver(Object.assign(new Error("bad line"), { status: 400 })), ["since\nhello", "Can't send: bad line"]);
  const upload = harness({ text: "look", chips: [{ name: "a", file: {}, src: "blob:a" }], uploading: async () => { upload.promptEl.value = "since"; throw new Error("no network"); } });
  await upload.send();
  assert.deepEqual([upload.promptEl.value, upload.world.chips.length, upload.toasts.at(-1).text], ["since\nlook", 1, "Can't send: no network"]);
  const elsewhere = harness({ text: "hello", sendTurn: async () => { elsewhere.promptEl.value = "since"; elsewhere.world.selected = "s2"; throw down; } });
  await elsewhere.send();
  assert.match(elsewhere.toasts.at(-1).text, /^Your message to s1 is back in its draft, with/);
  assert.deepEqual([elsewhere.promptEl.value, elsewhere.realDrafts.text("s1")], ["", "since\nhello"]);
});

test("chi had the line and it didn't get through: back under what was typed meanwhile", async () => {
  const h = harness({ text: "hello", sendTurn: async () => { h.promptEl.value = "since"; return { known: true, state: "failed" }; } });
  await h.send();
  assert.equal(h.promptEl.value, "since\nhello");
  assert.match(h.toasts.at(-1).text, /it failed\. Enter sends it again/);
});

test("a session deleted while its line waits: the start page's draft has the line once", async () => {
  const gone = Object.assign(new Error("not found"), { status: 404, code: "not_found" });
  const h = harness({ text: "hello", sendTurn: async () => { h.realDrafts.move("s1", ""); h.world.selected = null; throw gone; } });
  await h.send();
  assert.equal(h.promptEl.value, "hello");
  assert.match(h.toasts.at(-1).text, /^Session s1 is gone\. Your message moved with its draft$/);
});
