// Running now's page parts, wired in one call from app.js: the list behind
// the status chip (running_now.js), when it is read, its Stops, the chip's
// "idle · N" (store.current.runningTasks), and the page's one task stopper
// (task_stop.js), which the stage's "stop task" buttons share.
//
// The owner's only (viewer.can("session_controls")): a participant's page
// gets none of it, and no read. Nor does a session whose chip is plain text
// (running_now_model.js runningNowOpens).
//
// - Open: a read at once, then OPEN_MS after each answer.
// - Closed, for the chip's count: when the session's payload is drawn or its
//   worker comes or goes, at a turn's end and a `!` command's (it may have
//   moved to a background task), after a `/running stop PID` and a finished
//   task's note, when the page is in view again, after a Stop; and every CLOSED_MS while tasks run and a worker answered
//   (with none, each read loads the session's file: its card's new number asks for one), or the last read failed:
//   its count went, and nothing else may ever bring it back.
// - A page out of view reads nothing.
// - One read counts, the newest (latest.js): another session, or a read
//   after a Stop, makes the one still out stale.
//
// A module of its own: the page's modules are cached at unversioned URLs,
// and a new export on an old module would blank the page.

import { isShellCommandLine } from "./kept_commands.js";
import { createLatest, stillOn } from "./latest.js";
import { createRunningNow } from "./running_now.js";
import { getRunning, stopRunning } from "./running_now_data.js";
import { runningNowOpens, runningTaskCount, taskIdOf } from "./running_now_model.js";
import { createTaskStopper, quietFailure } from "./task_stop.js";

const OPEN_MS = 2000;
const CLOSED_MS = 15_000;
const always = () => true;
const RUNNING_WITH_WORDS = /^\/running\s+\S/;
// A finished task's note (TaskFinishNote's note_id): no other note's id starts so.
const TASK_NOTE = /^task-/;
// The events after which other work may run, and which of them count.
const ENDS = {
  turn_completed: always, turn_canceled: always, turn_failed: always,
  command_ran: (data) => isShellCommandLine(data?.line) || RUNNING_WITH_WORDS.test(data?.line ?? ""),
  context_added: (data) => TASK_NOTE.test(data?.note_id ?? ""),
};
const UNREAD = Object.freeze({ answer: null, at: 0, failed: false });
const NONE = Object.freeze({ on: false, taskStop: null, observe: (handlers) => handlers });

