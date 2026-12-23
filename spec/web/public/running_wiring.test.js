// Running now's wiring (running_wiring.js): when the page reads what runs,
// the chip's count, and the Stops.
import "./dom_shim.js";
import test from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { createSessionStore } from "../../../lib/samagotchi/web/public/session_store.js";
import { emptySessionState } from "../../../lib/samagotchi/web/public/session_state.js";
import { wireRunningNow } from "../../../lib/samagotchi/web/public/running_wiring.js";

const { answers } = JSON.parse(readFileSync(new URL("../../shared/running_now.json", import.meta.url), "utf8"));
const WAITING = answers["a turn waits for a task"];
const IDLE = { ...WAITING, jobs: [WAITING.jobs[1]] };
const TASK = WAITING.jobs[1].id;
const RAW = TASK.slice("task:".length);
const LIVE = { owner: "worker", bridgeUp: true, workerFeatures: ["running_now", "task_stop"] };
const settle = async () => { for (let i = 0; i < 8; i += 1) await Promise.resolve(); };
const failure = (status, message = "boom") => Object.assign(new Error(message), { status });

// A page whose reads and stops wait for the test: +reads+ and +posts+ are
// {id, answer(body), fail(error)}, in the order they went out.
function page(t, { can = true } = {}) {
  t.mock.timers.enable({ apis: ["setTimeout", "setInterval", "Date"], now: 1_000_000 });
  const store = createSessionStore({ initial: emptySessionState() });
  const el = document.createElement("div");
  el.innerHTML = '<button class="status idle" aria-expanded="false"><span>idle</span></button>';
  document.body.append(el);
  const listeners = [];
  const doc = new Proxy(document, {
    get: (target, name) => {
      if (name === "visibilityState") return h.visible ? "visible" : "hidden";
      if (name === "addEventListener") return (type, fn) => { if (type === "visibilitychange") listeners.push(fn); else target.addEventListener(type, fn); };
      const value = Reflect.get(target, name, target);
      return typeof value === "function" ? value.bind(target) : value;
    },
  });
  const pending = (into) => (id, rowId) => {
    const ask = { id, rowId };
    into.push(ask);
    return new Promise((resolve, reject) => {
      ask.answer = async (body) => { resolve(body); await settle(); };
      ask.fail = async (error) => { reject(error); await settle(); };
    });
  };
  const h = { store, visible: true, reads: [], posts: [], alerts: [], asked: [], confirmed: true };
  const wired = wireRunningNow({
    viewer: { can: (name) => can && name === "session_controls" }, store, el, doc, win: { innerWidth: 1000, innerHeight: 800 },
    api: { getRunning: pending(h.reads), stopRunning: pending(h.posts), stopTask: pending(h.posts) },
    confirm: (text) => { h.asked.push(text); return h.confirmed; }, alert: (text) => h.alerts.push(text),
  });
  const pop = () => document.querySelector("#runningNow");
  Object.assign(h, {
    ...wired, pop,
    open: (id, fields = LIVE) => store.batch(() => {
      if (id !== store.selected) store.replaceCurrent(emptySessionState());
      store.update({ selected: id, current: { status: "idle", ...fields, llmEdits: { count: 0, session: id } } });
    }),
    last: () => h.reads.at(-1),
    chip: el.querySelector(".status"),
    stops: () => [...pop().querySelectorAll(".rn-stop")].map((b) => [b.textContent, b.disabled]),
    look: (visible) => { h.visible = visible; listeners.forEach((fn) => fn()); },
    tick: async (ms) => { t.mock.timers.tick(ms); await settle(); },
  });
  t.after(() => { h.chip.isConnected && el.remove(); pop()?.remove(); });
  return h;
}

test("a viewer without session_controls gets nothing: no list, no stopper, no read", (t) => {
  const h = page(t, { can: false });
  h.open("s1");
  const handlers = { turn_completed: () => {} };
  assert.equal(h.observe(handlers), handlers);
  assert.deepEqual([h.taskStop, h.on, h.pop(), h.reads.length], [null, false, null, 0]);
});

