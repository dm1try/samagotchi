import test from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { createComposerCommands, routeComposerLine, routeSessionLine } from "../../../lib/samagotchi/web/public/composer.js";
import { START_PAGE_WORDS, STEP_LIMIT_WORDS } from "../../../lib/samagotchi/web/public/continue_line.js";
import { STEER_CHOICE_USAGE, webLocalReply } from "../../../lib/samagotchi/web/public/commands.js";

const COMMANDS = [{ name: "/model" }, { name: "/more" }, { name: "/help" }];
const inSession = (extra = {}) => ({ session: true, running: false, commands: COMMANDS, ...extra });
const onStart = (extra = {}) => ({ session: false, running: false, commands: [], ...extra });

// ── The routing table ────────────────────────────────────────────────────

test("a plain message is a turn, with no delivery", () => {
  assert.deepEqual(routeComposerLine("hello", inSession()), { send: "hello", delivery: null });
  assert.deepEqual(routeComposerLine("hello", inSession({ running: true })), { send: "hello", delivery: null });
});

test("an unknown /word with more after it, or a path, is a prompt", () => {
  assert.deepEqual(routeComposerLine("/foo bar", inSession()), { send: "/foo bar", delivery: null });
  assert.deepEqual(routeComposerLine("/usr/bin/env", inSession()), { send: "/usr/bin/env", delivery: null });
});

test("/cut TEXT during a turn is TEXT sent as a cut", () => {
  assert.deepEqual(routeComposerLine("/cut stop that", inSession({ running: true })), { send: "stop that", delivery: "cut" });
});

test("/cut and /queue TEXT with no turn running are TEXT as a normal turn", () => {
  assert.deepEqual(routeComposerLine("/cut now this", inSession()), { send: "now this", delivery: null });
  assert.deepEqual(routeComposerLine("/queue later", inSession()), { send: "later", delivery: null });
});

test("/queue TEXT during a turn is TEXT queued for after the turn", () => {
  assert.deepEqual(routeComposerLine("/queue later", inSession({ running: true })), { send: "later", delivery: "queue" });
});

test("a bare /cut or /queue is the usage line", () => {
  assert.deepEqual(routeComposerLine("/cut", inSession({ running: true })), { reply: STEER_CHOICE_USAGE, line: "/cut" });
  assert.deepEqual(routeComposerLine("/queue  ", onStart()), { reply: STEER_CHOICE_USAGE, line: "/queue  " });
});

test("/cut's text is routed on: a cut to a command runs the command", () => {
  assert.deepEqual(routeComposerLine("/cut /model x", inSession()), { command: "/model x" });
});

test("a session command by the session's list is a command, alone or with arguments", () => {
  assert.deepEqual(routeComposerLine("/model", inSession()), { command: "/model" });
  assert.deepEqual(routeComposerLine("/more no, enough", inSession({ running: true })), { command: "/more no, enough" });
});

test("a !cmd line is a command, with or without a space; a bare ! is a prompt", () => {
  assert.deepEqual(routeComposerLine("!ls -la", inSession()), { command: "!ls -la" });
  assert.deepEqual(routeComposerLine("! git status", inSession()), { command: "! git status" });
  assert.deepEqual(routeComposerLine("!", inSession()), { send: "!", delivery: null });
});

test("a terminal's own command gets the page's reply, never sent", () => {
  assert.deepEqual(routeComposerLine("/stats", inSession()), { reply: webLocalReply("/stats"), line: "/stats" });
  assert.deepEqual(routeComposerLine("/exit now", inSession()), { reply: webLocalReply("/exit"), line: "/exit now" });
});

test("the bare /recap gets the page's reply; /recap with words goes to the worker", () => {
  const commands = [{ name: "/recap", local: true }, { name: "/recap" }];
  assert.deepEqual(routeComposerLine("/recap", inSession({ commands })), { reply: webLocalReply("/recap"), line: "/recap" });
  assert.deepEqual(routeComposerLine("/recap off", inSession({ commands })), { command: "/recap off" });
  assert.equal(webLocalReply("/recap on"), null);
  assert.equal(webLocalReply("/stats please"), webLocalReply("/stats"));
});

