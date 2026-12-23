import test from "node:test";
import assert from "node:assert/strict";
import {
  confirmText, createTaskStopper, handedOverId, quietFailure, stopTarget, taskCommand,
} from "../../../lib/samagotchi/web/public/task_stop.js";

const ID = "20261004120000-0a1b2c3d";
const waitRow = (status = "running", view = { task_id: ID }) => ({ tool: "task_wait", status, view });

test("stopTarget: only a running task_wait with a task id, on a worker that has the route", () => {
  assert.equal(stopTarget(waitRow(), ["restart", "task_stop"]), ID);
  assert.equal(stopTarget(waitRow("stopped"), ["task_stop"]), null);
  assert.equal(stopTarget(waitRow("running", null), ["task_stop"]), null);
  assert.equal(stopTarget({ ...waitRow(), tool: "task_get" }, ["task_stop"]), null);
  assert.equal(stopTarget(waitRow(), ["restart"]), null);
  assert.equal(stopTarget(waitRow(), undefined), null);
});

test("taskCommand: the command of this turn's task_create that started the task", () => {
  const gens = [{ tools: [
    { tool: "execute", output: `task_id: ${ID}`, view: { command: "no" } },
    { tool: "task_create", output: "[task_create]\ntask_id: other\nstatus: running", view: { command: "other" } },
    { tool: "task_create", output: `task_id: ${ID}\nstatus: running`, view: { command: "npm run build" } },
  ] }];
  assert.equal(taskCommand(gens, ID), "npm run build");
  assert.equal(taskCommand(gens, "missing"), null);
  assert.equal(taskCommand(undefined, ID), null);
});

test("taskCommand: a task from an earlier turn, by its task_wait row's title without the wait", () => {
  const wait = { ...waitRow(), title: "npm run build +1 · up to 600s" };
  assert.equal(taskCommand([{ tools: [wait] }], ID), "npm run build +1");
  assert.equal(taskCommand([{ tools: [{ ...wait, view: { task_id: "other" } }] }], ID), null);
  assert.equal(taskCommand([{ tools: [{ ...waitRow(), title: null }] }], ID), null);
  // This turn's task_create still wins: the full command.
  const create = { tool: "task_create", output: `task_id: ${ID}`, view: { command: "npm run build && npm test" } };
  assert.equal(taskCommand([{ tools: [wait] }, { tools: [create] }], ID), "npm run build && npm test");
});

const handedOver = (id) => `Still running at the 120s limit: moved to a background task, not killed.\ntask_id: ${id}\n`
  + "Wait for it with task_wait (it may take minutes); task_stop stops it.";

test("handedOverId: an early hand-over (a message from the user was waiting) counts too, at the start only", () => {
  const early = `Still running at the 4s mark: a message from the user is waiting, so the command moved to a background task, not killed.\ntask_id: ${ID}\n`
    + "Read the message first. Wait for it with task_wait (it may take minutes); task_stop stops it.";
  assert.equal(handedOverId(early), ID);
  assert.equal(handedOverId(`[execute]\n${early}`), ID);
  assert.equal(handedOverId(`[execute]\nstdout:\n${early}`), null);
  assert.equal(handedOverId(`Still running at the 4s limitless: x\ntask_id: ${ID}`), null);
});

test("handedOverId: only after an execute's hand-over line at the start", () => {
  assert.equal(handedOverId(handedOver(ID)), ID);
  assert.equal(handedOverId(`[execute]\n${handedOver(ID)}`), ID);
  assert.equal(handedOverId(`ran as: execute command=x\n[execute]\n${handedOver(ID)}`), ID);
  // A task_id line the command printed doesn't count, nor does the line printed later.
  assert.equal(handedOverId(`task_id: ${ID}\nexit: 0`), null);
  assert.equal(handedOverId(`[execute]\nstdout:\n${handedOver(ID)}`), null);
  assert.equal(handedOverId(`[task_wait]\n${handedOver(ID)}`), null);
  assert.equal(handedOverId(undefined), null);
});

test("taskCommand: the command of this turn's execute that handed the task over", () => {
  const gens = [{ tools: [
    { tool: "execute", output: `[execute]\nstdout:\ntask_id: ${ID}\nexit: 0`, view: { command: "echo task_id" } },
    { tool: "execute", output: `[execute]\n${handedOver(ID)}`, view: { command: "bundle exec rspec" } },
  ] }];
  assert.equal(taskCommand(gens, ID), "bundle exec rspec");
  assert.equal(taskCommand([{ tools: [gens[0].tools[0]] }], ID), null);
});

test("confirmText: the command on one line, cut, else the id", () => {
  assert.equal(confirmText(ID, "for i in 1 2;\n  do echo $i; done"), "Stop task for i in 1 2; do echo $i; done?");
  assert.equal(confirmText(ID, null), `Stop task ${ID}?`);
  assert.equal(confirmText(ID, "x".repeat(200)).length, "Stop task ?".length + 120);
});

test("quietFailure: 409 and 503 only", () => {
  assert.equal(quietFailure({ status: 409 }), true);
  assert.equal(quietFailure({ status: 503 }), true);
  assert.equal(quietFailure({ status: 502 }), false);
  assert.equal(quietFailure(undefined), false);
});

function stopper(overrides = {}) {
  const calls = [];
  const alerts = [];
  const s = createTaskStopper({
    sessionId: () => "s1",
    features: () => ["task_stop"],
    stopTask: (id, taskId) => { calls.push([id, taskId]); return Promise.resolve({ status: "stopped" }); },
    confirm: () => true,
    alert: (text) => alerts.push(text),
    ...overrides,
  });
  return { s, calls, alerts };
}