test("the page's one task stopper is the open session's, by its worker's features", (t) => {
  const h = page(t);
  const row = { tool: "task_wait", status: "running", view: { task_id: RAW } };
  h.open("s1", { ...LIVE, workerFeatures: ["running_now"] });
  assert.equal(h.taskStop.target(row), null);
  h.open("s1");
  assert.equal(h.taskStop.target(row), RAW);
});

test("closed, it reads once the session is drawn, and again when its worker comes or goes; the chip gets the count", async (t) => {
  const h = page(t);
  h.store.update({ selected: "s1", current: LIVE });
  assert.equal(h.reads.length, 0, "not before its payload is drawn");
  h.open("s1");
  assert.deepEqual(h.reads.map((r) => r.id), ["s1"]);
  await h.last().answer(IDLE);
  assert.equal(h.store.current.runningTasks, 1);
  h.store.touch("infoBar");
  assert.equal(h.reads.length, 1, "a redraw is no reason to read");

  h.store.update({ current: { owner: null, bridgeUp: false } });
  assert.equal(h.store.current.runningTasks, 0, "the worker is gone: the count goes, then one read from disk");
  assert.equal(h.reads.length, 2);
  await h.last().answer(answers["no worker"]);
  assert.equal(h.store.current.runningTasks, 1);
});

test("with no worker, a new number on its card reads again: nothing else says that a task ended", async (t) => {
  const h = page(t);
  const listed = (n) => h.store.update({ sessions: [{ id: "s1", running_tasks: n }] });
  h.open("s1", { owner: null, bridgeUp: false });
  await h.last().answer(answers["no worker"]);
  listed(1);
  await h.last().answer(answers["no worker"]);
  const before = h.reads.length;
  listed(1);
  assert.equal(h.reads.length, before);

  listed(null);
  assert.equal(h.reads.length, before + 1);
  assert.equal(h.store.current.runningTasks, 1, "the number stays until the answer");
  await h.last().answer({ ...answers["no worker"], jobs: [] });
  assert.equal(h.store.current.runningTasks, 0);

  h.open("s1");
  await h.last().answer(IDLE);
  const live = h.reads.length;
  listed(2);
  assert.equal(h.reads.length, live, "a worker's session has its own reads");
});

test("no read where the chip is no button: an older worker, a terminal's session", (t) => {
  const h = page(t);
  h.open("s1", { ...LIVE, workerFeatures: ["task_stop"] });
  h.open("s2", { owner: "tui" });
  h.observe({}).turn_completed({});
  h.look(true);
  assert.equal(h.reads.length, 0);
});

test("the end of a turn and a page back in view read again; a replayed event doesn't", (t) => {
  const h = page(t);
  h.open("s1");
  const seen = [];
  const handlers = h.observe({ turn_completed: (data) => { seen.push(data); return "out"; } });
  assert.equal(handlers.turn_completed({ turn_id: "t1" }), "out");
  assert.equal(h.reads.length, 2);
  handlers.turn_canceled({});
  handlers.turn_failed({});
  assert.equal(h.reads.length, 4);
  handlers.turn_completed({ replayed: true });
  assert.equal(h.reads.length, 4);
  assert.equal(seen.length, 2);
  h.look(false);
  assert.equal(h.reads.length, 4);
  h.look(true);
  assert.equal(h.reads.length, 5);
});

// Its command may have moved to a background task, which the chip counts.
test("a ! command's end reads again; another command's and a replayed one's don't", (t) => {
  const h = page(t);
  h.open("s1");
  const handlers = h.observe({ command_ran: (data) => data.line });
  assert.equal(handlers.command_ran({ line: "! npm run dev" }), "! npm run dev");
  assert.equal(h.reads.length, 2);
  handlers.command_ran({ line: "/help" });
  handlers.command_ran({ line: "!rollback" });
  handlers.command_ran({ line: "! npm run dev", replayed: true });
  assert.equal(h.reads.length, 2);
});

