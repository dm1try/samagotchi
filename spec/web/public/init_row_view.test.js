import "./dom_shim.js";
import test from "node:test";
import assert from "node:assert/strict";
import { createInitRow, FADE_MS } from "../../../lib/samagotchi/web/public/init_row_view.js";
import { DONE_MS } from "../../../lib/samagotchi/web/public/init_row.js";

function row() {
  const el = document.createElement("div");
  const timers = [];
  let open = "a";
  const view = createInitRow({ el, stillHere: () => { const at = open; return () => open === at; }, later: (fn, ms) => timers.push({ fn, ms }) });
  return { el, view, timers, leave: () => { open = "b"; }, lines: () => [...el.querySelectorAll(".init-task")].map((line) => line.className) };
}
const task = { bundle: "mcp", id: "m1", label: "Starting" };

test("a done line stays, fades and goes; the row hides with its last line", () => {
  const { el, view, timers, lines } = row();
  view.draw();
  assert.equal(el.hidden, true);
  view.onEvent("plugin_init_started", task);
  assert.deepEqual([el.hidden, lines()], [false, ["init-task running"]]);
  view.onEvent("plugin_init_finished", { ...task, ok: true });
  assert.deepEqual([timers.map((t) => t.ms), lines()], [[DONE_MS], ["init-task done"]]);
  timers.shift().fn();
  assert.deepEqual([timers.map((t) => t.ms), lines()], [[FADE_MS], ["init-task done fading"]]);
  timers.shift().fn();
  assert.deepEqual([el.hidden, lines()], [true, []]);
});

test("a fade for a session no longer open changes nothing", () => {
  const { view, timers, lines, leave } = row();
  view.onEvent("plugin_init_started", task);
  view.onEvent("plugin_init_finished", { ...task, ok: true });
  leave();
  timers.shift().fn();
  assert.deepEqual([timers.length, lines()], [0, ["init-task done"]]);
});