test("a typo of a command gets the hint, not a turn", () => {
  const route = routeComposerLine("/modle", inSession());
  assert.equal(route.line, "/modle");
  assert.match(route.reply, /^Unknown command \/modle\. Did you mean \/model\?/);
});

test("with images a line is a message: no command, reply or hint", () => {
  for (const text of ["/model", "!ls", "/stats", "/modle"]) {
    assert.deepEqual(routeComposerLine(text, inSession({ images: 1 })), { send: text, delivery: null }, text);
  }
});

test("/continue TASK continues the session with TASK, as typed inside; only a bare yes or no is the step limit's line, kept in the box", () => {
  assert.deepEqual(routeComposerLine("/continue", inSession()), { continues: true, send: "" });
  assert.deepEqual(routeComposerLine("/continue fix  it\n\n  - a", inSession({ running: true })), { continues: true, send: "fix  it\n\n  - a" });
  assert.deepEqual(routeComposerLine("/continue yes, and the login", inSession()), { continues: true, send: "yes, and the login" });
  for (const line of ["/continue yes", "/continue No", "/continue y"]) {
    assert.deepEqual(routeComposerLine(line, inSession()), { reply: STEP_LIMIT_WORDS, line, keep: line });
  }
  assert.deepEqual(routeComposerLine("/continue fix it", onStart()), { reply: START_PAGE_WORDS, line: "/continue fix it", keep: "/continue fix it" });
});

// ── The golden table, shared with ComposerRoute (rspec) ─────────────────

// spec/fixtures/composer_routes.json: each row through routeComposerLine in
// a session, its answer as ComposerRoute's kind. text is compared trimmed
// (the page sends the line as typed; the terminals strip it); local is
// Ruby's only.
const GOLDEN = JSON.parse(readFileSync(new URL("../../fixtures/composer_routes.json", import.meta.url), "utf8"));

function routeKind(route) {
  // text: as Ruby's route has it, the whole line.
  if (route.continues) return { kind: "local", text: `/continue ${route.send}`.trim(), delivery: null };
  if (route.reply === STEP_LIMIT_WORDS) return { kind: "local", text: route.line, delivery: null };
  if (route.reply !== undefined) {
    if (route.reply === STEER_CHOICE_USAGE) return { kind: "usage", delivery: null };
    const kind = webLocalReply(route.line) ? "local" : "typo";
    return { kind, text: route.line.trim(), delivery: null };
  }
  if (route.command !== undefined) return { kind: "command", text: route.command.trim(), delivery: null };
  const text = route.send.trim();
  if (route.delivery) return { kind: "deliver", text, delivery: route.delivery };
  return { kind: text ? "prompt" : "empty", text, delivery: null };
}

test("the golden table: a line in a session goes where the terminals send it", () => {
  for (const row of GOLDEN.rows) {
    const expected = row.web || row.expect;
    const got = routeKind(routeComposerLine(row.text, {
      session: true, running: row.running, images: row.images || 0,
      commands: (row.commands || GOLDEN.commands).map((name) => ({ name })),
    }));
    const label = `${JSON.stringify(row.text)} running: ${row.running}`;
    assert.equal(got.kind, expected.kind, label);
    if ("text" in expected) assert.equal(got.text, expected.text, label);
    assert.equal(got.delivery, expected.delivery ?? null, label);
  }
});

// ── The start page ───────────────────────────────────────────────────────

test("the start page makes a session for a message, with the text routed again in it", () => {
  assert.deepEqual(routeComposerLine("hello", onStart()), { create: true, send: "hello", delivery: null });
  assert.deepEqual(routeComposerLine("!ls", onStart()), { create: true, send: "!ls", delivery: null });
  // No turn runs on the start page: /cut TEXT is TEXT.
  assert.deepEqual(routeComposerLine("/cut hi", onStart({ running: true })), { create: true, send: "hi", delivery: null });
});