test("a /running line with words (stop PID) reads again; the bare list and a replayed one don't", (t) => {
  const h = page(t);
  h.open("s1");
  const handlers = h.observe({});
  handlers.command_ran({ line: "/running stop 48377" });
  assert.equal(h.reads.length, 2);
  handlers.command_ran({ line: "/running" });
  handlers.command_ran({ line: "/runningx stop 1" });
  handlers.command_ran({ line: "/running stop 48377", replayed: true });
  assert.equal(h.reads.length, 2);
});

test("a finished task's note reads again once it is drawn; another note and a replayed one don't", (t) => {
  const h = page(t);
  h.open("s1");
  const readsWhenDrawn = [];
  const handlers = h.observe({ context_added: () => { readsWhenDrawn.push(h.reads.length); } });
  handlers.context_added({ note_id: `task-${RAW}`, source: "task 3f9a2c1d" });
  assert.deepEqual([readsWhenDrawn, h.reads.length], [[1], 2]);
  handlers.context_added({ note_id: "20261223101500-3f9a2c1d", source: "ci" });
  handlers.context_added({ source: "attached context" });
  handlers.context_added({ note_id: `task-${RAW}`, replayed: true });
  assert.equal(h.reads.length, 2);
});

test("closed, every 15 s only while tasks run, the page is in view and a worker answered", async (t) => {
  const h = page(t);
  h.open("s1");
  await h.last().answer(IDLE);
  await h.tick(14_999);
  assert.equal(h.reads.length, 1);
  await h.tick(1);
  assert.equal(h.reads.length, 2);
  await h.last().answer({ ...IDLE, jobs: [] });
  await h.tick(60_000);
  assert.equal(h.reads.length, 2, "no task runs");

  h.look(true);
  await h.last().answer(answers["no worker"]);
  await h.tick(60_000);
  assert.equal(h.reads.length, 3, "no worker answered");

  h.look(true);
  await h.last().answer(IDLE);
  h.look(false);
  await h.tick(60_000);
  assert.equal(h.reads.length, 4, "out of view");
});

test("a failed closed read clears the count, and it is read again 15 s later until an answer comes", async (t) => {
  const h = page(t);
  h.open("s1");
  await h.last().answer(IDLE);
  h.look(true);
  await h.last().fail(failure(503));
  assert.equal(h.store.current.runningTasks, 0);
  await h.tick(14_999);
  assert.equal(h.reads.length, 2);
  await h.tick(1);
  assert.equal(h.reads.length, 3);
  await h.last().fail(failure(504));
  await h.tick(15_000);
  await h.last().answer(IDLE);
  assert.equal(h.store.current.runningTasks, 1, "nothing else happened on the page, and the chip is right again");
  assert.deepEqual(h.alerts, []);
});

test("a first read that fails is tried again too, but not on a page out of view", async (t) => {
  const h = page(t);
  h.open("s1");
  await h.last().fail(failure(503));
  h.look(false);
  await h.tick(60_000);
  assert.equal(h.reads.length, 1);
  h.look(true);
  await h.last().fail(failure(503));
  await h.tick(15_000);
  assert.equal(h.reads.length, 3);
});

test("another session: the old one's late answer is dropped, the count is 0, the list closes", async (t) => {
  const h = page(t);
  h.open("s1");
  await h.last().answer(IDLE);
  h.chip.click();
  const late = h.last();
  h.open("s2");
  assert.equal(h.pop().hidden, true);
  assert.equal(h.last().id, "s2");
  await late.answer(IDLE);
  assert.equal(h.store.current.runningTasks, 0);
  await h.last().answer({ ...IDLE, jobs: [IDLE.jobs[0], { ...IDLE.jobs[0], id: "task:2" }] });
  assert.equal(h.store.current.runningTasks, 2);
});

