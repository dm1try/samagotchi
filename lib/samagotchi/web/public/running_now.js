// Running now: the list the session bar's status chip opens, a popover at the
// chip and a bottom sheet on a phone (chip_popover.js): the turn and its
// step, the `!` command, the background tasks and setup, each with its time
// and a Stop where it has one, then the servers a bundle keeps (Services:
// no Stop, not counted), and chi's own threads behind a fold. The design:
// ~/.claude/plans/running-work/mockup.html. It only draws: when to read and
// how to stop is running_wiring.js, the words running_now_model.js.
//
// A module of its own: the page's modules are cached at unversioned URLs,
// and a new export on an old module would blank the page.

import { createChipPopover } from "./chip_popover.js";
import { sessionHash } from "./route.js";
import { runningRows, threadsText } from "./running_now_model.js";
import { repeat } from "./vendor/directives/repeat.js";
import { html, nothing, render } from "./vendor/lit-html.js";

const STOP = "stop:";

function rowTemplate(row) {
  const { stop } = row;
  const detail = row.link ? html`<a href=${sessionHash(row.link)}>${row.detail}</a>` : row.detail;
  return html`<div class=${`rn-row ${row.dot}${row.inner ? " in" : ""}`}><i class="rn-dot" aria-hidden="true"></i><div class="rn-what"
    ><b class=${row.code ? "code" : ""} title=${row.label}>${row.label}</b><small>${detail}</small></div><span class="rn-time">${row.time}</span>${stop
      ? html`<button type="button" class="rn-stop" data-act=${STOP + row.job.id} aria-label=${`${stop.text} ${row.label}`} ?disabled=${stop.disabled}>${stop.text}</button>` : nothing}</div>`;
}

// The line in place of the rows, or over old ones; null: none.
function sayText({ answer, failed }) {
  if (failed) return "Could not read what is running.";
  if (!answer) return "Loading…";
  return answer.jobs.length ? null : "Nothing is running.";
}

// @param el #infoText (the chip's row); session(): the open session's id
// @param opens() whether the chip opens the list (running_now_model.js runningNowOpens)
// @param state() {answer (GET running's, null: none yet), at (when it came), failed (the last read)}
// @param stopping(job) whether its stop was asked for on the page
// @param onOpen(), onClose(), onStop(job)
// @return {isOpen, draw (a new state), refresh (the bar was redrawn), close, pop}
export function createRunningNow({ el, session, opens, state, stopping, onOpen, onClose, onStop, doc = document, win = window }) {
  let foldOpen = false;
  let clock = null;
  // What gives the open list its size: it is placed again when this changes.
  let shape = null;

  const shell = createChipPopover({
    id: "runningNow", className: "ctx-popover running-now", width: 520, el, anchor: "button.status", sheet: true, label: "Running now",
    summary: () => (opens() ? {} : null), session, doc, win,
    show: (_data, opening) => {
      if (opening) {
        foldOpen = false;
        shape = null;
      }
      paint();
    },
    onOpen: () => {
      clock = setInterval(paint, 1000);
      onOpen();
    },
    onClose: () => {
      clearInterval(clock);
      onClose();
    },
    onAct: (act) => {
      if (act === "fold") {
        foldOpen = !foldOpen;
        return draw();
      }
      const job = state().answer?.jobs.find((j) => STOP + j.id === act);
      return job && onStop(job);
    },
  });

  function paint() {
    const { answer, at, failed } = state();
    const rows = answer ? runningRows(answer, { at, now: Date.now(), stopping, failed }) : [];
    // None from a worker of before services.
    const services = answer ? runningRows({ jobs: answer.services || [] }, { at, now: Date.now(), failed }) : [];
    const say = sayText({ answer, failed });
    const fold = answer ? threadsText(answer.other_threads, foldOpen) : null;
    render(html`<div class="rn-head"><strong>Running now</strong>${answer ? html`<span class="rn-count">${rows.length}</span>` : nothing}</div>${say
      ? html`<div class="rn-say" role="status">${say}</div>` : nothing}${repeat(rows, (row) => row.job.id, rowTemplate)}${services.length
      ? html`<div class="rn-sec">Services</div>${repeat(services, (row) => row.job.id, rowTemplate)}` : nothing}${fold
      ? html`<button type="button" class="rn-fold" data-act="fold" aria-expanded=${foldOpen ? "true" : "false"}>${fold}</button>` : nothing}`, shell.pop);
    return JSON.stringify([say, [...rows, ...services].map((row) => [row.job.id, row.detail]), fold]);
  }

  function draw() {
    if (!shell.isOpen()) return;
    const now = paint();
    if (now === shape) return;
    shape = now;
    shell.replace();
  }

  return { isOpen: shell.isOpen, draw, refresh: shell.refresh, close: () => shell.close(), pop: shell.pop };
}