// @param store the session store (session_store.js); el #infoText (the chip's row)
// @param api {getRunning, stopRunning}, and stopTask, the stage's (the specs')
// @return {on, taskStop, observe}: on, the page has the list (info_bar_model.js sessionBar's
//   runningNow); taskStop, the stopper for the stage's rows; observe(handlers), the stream's
//   handlers with the turns', commands' and tasks' ends noted
export function wireRunningNow({ viewer, store, el, api = { getRunning, stopRunning }, confirm = (text) => globalThis.confirm(text),
  alert = (text) => globalThis.alert(text), doc = document, win = window }) {
  if (!viewer.can("session_controls")) return NONE;
  const session = () => store.selected;
  const opens = () => runningNowOpens(store.current);
  const visible = () => doc.visibilityState !== "hidden";
  const taskStop = createTaskStopper({ sessionId: session, features: () => store.current.workerFeatures, stopTask: api.stopTask, confirm, alert });
  const latest = createLatest(session);
  // The session followed ({id, key}: the state a read is for), null until its payload is drawn.
  let followed = null;
  let read = UNREAD;
  let out = false;
  let timer = null;
  // The turns and commands whose stop was asked for here, until their row leaves (a task's: taskStop's).
  let asked = new Set();
  // The listed tasks' watches on taskStop: a stop begun on the stage shows here.
  const watches = new Map();

  const list = createRunningNow({
    el, session, opens, doc, win, state: () => read,
    stopping: (job) => asked.has(job.id) || (!!taskIdOf(job.id) && taskStop.busy(taskIdOf(job.id))),
    onOpen: () => {
      read = UNREAD;
      list.draw();
      refresh();
    },
    onClose: () => {
      if (read.failed) count(0);
      schedule();
    },
    onStop: stop,
  });

  function count(n) {
    store.update({ current: { runningTasks: n } });
  }

  // The next read by the clock: one timer, and none while a read is out.
  function schedule() {
    clearTimeout(timer);
    if (out || !followed || !opens() || !visible()) return;
    if (list.isOpen()) timer = setTimeout(refresh, OPEN_MS);
    else if (read.failed || (read.answer?.live && runningTaskCount(read.answer) > 0)) timer = setTimeout(refresh, CLOSED_MS);
  }

  async function refresh() {
    clearTimeout(timer);
    if (!followed || !opens() || !visible()) return;
    const fresh = latest.begin();
    out = true;
    let answer = null;
    try {
      answer = await api.getRunning(session());
    } catch (_) { /* said in the open list; closed, the count goes */ }
    if (!fresh()) return;
    out = false;
    if (answer) {
      read = { answer, at: Date.now(), failed: false };
      asked = new Set([...asked].filter((id) => answer.jobs.some((job) => job.id === id)));
      watch(answer.jobs);
      count(runningTaskCount(answer));
    } else {
      read = { ...read, failed: true };
      if (!list.isOpen()) count(0);
    }
    list.draw();
    schedule();
  }

  function watch(jobs) {
    const ids = jobs.map((job) => taskIdOf(job.id)).filter(Boolean);
    for (const [id, unwatch] of watches) {
      if (ids.includes(id)) continue;
      unwatch();
      watches.delete(id);
    }
    for (const id of ids) if (!watches.has(id)) watches.set(id, taskStop.watch(id, () => list.draw()));
  }

  // A row's Stop. A task's goes through the shared stopper (its confirm, its
  // in-flight set, its alert); a turn's and a command's ask nothing, as
  // their Stops on the stage. Then a read, also after a refusal.
  async function stop(job) {
    const id = session();
    const still = stillOn(session);
    const taskId = taskIdOf(job.id);
    if (taskId) {
      let posted = false;
      const post = () => { posted = true; return api.stopRunning(id, job.id); };
      await taskStop.stop(taskId, job.label, { post });
      if (!posted) return;
    } else {
      const mine = asked;
      mine.add(job.id);
      list.draw();
      try {
        await api.stopRunning(id, job.id);
      } catch (e) {
        // The set may be a newer one's by now (a read pruned it): both.
        mine.delete(job.id);
        if (still()) asked.delete(job.id);
        list.draw();
        if (!quietFailure(e)) alert(e.message);
      }
    }
    if (still()) refresh();
  }

  // Another session, or none drawn yet: nothing of the last one stays.
  function forget() {
    latest.drop();
    out = false;
    clearTimeout(timer);
    read = UNREAD;
    asked = new Set();
    watch([]);
    if (list.isOpen()) list.close();
    count(0);
  }

  // The bar's redraw: the session's payload drawn (its edits' numbers are its own then, as edits_wiring.js), its
  // worker come or gone, or a worker that has the list or hasn't.
  store.on("infoBar", () => {
    const id = session();
    const { llmEdits, bridgeUp } = store.current;
    const key = id && llmEdits?.session === id ? `${bridgeUp}|${opens()}` : null;
    // With no worker nothing says that a task ended, but the session's card (chi web looks).
    const listed = bridgeUp ? null : store.sessions.find((s) => s.id === id)?.running_tasks ?? null;
    if (key === null || id !== followed?.id) {
      if (followed) forget();
      followed = null;
    }
    if (key !== null && key !== followed?.key) {
      followed = { id, key, listed };
      if (!bridgeUp || !opens()) count(0);
      refresh();
    } else if (key !== null && listed !== followed.listed) {
      followed.listed = listed;
      refresh();
    }
    list.refresh();
  });

  doc.addEventListener("visibilitychange", () => { if (visible()) refresh(); });

  return {
    on: true,
    taskStop,
    observe(handlers) {
      const wrapped = { ...handlers };
      for (const [type, counts] of Object.entries(ENDS)) {
        wrapped[type] = (data) => {
          const result = handlers[type]?.(data);
          // A snapshot's replay is what the page just drew.
          if (!data?.replayed && counts(data)) refresh();
          return result;
        };
      }
      return wrapped;
    },
  };
}
