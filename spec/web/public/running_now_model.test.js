import test from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import {
  runningNowOpens, runningRows, runningTaskCount, runningTime, taskIdOf, threadsText,
} from "../../../lib/samagotchi/web/public/running_now_model.js";

const { answers, times } = JSON.parse(readFileSync(new URL("../../shared/running_now.json", import.meta.url), "utf8"));
const rows = (name, opts = {}) => runningRows(answers[name], { at: 0, now: 0, ...opts });

test("a time's words are the shared table's; no known start, no words", () => {
  for (const { elapsed_ms: ms, text } of times) assert.equal(runningTime(ms), text);
  assert.equal(runningTime(null), "");
});

test("the chip counts the background tasks that run or stop, not the ones chi can't tell about", () => {
  const counts = Object.fromEntries(Object.entries(answers).map(([name, answer]) => [name, runningTaskCount(answer)]));
  assert.deepEqual(counts, {
    "a turn waits for a task": 1, "a turn runs a step": 0, "a ! command is stopping": 0, "a ! command that moved to a task": 1,
    "an unknown task": 0, "a service beside a task": 1, "no worker": 1,
  });
  const task = answers["no worker"].jobs[0];
  assert.equal(runningTaskCount({ jobs: [task, { ...task, state: "stopping" }] }), 2);
  assert.equal(runningTaskCount(null), 0);
});

test("the rows: their dot, their place, a time that goes on from the answer, and a Stop only where the job has one", () => {
  const brief = (list) => list.map((r) => [r.label, r.dot, r.inner, r.time, r.stop?.text ?? null]);
  assert.deepEqual(brief(rows("a turn waits for a task", { now: 2000 })), [
    ["Turn: fix the flaky spec", "wait", false, "3:14", "Stop"], ["npm test", "run", false, "3:12", "Stop"]]);
  assert.deepEqual(brief(rows("a turn runs a step")), [
    ["Turn: why is the import slow?", "run", false, "0:41", "Stop"], ["ruby bench/import.rb", "run", true, "0:22", null]]);
  assert.deepEqual(brief(rows("an unknown task")), [
    ["npm run dev", "unknown", false, "6 d 2 h", null], ["task 9c0d1e2f", "unknown", false, "", null]]);
  assert.deepEqual(brief(rows("no worker")), [["npm run build", "run", false, "4:20", null]]);
  assert.deepEqual(brief(runningRows({ jobs: answers["a service beside a task"].services }, { at: 0, now: 1000 })), [
    ["chrome", "service", false, "1 h 12 min", null]]);
});

test("a Stop is off while it is asked for, by the worker's word or the page's own, and while the list can't be read", () => {
  const stops = (name, opts) => rows(name, opts).map((r) => r.stop);
  assert.deepEqual(stops("a ! command is stopping"), [{ text: "Stopping…", disabled: true }]);
  assert.deepEqual(stops("a turn waits for a task", { stopping: (job) => job.id === "turn:t-1" }),
                   [{ text: "Stopping…", disabled: true }, { text: "Stop", disabled: false }]);
  assert.deepEqual(stops("a turn runs a step", { failed: true }), [{ text: "Stop", disabled: true }, null]);
});

test("the fold's line: how many chi threads, or which; none without one", () => {
  const threads = answers["a turn waits for a task"].other_threads;
  assert.equal(threadsText(threads, false), "▸ 3 other chi threads");
  assert.equal(threadsText(threads, true), "▾ chi’s own: attached context, bridge, heartbeat");
  assert.equal(threadsText(["bridge"], false), "▸ 1 other chi thread");
  assert.equal(threadsText([], false), null);
});

test("a task row's id without its prefix; no other row has one", () => {
  assert.equal(taskIdOf("task:20261223101500-1a2b3c4d"), "20261223101500-1a2b3c4d");
  assert.equal(taskIdOf("turn:t-1"), null);
});

test("the list opens for a session with no worker or one that has it, never a terminal's", () => {
  assert.equal(runningNowOpens({ owner: null, workerFeatures: [], bridgeUp: false }), true);
  assert.equal(runningNowOpens({ owner: "worker", workerFeatures: ["running_now"], bridgeUp: true }), true);
  assert.equal(runningNowOpens({ owner: "worker", workerFeatures: [], bridgeUp: true }), false);
  assert.equal(runningNowOpens({ owner: "tui", workerFeatures: [], bridgeUp: false }), false);
});
