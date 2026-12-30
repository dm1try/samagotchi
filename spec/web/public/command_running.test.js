// A shell command (`!cmd`) on the page from its send to its output: shown
// running, waiting behind another, below the turn it waited for, and one
// bubble in the end (commands.js, stream_handlers.js, command_running.js).
import test from "node:test";
import assert from "node:assert/strict";

const { livePage } = await import("./live_page.js");
const { drawCommandBubble, keptCommandBubbles, restoreCommandBubbles } = await import("../../../lib/samagotchi/web/public/commands.js");

const settle = async () => {
  for (let i = 0; i < 3; i += 1) await new Promise((resolve) => setTimeout(resolve, 20));
};
const ME = "web:me";
const queued = (id, line, more = {}) => ({ type: "command_queued", command_id: id, client_id: ME, line, ...more });
const started = (id, line, more = {}) => ({ type: "command_started", command_id: id, client_id: ME, line, at: "2026-12-22T10:00:00.000+01:00", ...more });
const ran = (id, line, more = {}) => ({ type: "command_ran", command_id: id, client_id: ME, line, status: "ok", output: `out of ${line}`, changed: ["messages"], ...more });

function savedBubble(line, text) {
  const div = document.createElement("div");
  drawCommandBubble(div, { label: null, line, text });
  return div;
}

// The bubbles on the page, the stage's too: line, state and words.
const shown = (page) => [...page.historyEl.querySelectorAll(".bubble.command"), ...page.turnDom.root.querySelectorAll(".bubble.command")]
  .map((el) => [el.querySelector(".command-line").textContent, ["queued", "running", "failed"].find((c) => el.classList.contains(c)) || "", el.querySelector(".command-output")?.textContent || ""]);

test("a shell command shows as soon as it starts, once, and its command_ran fills that bubble when nothing was re-read", async () => {
  const page = livePage();
  await page.handlers.command_queued(queued("c1", "! sleep 15"));
  assert.deepEqual(shown(page), []);
  await page.handlers.command_started(started("c1", "! sleep 15"));
  await page.handlers.command_started(started("c1", "! sleep 15"));
  assert.deepEqual(shown(page), [["! sleep 15", "running", "running…"]]);
  await page.handlers.command_ran(ran("c1", "! sleep 15"));
  assert.deepEqual(shown(page), [["! sleep 15", "", "out of ! sleep 15"]]);
});

test("another client's running command names it", async () => {
  const page = livePage();
  await page.handlers.command_started(started("c1", "! ls", { client_id: "tui:1" }));
  assert.equal(shown(page)[0][0], "tui> ! ls");
});

test("after the re-read only the history's own bubble is left, the running one gone with it", async () => {
  let page = null;
  const resync = async () => { page.historyEl.replaceChildren(savedBubble("!sleep 15", "done")); return true; };
  page = livePage({ resync });
  await page.handlers.command_started(started("c1", "! sleep 15"));
  await page.handlers.command_ran(ran("c1", "! sleep 15"));
  assert.deepEqual(shown(page), [["!sleep 15", "", "done"]]);
});

test("a worker without the started event: one bubble too, with the re-read and without", async () => {
  let page = null;
  let drawn = true;
  const resync = async () => { if (drawn) page.historyEl.replaceChildren(savedBubble("!ls", "a")); return drawn; };
  page = livePage({ resync });
  await page.handlers.command_ran(ran("c1", "! ls"));
  assert.deepEqual(shown(page), [["!ls", "", "a"]]);
  drawn = false;
  page.historyEl.replaceChildren();
  await page.handlers.command_ran(ran("c2", "! ls"));
  assert.deepEqual(shown(page), [["! ls", "", "out of ! ls"]]);
});

test("a command that fails with nothing changed fills its running bubble in", async () => {
  const page = livePage();
  await page.handlers.command_started(started("c1", "!x"));
  await page.handlers.command_ran(ran("c1", "!x", { status: "error", output: "!x: broke", changed: [] }));
  assert.deepEqual(shown(page), [["!x", "failed", "!x: broke"]]);
});

test("a command sent meanwhile shows waiting at once, says when it waits for a turn instead, and is filled in place", async () => {
  const page = livePage();
  await page.handlers.command_started(started("c1", "!a"));
  await page.handlers.command_queued(queued("c2", "/model x", { waits: "command_end" }));
  assert.deepEqual(shown(page).at(-1), ["/model x", "queued", "queued: runs after this command"]);
  await page.handlers.command_queued(queued("c2", "/model x", { waits: "turn_end" }));
  assert.deepEqual(shown(page).slice(1), [["/model x", "queued", "queued: runs after this turn"]]);
  await page.handlers.command_ran(ran("c2", "/model x", { output: "model: x", changed: ["model"] }));
  assert.deepEqual(shown(page).slice(1), [["/model x", "", "model: x"]]);
});