test("the start page answers its own commands and any lone /word without a session", () => {
  assert.deepEqual(routeComposerLine("/stats", onStart()), { reply: webLocalReply("/stats"), line: "/stats" });
  assert.match(routeComposerLine("/mcp", onStart()).reply, /^No session is open, so chi can't tell whether \/mcp is a command\./);
  assert.deepEqual(routeComposerLine("/cap 5", onStart()), { create: true, send: "/cap 5", delivery: null });
  assert.deepEqual(routeComposerLine("/stats", onStart({ images: 2 })), { create: true, send: "/stats", delivery: null });
});

test("routeSessionLine routes the created session's line by its commands", () => {
  assert.deepEqual(routeSessionLine("/model", { commands: COMMANDS }), { command: "/model" });
  assert.deepEqual(routeSessionLine("!ls", { commands: [] }), { command: "!ls" });
  assert.deepEqual(routeSessionLine("hi", { commands: COMMANDS, delivery: "cut" }), { send: "hi", delivery: "cut" });
});

// ── Commands sent from the composer and from controls ────────────────────

// +switchTo+: the page opens that session while the command is in flight;
// +draft+: the composer then holds that text (typed in the session opened).
function harness({ session = "s1", fail = null, ack = undefined, switchTo = undefined, draft = undefined, sent = false, outcome = null } = {}) {
  const calls = [];
  const read = [];
  const inFlight = [];
  let open = session;
  let text = "/model x";
  const deps = {
    session: () => open,
    clientId: "c1",
    sendCommand: async (id, line, opts) => {
      calls.push(["send", id, line, opts]);
      if (switchTo !== undefined) open = switchTo;
      if (draft !== undefined) text = draft;
      if (fail) throw fail;
      return ack;
    },
    followWokenWorker: () => calls.push(["follow"]),
    refreshHistory: () => calls.push(["refresh"]),
    resync: async () => calls.push(["resync"]),
    note: (line, text) => calls.push(["note", line, text]),
    failed: (line, text) => calls.push(["failed", line, text]),
    failedElsewhere: (line, text, id) => calls.push(["elsewhere", line, text, id]),
    ownedByTui: () => calls.push(["tui"]),
    ...(sent ? { sent: (id) => calls.push(["sent", id]) } : {}),
    composer: {
      busy: () => calls.push(["busy"]),
      // The draft by the key the command went from (drafts.js): logged.
      text: (id) => { read.push(id); return text; },
      clear: (id) => calls.push(["clear", id]),
      sending: (id, line, what) => { inFlight.push(["sending", id, line, what]); return "id-1"; },
      settle: (id, line, error = null, opts = null) => { inFlight.push(["settle", id, line, error, ...(opts ? [opts] : [])]); return outcome; },
      done: (here) => calls.push(here ? ["done"] : ["done", "elsewhere"]),
    },
  };
  return { calls, read, inFlight, commands: createComposerCommands(deps) };
}

test("send: a typed command goes out, the composer clears, the page follows the worker", async () => {
  const { calls, commands } = harness();
  await commands.send("/model x");
  assert.deepEqual(calls, [
    ["busy"], ["send", "s1", "/model x", { clientId: "c1", sendId: "id-1" }], ["clear", "s1"], ["refresh"], ["follow"], ["done"],
  ]);
});

test("send: a taken command is told of with its session, once the composer is clear; a refused one isn't", async () => {
  const { calls, commands } = harness({ sent: true, switchTo: "s2" });
  await commands.send("/model x");
  assert.deepEqual(calls.slice(2, 4), [["clear", "s1"], ["sent", "s1"]]);
  const refused = harness({ sent: true, fail: new Error("no") });
  await refused.commands.send("/model x");
  assert.ok(!refused.calls.some(([name]) => name === "sent"));
});

test("send: a refused command keeps the composer and shows a failed bubble", async () => {
  const { calls, commands } = harness({ fail: Object.assign(new Error("nope"), { code: "bad" }) });
  await commands.send("/model x");
  assert.deepEqual(calls.map((c) => c[0]), ["busy", "send", "failed", "done"]);
  assert.deepEqual(calls[2], ["failed", "/model x", "nope"]);
});

// A worker that starts slowly holds the answer back for seconds.
test("send: the same line again while it is in flight goes once; another line or session goes; after an answer or a refusal it goes again", async () => {
  const sent = [];
  let open = "s1";
  const commands = createComposerCommands({
    session: () => open, clientId: "c1",
    sendCommand: (id, line) => new Promise((resolve, reject) => { sent.push({ to: `${id} ${line}`, resolve, reject }); }),
    followWokenWorker: () => {}, refreshHistory: () => {}, failed: () => {}, failedElsewhere: () => {}, ownedByTui: () => {},
    composer: { busy: () => {}, done: () => {}, sending: () => {}, settle: () => {}, text: () => "", clear: () => {} },
  });
  const went = () => sent.map(({ to }) => to);
  const first = commands.send("!ls");
  const other = commands.send("!pwd");
  await commands.send("!ls");
  open = "s2";
  const elsewhere = commands.send("!ls");
  open = "s1";
  assert.deepEqual(went(), ["s1 !ls", "s1 !pwd", "s2 !ls"]);

  sent[0].resolve();
  await first;
  const again = commands.send("!ls");
  assert.equal(sent.length, 4, "after its answer");
  sent[3].reject(new Error("the command was not run"));
  await again;
  const retry = commands.send("!ls");
  assert.equal(sent.length, 5, "after a refusal");
  for (const { resolve } of sent) resolve();
  await Promise.all([other, elsewhere, retry]);
});

test("send: the draft's text is in flight until the answer, as a message's is; a failure is handed on", async () => {
  const taken = harness();
  // /queue !ls: the command is a part of what was typed.
  await taken.commands.send("x");
  assert.deepEqual(taken.inFlight, [["sending", "s1", "/model x", { kind: "command", send: "x" }], ["settle", "s1", "/model x", null]]);
  const cut = new TypeError("Failed to fetch");
  const failed = harness({ fail: cut });
  await failed.commands.send("/model x");
  assert.deepEqual(failed.inFlight.at(-1), ["settle", "s1", "/model x", cut]);
});

// A new session's create may take seconds: the box can hold other text by then.
test("send: text typed before the command went is kept; the line as typed, white space around it, is cleared", async () => {
  const boxAt = async (text, typed) => {
    let box = text;
    const settled = [];
    await createComposerCommands({
      session: () => "s1", clientId: "c1", sendCommand: async () => {},
      followWokenWorker: () => {}, refreshHistory: () => {}, failed: () => {}, failedElsewhere: () => {}, ownedByTui: () => {},
      composer: { busy: () => {}, done: () => {}, sending: (_, line) => settled.push(line), settle: (_, line) => settled.push(line), text: () => box, clear: () => { box = ""; } },
    }).send("!ls", "s1", typed);
    return [box, settled];
  };
  assert.deepEqual(await boxAt("typed meanwhile", "!ls"), ["typed meanwhile", ["!ls", "!ls"]]);
  assert.deepEqual(await boxAt("/queue !ls \n", "/queue !ls"), ["", ["/queue !ls", "/queue !ls"]]);
});

test("send: a command chi had already: the session is read again; a finished one says so, a shell line's output is there", async () => {
  const names = async (line, ack) => {
    const { calls, commands } = harness({ ack });
    await commands.send(line);
    return calls.slice(2, -1);
  };
  assert.deepEqual(await names("/model x", { known: true, state: "done", outcome: "completed" }),
    [["clear", "s1"], ["refresh"], ["resync"], ["note", "/model x", "already ran"]]);
  assert.deepEqual((await names("/model x", { known: true, state: "done", outcome: "failed" })).at(-1), ["note", "/model x", "already ran, and failed"]);
  assert.deepEqual(await names("!ls", { known: true, state: "done", outcome: "completed" }), [["clear", "s1"], ["refresh"], ["resync"]]);
  assert.deepEqual(await names("/model x", { known: true, state: "queued", command_id: "c1" }), [["clear", "s1"], ["refresh"], ["resync"]]);
});

test("send: a command that began and whose worker died stays in the box, and says that chi can't know", async () => {
  const { calls, inFlight, commands } = harness({ ack: { known: true, state: "unknown" } });
  await commands.send("!ls");
  assert.deepEqual(calls.map((c) => c[0]), ["busy", "send", "failed", "done"]);
  assert.match(calls[2][2], /can't say how it ended/);
  assert.deepEqual(inFlight.at(-2), ["settle", "s1", "/model x", null, { back: true }], "its id is done: Enter runs it again");
});

test("send: a failed command's bubble says what became of its line", async () => {
  const words = async (outcome, opts) => {
    const { calls, commands } = harness({ outcome, ...opts });
    await commands.send("!ls");
    return calls.find(([name]) => name === "failed" || name === "elsewhere")[2];
  };
  const down = { fail: Object.assign(new Error("ran? (sent again unchanged, it won't run twice)"), { status: 504 }) };
  assert.match(await words("alone", down), /won't run twice/);
  assert.match(await words("under", down), /with the text that was there\. chi may already have it/);
  assert.match(await words("under", { ...down, switchTo: "s2" }), /chi may already have it/);
  assert.match(await words("held", down), /still in its draft, with what was typed since\. chi may already have it/);
  assert.match(await words("taken", down), /^Another tab dealt with your message: check the session/);
  assert.match(await words("lost", { fail: Object.assign(new Error("Refused."), { status: 400 }) }), /^Refused\. The line isn't kept/);
  assert.match(await words("lost", { ack: { known: true, state: "failed" } }), /it failed\. The line isn't kept/);
  assert.equal(await words("under", { fail: Object.assign(new Error("Refused."), { status: 400 }) }), "Refused.");
});

test("send: a session a terminal holds marks the owner, no bubble", async () => {
  const { calls, commands } = harness({ fail: Object.assign(new Error("tui"), { code: "owned_by_tui" }) });
  await commands.send("!ls");
  assert.deepEqual(calls.map((c) => c[0]), ["busy", "send", "tui", "done"]);
});

test("run: a control's command goes out and follows the worker, the composer untouched", async () => {
  const { calls, commands } = harness();
  assert.equal(await commands.run("/llm-context none"), true);
  assert.deepEqual(calls, [["send", "s1", "/llm-context none", { clientId: "c1" }], ["follow"]]);
});

test("run: a failure is a failed bubble; no session, nothing sent", async () => {
  const failing = harness({ fail: new Error("down") });
  assert.equal(await failing.commands.run("/thinking high"), false);
  assert.deepEqual(failing.calls.map((c) => c[0]), ["send", "failed"]);
  const none = harness({ session: null });
  assert.equal(await none.commands.run("/thinking high"), false);
  assert.deepEqual(none.calls, []);
});

// A switch while the command was in flight: what follows is about the
// session it went to, not the one open now.
test("send: a switch mid-send clears the composer but follows no worker", async () => {
  const { calls, read, commands } = harness({ switchTo: "s2" });
  await commands.send("/model x");
  assert.deepEqual(read, ["s1", "s1"], "the draft it was sent from, before and after the answer");
  assert.deepEqual(calls, [
    ["busy"], ["send", "s1", "/model x", { clientId: "c1", sendId: "id-1" }], ["clear", "s1"], ["refresh"], ["done", "elsewhere"],
  ]);
});

test("send: a command whose session was left before it went goes there; the open one's button and focus stay", async () => {
  const { calls, commands } = harness({ session: "s2" });
  await commands.send("/model x", "s1");
  assert.deepEqual(calls, [["send", "s1", "/model x", { clientId: "c1", sendId: "id-1" }], ["clear", "s1"], ["refresh"], ["done", "elsewhere"]]);
});

// Each session has its own draft (drafts.js): the one the command went
// from is cleared when it answers, a draft of the session opened meanwhile
// is never read or touched; text typed into the sent draft since keeps it.
test("send: a switch mid-send clears the draft it went from by its id; the draft typed in the session opened stays", async () => {
  const drafts = new Map([["s1", "/model x"], ["s2", ""]]);
  let open = "s1";
  const calls = [];
  const commands = createComposerCommands({
    session: () => open, clientId: "c1",
    sendCommand: async () => { open = "s2"; drafts.set("s2", "a draft in s2"); },
    followWokenWorker: () => calls.push("follow"), refreshHistory: () => {}, failed: () => {}, failedElsewhere: () => {}, ownedByTui: () => {},
    composer: { busy: () => {}, done: () => {}, sending: () => {}, settle: () => {}, text: (id) => drafts.get(id), clear: (id) => { calls.push(["clear", id]); drafts.set(id, ""); } },
  });
  await commands.send("/model x");
  assert.deepEqual(calls, [["clear", "s1"]]);
  assert.equal(drafts.get("s2"), "a draft in s2");
  drafts.set("s1", "/model x");
  const typed = createComposerCommands({
    session: () => "s1", clientId: "c1", sendCommand: async () => { drafts.set("s1", "/model x and more"); },
    followWokenWorker: () => {}, refreshHistory: () => {}, failed: () => {}, failedElsewhere: () => {}, ownedByTui: () => {},
    composer: { busy: () => {}, done: () => {}, sending: () => {}, settle: () => {}, text: (id) => drafts.get(id), clear: (id) => { calls.push(["clear", id]); drafts.set(id, ""); } },
  });
  await typed.send("/model x");
  assert.equal(drafts.get("s1"), "/model x and more", "text typed since keeps the draft");
});

test("send: after a switch, a refusal or a terminal's hold is said elsewhere, not marked on the open session", async () => {
  const tui = harness({ switchTo: "s2", fail: Object.assign(new Error("tui"), { code: "owned_by_tui" }) });
  await tui.commands.send("!ls");
  assert.deepEqual(tui.calls.map((c) => c[0]), ["busy", "send", "elsewhere", "done"]);
  const bad = harness({ switchTo: "s2", fail: new Error("nope") });
  await bad.commands.send("/model x");
  assert.deepEqual(bad.calls.slice(1), [["send", "s1", "/model x", { clientId: "c1", sendId: "id-1" }], ["elsewhere", "/model x", "nope", "s1"], ["done", "elsewhere"]]);
});

test("run: after a switch, no follow; a failure is said elsewhere", async () => {
  const ok = harness({ switchTo: "s2" });
  assert.equal(await ok.commands.run("/thinking high"), true);
  assert.deepEqual(ok.calls.map((c) => c[0]), ["send"]);
  const failing = harness({ switchTo: "s2", fail: new Error("down") });
  assert.equal(await failing.commands.run("/thinking high"), false);
  assert.deepEqual(failing.calls.map((c) => c[0]), ["send", "elsewhere"]);
});

test("send and run: a switch away and back again is still the same session", async () => {
  const { calls, commands } = harness({ switchTo: "s1" });
  await commands.send("/model x");
  assert.ok(calls.some((c) => c[0] === "follow"));
});

test("a typed private command (/share) still goes to the command route: the server's refusal is its bubble", () => {
  const commands = [{ name: "/share", private: true }, { name: "/model" }];
  assert.deepEqual(routeSessionLine("/share Alex", { commands }), { command: "/share Alex" });
  assert.deepEqual(routeSessionLine("/model x", { commands }), { command: "/model x" });
});