test("a confirmed stop posts once and stays in flight; a second click does nothing", async () => {
  const { s, calls } = stopper();
  assert.equal(s.target(waitRow()), ID);
  const first = s.stop(ID, "sleep 9");
  assert.equal(s.busy(ID), true);
  assert.equal(await s.stop(ID), false);
  assert.equal(await first, true);
  assert.equal(s.busy(ID), true);
  assert.deepEqual(calls, [["s1", ID]]);
});

test("a declined confirm posts nothing", async () => {
  const { s, calls } = stopper({ confirm: () => false });
  assert.equal(await s.stop(ID), false);
  assert.equal(s.busy(ID), false);
  assert.deepEqual(calls, []);
});

test("a failed stop frees the button; 409/503 quietly, anything else alerts", async () => {
  const fail = (status) => () => Promise.reject(Object.assign(new Error("boom"), { status }));
  for (const [status, said] of [[409, []], [503, []], [502, ["boom"]]]) {
    const { s, alerts } = stopper({ stopTask: fail(status) });
    assert.equal(await s.stop(ID), false);
    assert.equal(s.busy(ID), false);
    assert.deepEqual(alerts, said);
  }
});

test("a task chi can't confirm: the 409 says it wasn't stopped", async () => {
  // As data.js api() throws it: the answer has no detail, so the message is the bare code.
  const refused = Object.assign(new Error("not_verified"), { status: 409, code: "not_verified" });
  const { s, alerts } = stopper({ stopTask: () => Promise.reject(refused) });
  assert.equal(await s.stop(ID), false);
  assert.equal(s.busy(ID), false);
  assert.deepEqual(alerts, ["Not stopped: chi can't confirm that this process is still the task's."]);
  const ended = stopper({ stopTask: () => Promise.reject(Object.assign(new Error("not_running"), { status: 409, code: "not_running" })) });
  await ended.s.stop(ID);
  assert.deepEqual(ended.alerts, []);
});

const failStop = () => () => Promise.reject(Object.assign(new Error("boom"), { status: 502 }));

test("a declined confirm neither posts nor touches the watchers", async () => {
  const { s, calls } = stopper({ confirm: () => false });
  const seen = [];
  s.watch(ID, (busy) => seen.push(busy));
  assert.equal(await s.stop(ID), false);
  assert.deepEqual(calls, []);
  assert.deepEqual(seen, []);
});

test("watch: called when a stop starts and again when it fails", async () => {
  const seen = [];
  const { s } = stopper({ stopTask: failStop() });
  s.watch(ID, (busy) => seen.push(busy));
  await s.stop(ID);
  assert.deepEqual(seen, [true, false]);
});

test("watch: a successful stop calls it once (the key stays in flight)", async () => {
  const seen = [];
  const { s } = stopper();
  s.watch(ID, (busy) => seen.push(busy));
  const first = s.stop(ID);
  assert.deepEqual(seen, [true]); // synchronously, at the add
  await first;
  assert.deepEqual(seen, [true]);
  assert.equal(s.busy(ID), true);
});

test("watch: every watcher of the key is called, in registration order", async () => {
  const seen = [];
  const { s } = stopper({ stopTask: failStop() });
  s.watch(ID, (busy) => seen.push(["a", busy]));
  s.watch(ID, (busy) => seen.push(["b", busy]));
  await s.stop(ID);
  assert.deepEqual(seen, [["a", true], ["b", true], ["a", false], ["b", false]]);
});

test("watch: not called for another task, or for a stop on another session", async () => {
  const seen = [];
  const { s } = stopper();                       // session "s1"
  const other = stopper({ sessionId: () => "s2" });
  s.watch("other-task", (busy) => seen.push(["other", busy]));
  s.watch(ID, (busy) => seen.push(["s1", busy]));
  await s.stop(ID);                              // key s1|ID -> only s1's watcher
  assert.deepEqual(seen, [["s1", true]]);        // "other-task" is untouched
  await other.s.stop(ID);                        // key s2|ID -> s1's watcher untouched
  assert.deepEqual(seen, [["s1", true]]);
});

test("watch: unwatch stops the calls; a re-watch sees the next change", async () => {
  const seen = [];
  const { s } = stopper({ stopTask: failStop() });
  const unwatch = s.watch(ID, (busy) => seen.push(busy));
  unwatch();
  await s.stop(ID);
  assert.deepEqual(seen, []);
  const again = [];
  s.watch(ID, (busy) => again.push(busy));
  await s.stop(ID);
  assert.deepEqual(again, [true, false]);
});

// Running now's Stop posts elsewhere, but it is the same stop: one in-flight set, one confirm, every view in step.
test("a caller's own poster shares the in-flight set, the confirm and the watchers", async () => {
  const asked = [];
  const { s, calls, alerts } = stopper({ confirm: (text) => { asked.push(text); return true; } });
  const seen = [];
  s.watch(ID, (busy) => seen.push(busy));
  const posted = [];
  const post = (id, taskId) => { posted.push([id, taskId]); return Promise.reject(Object.assign(new Error("no"), { status: 502 })); };
  const first = s.stop(ID, "npm test", { post });
  assert.equal(await s.stop(ID), false, "the stage's button meanwhile does nothing");
  assert.equal(await first, false);
  assert.deepEqual([posted, calls, asked, seen, alerts], [[["s1", ID]], [], ["Stop task npm test?"], [true, false], ["no"]]);
  assert.equal(await s.stop(ID), true, "and by default it is today's route");
  assert.deepEqual(calls, [["s1", ID]]);
});