test("one queued during a turn runs below the turn's answer, also when it starts before the stage let the turn go", async () => {
  const page = livePage();
  const { handlers, historyEl } = page;
  handlers.turn_started({ turn_id: "T1", prompt: "hello", origin: { client_id: "web:other" } });
  handlers.generation_chunk({ text: "the answer", iteration: 1 });
  await handlers.command_queued(queued("c1", "!ls", { waits: "turn_end" }));
  await settle();
  handlers.turn_completed({ turn_id: "T1", result: "the answer" });
  await handlers.command_started(started("c1", "!ls", { queued: true }));
  await settle();
  page.turnDom.handOff({ immediate: true });
  assert.deepEqual(shown(page), [["!ls", "running", "running…"]]);
  const answer = [...historyEl.querySelectorAll(".bubble.output")].at(-1);
  const bubble = historyEl.querySelector(".bubble.command");
  assert.ok(answer.compareDocumentPosition(bubble) & 4, "the answer, then the command");
});

test("a running bubble isn't kept across a re-read (the read draws it), and a /help typed under it stays under its output", () => {
  const history = document.createElement("div");
  const bubble = (view) => { const div = document.createElement("div"); div.dataset.keptFor = "s1"; drawCommandBubble(div, view); return div; };
  const running = bubble({ label: null, line: "!a", text: "", running: true });
  const help = bubble({ label: null, line: "/help", text: "commands" });
  const running2 = bubble({ label: null, line: "/reload", text: "", running: true });
  history.append(running, help, running2);
  const kept = keptCommandBubbles(history, "s1");
  assert.deepEqual(kept.map(({ el }) => el), [help]);
  const saved = savedBubble("!a", "out");
  history.replaceChildren(saved);
  restoreCommandBubbles(history, kept);
  assert.deepEqual([...history.children], [saved, help]);
});

test("the page's words on a `!cmd` that failed to go stay over a re-read: no message has them", () => {
  const page = livePage();
  page.bubbles.addCommandBubble({ label: null, line: "!a", text: "Can't tell", failed: true, notice: true });
  page.bubbles.addCommandBubble({ label: null, line: "!a", text: "exit: 1", failed: true });
  assert.deepEqual(keptCommandBubbles(page.historyEl, "s1").map(({ el }) => el.querySelector(".command-output").textContent), ["Can't tell"]);
});

const { createCommandStopper } = await import("../../../lib/samagotchi/web/public/command_stop.js");

test("only a running bubble has the Stop, gone with its output", async () => {
  const page = livePage();
  await page.handlers.command_started(started("c1", "!a"));
  await page.handlers.command_queued(queued("c2", "!b", { waits: "command_end" }));
  const buttons = () => [...page.historyEl.querySelectorAll("button.command-stop")].map((b) => b.closest(".bubble").dataset.commandId);
  assert.deepEqual(buttons(), ["c1"]);
  assert.equal(page.historyEl.querySelector("button.command-stop").textContent, "Stop");
  await page.handlers.command_ran(ran("c1", "!a"));
  assert.deepEqual(buttons(), []);
});

function stoppable(stop) {
  const div = document.createElement("div");
  drawCommandBubble(div, { label: null, line: "!a", text: "", running: true, commandId: "c1" });
  const toasts = [];
  const stopper = createCommandStopper({ sessionId: () => "s1", stop, toast: (text) => toasts.push(text) });
  const button = div.querySelector("button.command-stop");
  return { button, toasts, press: () => stopper.onClick({ target: button, stopPropagation() {} }) };
}

test("Stop asks for that command once and stays off; one that ended meanwhile (409) says nothing", async () => {
  const sent = [];
  const page = stoppable(async (...args) => { sent.push(args); });
  await Promise.all([page.press(), page.press()]);
  assert.deepEqual(sent, [["s1", "c1"]]);
  assert.equal(page.button.disabled, true);

  const late = stoppable(async () => { throw Object.assign(new Error("not running"), { status: 409, code: "not_running" }); });
  await late.press();
  assert.deepEqual([late.toasts, late.button.disabled], [[], true]);
});

test("a Stop that didn't reach the worker says so and can be tapped again; another click is left alone", async () => {
  const page = stoppable(async () => { throw Object.assign(new Error("no live worker"), { status: 503 }); });
  await page.press();
  assert.deepEqual([page.toasts, page.button.disabled], [["Not stopped: no live worker"], false]);
  const stopper = createCommandStopper({ sessionId: () => "s1", stop: async () => { throw new Error("must not be called"); } });
  await stopper.onClick({ target: document.createElement("p") });
});

test("the Stop posts the command's id to the session's command/stop", async () => {
  const { stopCommand } = await import("../../../lib/samagotchi/web/public/command_stop.js");
  const calls = [];
  await stopCommand("s/1", "c1", { api: async (...args) => { calls.push(args); return {}; } });
  assert.deepEqual(calls, [["/api/sessions/s%2F1/command/stop", { method: "POST", body: '{"command_id":"c1"}' }]]);
});
