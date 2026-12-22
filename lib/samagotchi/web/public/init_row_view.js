// The setup row (#initRow) of the open session: init_row.js's tasks, drawn as
// the stream's events change them; a done line stays DONE_MS, fades and goes.
// app.js makes it.

import { DONE_MS, applyInitEvent, dropDone, fadeDone, initRowTemplate, newInitTasks } from "./init_row.js";
import { render } from "./vendor/lit-html.js";

export const FADE_MS = 400;

// @param el #initRow
// @param stillHere () => () => boolean: a guard taken now, false once another
//   session is open (latest.js stillOn): its row isn't this one
// @return {tasks, draw(), onEvent(type, data)}: tasks is init_row.js's state,
//   seeded by session_view.js, which draws after it
export function createInitRow({ el, stillHere, later = (fn, ms) => setTimeout(fn, ms) }) {
  const tasks = newInitTasks();
  function draw() {
    render(initRowTemplate(tasks), el);
    el.hidden = tasks.size === 0;
  }
  function onEvent(type, data) {
    const done = applyInitEvent(tasks, type, data);
    draw();
    if (!done) return;
    const still = stillHere();
    later(() => {
      if (!still()) return;
      fadeDone(tasks, done);
      draw();
      later(() => {
        if (!still()) return;
        dropDone(tasks, done);
        draw();
      }, FADE_MS);
    }, DONE_MS);
  }
  return { tasks, draw, onEvent };
}