test("open, it reads at once, then 2 s after each answer, never two at a time; a failed read goes on too", async (t) => {
  const h = page(t);
  h.open("s1");
  await h.last().answer(IDLE);
  h.chip.click();
  assert.equal(h.reads.length, 2);
  await h.tick(10_000);
  assert.equal(h.reads.length, 2, "one is still out");
  await h.last().answer(WAITING);
  assert.deepEqual(h.stops(), [["Stop", false], ["Stop", false]]);
  await h.tick(2000);
  assert.equal(h.reads.length, 3);
  await h.last().fail(failure(504));
  assert.match(h.pop().textContent, /Could not read what is running\./);
  assert.deepEqual(h.stops(), [["Stop", true], ["Stop", true]]);
  await h.tick(2000);
  await h.last().answer(WAITING);
  assert.doesNotMatch(h.pop().textContent, /Could not read/);
  h.chip.click();
  await h.tick(14_000);
  assert.equal(h.reads.length, 4, "closed: the slow pace again");
  await h.tick(2000);
  assert.equal(h.reads.length, 5);
});

test("a turn's Stop asks nothing, says Stopping… until its row leaves, and makes an older read stale", async (t) => {
  const h = page(t);
  h.open("s1");
  h.chip.click();
  await h.last().answer(WAITING);
  await h.tick(2000);
  const older = h.last();
  h.pop().querySelector(".rn-stop").click();
  assert.deepEqual([h.posts[0].id, h.posts[0].rowId, h.asked], ["s1", "turn:t-1", []]);
  assert.deepEqual(h.stops()[0], ["Stopping…", true]);
  await h.posts[0].answer({ status: "stop_requested" });
  assert.notEqual(h.last(), older);
  await older.answer({ ...WAITING, jobs: [] });
  assert.deepEqual(h.stops()[0], ["Stopping…", true], "the older read is dropped");
  await h.last().answer(WAITING);
  assert.deepEqual(h.stops()[0], ["Stopping…", true], "the worker took it: no Stop back");
  await h.tick(2000);
  await h.last().answer(IDLE);
  assert.deepEqual(h.stops(), [["Stop", false]]);
});

test("a Stop that fails comes back: 409 and 503 quietly, anything else with its words; a read follows", async (t) => {
  const h = page(t);
  h.open("s1");
  h.chip.click();
  await h.last().answer(WAITING);
  for (const [status, said] of [[409, []], [503, []], [502, ["boom"]]]) {
    const reads = h.reads.length;
    h.pop().querySelector(".rn-stop").click();
    await h.posts.at(-1).fail(failure(status));
    assert.deepEqual(h.stops()[0], ["Stop", false]);
    assert.deepEqual(h.alerts, said);
    assert.equal(h.reads.length, reads + 1);
    await h.last().answer(WAITING);
  }
});

test("a task's Stop is the stage's: its confirm, its in-flight set; one begun there shows here", async (t) => {
  const h = page(t);
  h.open("s1");
  h.chip.click();
  await h.last().answer(IDLE);
  h.confirmed = false;
  h.pop().querySelector(".rn-stop").click();
  await settle();
  assert.deepEqual([h.asked, h.posts.length, h.stops()], [["Stop task npm test?"], 0, [["Stop", false]]]);

  h.confirmed = true;
  h.pop().querySelector(".rn-stop").click();
  assert.equal(h.posts[0].rowId, TASK, "its own route, by the row's id");
  assert.equal(h.taskStop.busy(RAW), true);
  assert.deepEqual(h.stops(), [["Stopping…", true]]);
  await h.posts[0].fail(failure(409));
  await h.last().answer(IDLE);
  assert.deepEqual(h.stops(), [["Stop", false]]);

  h.taskStop.stop(RAW, "npm test");
  assert.equal(h.posts[1].rowId, RAW, "the stage's route");
  assert.deepEqual(h.stops(), [["Stopping…", true]]);
});

test("a stop that fails after the page moved on says so, and touches nothing of the session open now", async (t) => {
  const h = page(t);
  h.open("s1");
  h.chip.click();
  await h.last().answer(WAITING);
  h.pop().querySelector(".rn-stop").click();
  h.open("s2");
  const reads = h.reads.length;
  await h.posts[0].fail(failure(502));
  assert.deepEqual(h.alerts, ["boom"]);
  assert.equal(h.reads.length, reads);
});
