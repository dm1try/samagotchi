// Running now, as plain data (the design: ~/.claude/plans/running-work/mockup.html;
// the contract: spec/shared/running_now.json): who may open the list from the
// session bar's status chip, the chip's count, the list's rows and words. A
// row's label and sub line are the worker's; the page adds the time.
//
// Pure. A module of its own: the page's modules are cached at unversioned
// URLs, and a new export on an old module would blank the page.

import { workerPredates } from "./worker_features.js";

// Whether the status chip of the session with these fields (session_state.js)
// opens the list. Not a terminal's session (its chi has no Bridge) nor an
// older worker's. With no worker it does: chi web answers from disk.
export function runningNowOpens({ owner, workerFeatures, bridgeUp }) {
  return owner !== "tui" && !workerPredates(workerFeatures, bridgeUp, "running_now");
}

const TASK = "task:";

// The raw task id of a task's row, else null.
export function taskIdOf(rowId) {
  return rowId.startsWith(TASK) ? rowId.slice(TASK.length) : null;
}

// How many background tasks go on (the chip's "idle · 2"): one chi can't
// tell about (state "unknown") is a row, not a count.
export function runningTaskCount(answer) {
  return (answer?.jobs || []).filter((job) => taskIdOf(job.id) && ["running", "stopping"].includes(job.state)).length;
}

// "0:41", "3:12", "1 h 12 min", "6 d 2 h"; "" for no known start. The twin of
// /running's (the table both are held to: spec/shared/running_now.json).
export function runningTime(ms) {
  if (ms === null || ms === undefined) return "";
  const seconds = Math.floor(ms / 1000);
  const minutes = Math.floor(seconds / 60);
  if (minutes < 60) return `${minutes}:${String(seconds % 60).padStart(2, "0")}`;
  const hours = Math.floor(minutes / 60);
  if (hours < 24) return `${hours} h ${minutes % 60} min`;
  return `${Math.floor(hours / 24)} d ${hours % 24} h`;
}

// The fold's line under the rows: chi's own threads, null without any.
export function threadsText(threads, open) {
  const n = threads.length;
  if (!n) return null;
  return open ? `▾ chi’s own: ${threads.join(", ")}` : `▸ ${n} other chi thread${n === 1 ? "" : "s"}`;
}

const dotOf = (job) => {
  if (job.id.startsWith("service:")) return "service";
  return job.state === "unknown" ? "unknown" : job.waits ? "wait" : "run";
};

// The list's rows for +answer+ (GET running).
// @param at when it came, now: both ms, so a time goes on between two reads
// @param stopping (job) => whether the page asked for its stop already
// @param failed the last read failed: the rows are old, their Stops off
// @return [{job, label, code, detail, link, inner, dot, time, stop: {text, disabled} | null}]
export function runningRows(answer, { at, now, stopping = () => false, failed = false }) {
  return answer.jobs.map((job) => {
    const asked = job.state === "stopping" || stopping(job);
    return {
      job, label: job.label, code: job.code, detail: job.detail, link: job.link_session_id, inner: !!job.parent, dot: dotOf(job),
      time: runningTime(job.elapsed_ms === null ? null : job.elapsed_ms + Math.max(0, now - at)),
      stop: job.stop ? { text: asked ? "Stopping…" : "Stop", disabled: asked || failed } : null,
    };
  });
}
