// The background tasks of a session that go on while no turn runs, as the
// lists say them: a card's and a row's quiet "2 tasks", and the status in
// their tooltips ("idle · 2", "stopped · 1": the status chip's words). The
// number is the summary's running_tasks (work.json, WorkMark), with or without
// a worker; it asks for nothing, so it moves no card and counts in no pill.
//
// Pure. A module of its own: the page's modules are cached at unversioned
// URLs, and a new export on an old module would blank the page.
import { html, nothing } from "./vendor/lit-html.js";

const tasksOf = (summary) => (["idle", "stopped"].includes(summary.status) && summary.running_tasks > 0 ? summary.running_tasks : 0);

// @return {text, title} or null for none
export function taskBadge(summary) {
  const n = tasksOf(summary);
  if (!n) return null;
  const [text, go, them] = n === 1 ? ["1 task", "1 background task goes", "it"] : [`${n} tasks`, `${n} background tasks go`, "them"];
  // Running now has a Stop only with a worker.
  const how = summary.owner === "worker" ? `see or stop ${them}` : `see ${them}; start the session to stop ${them}`;
  return { text, title: `${go} on while no turn runs. Open the session to ${how}.` };
}

export function taskBadgeTemplate(summary) {
  const badge = taskBadge(summary);
  return badge ? html`<span class="tasks" title=${badge.title}>${badge.text}</span>` : nothing;
}

export function statusWords(summary) {
  const n = tasksOf(summary);
  return n ? `${summary.status} · ${n}` : summary.status || "";
}
