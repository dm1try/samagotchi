import test from "node:test";
import assert from "node:assert/strict";
import { CLICK_WAIT_MS, createPressGuard } from "../../../lib/samagotchi/web/public/press_guard.js";

function guard() {
  const on = {};
  const timers = [];
  const target = (name) => ({ addEventListener: (type, fn) => { on[`${name}:${type}`] = fn; } });
  const press = createPressGuard({ doc: target("doc"), win: target("win"),
    later: (fn, ms) => { const timer = { fn, ms }; timers.push(timer); return timer; },
    forget: (timer) => timers.splice(timers.indexOf(timer), 1) });
  const drawn = [];
  return { press, timers, drawn, fire: (type, e = {}) => on[type.includes(":") ? type : `doc:${type}`](e),
    draw: (what) => press.after(() => drawn.push(what)), run: () => timers.splice(0).forEach((t) => t.fn()) };
}

test("with nothing pressed a drawing goes at once", () => {
  const g = guard();
  g.draw("a");
  assert.deepEqual(g.drawn, ["a"]);
});

test("between press and click nothing is drawn; after the click, the newest one", () => {
  const g = guard();
  g.fire("pointerdown", { pointerType: "mouse" });
  g.draw("a");
  g.draw("b");
  g.fire("pointerup", { pointerType: "mouse" });
  g.draw("c");
  assert.deepEqual(g.drawn, [], "the click comes yet");
  g.fire("click");
  assert.deepEqual(g.drawn, [], "after the click's own handlers");
  g.run();
  assert.deepEqual(g.drawn, ["c"]);
});

test("a finger on an element redrawn under it: its end comes on that element alone", () => {
  const g = guard();
  const on = {};
  const target = { addEventListener: (type, fn, opts) => { on[type] = fn; assert.equal(opts.once, true); } };
  g.fire("touchstart", { target });
  g.draw("a");
  on.touchend({ touches: [] });
  assert.equal(g.timers[0].ms, CLICK_WAIT_MS);
  g.run();
  assert.deepEqual([g.drawn, g.press.held()], [["a"], false]);
  g.fire("touchstart", { target });
  on.touchcancel({ touches: [] });
  g.run();
  assert.equal(g.press.held(), false);
});

test("a finger that scrolls: its pointer is cancelled, the finger is still down", () => {
  const g = guard();
  g.fire("pointerdown", { pointerType: "touch" });
  g.fire("touchstart", {});
  g.fire("pointercancel", { pointerType: "touch" });
  g.draw("a");
  assert.deepEqual([g.drawn, g.timers.length], [[], 0]);
  g.fire("touchend", { touches: [{}] });
  assert.equal(g.timers.length, 0, "another finger is down");
  g.fire("touchend", { touches: [] });
  assert.equal(g.timers[0].ms, CLICK_WAIT_MS);
  g.run();
  assert.deepEqual(g.drawn, ["a"]);
});

test("a second press before the first one's click holds on; a press let go outside the window ends", () => {
  const g = guard();
  g.fire("touchstart", {});
  g.fire("touchend", { touches: [] });
  g.fire("touchstart", {});
  g.draw("a");
  assert.equal(g.timers.length, 0);
  g.fire("win:blur");
  g.run();
  assert.deepEqual(g.drawn, ["a"]);
});

test("a right click ends its press: its release goes to the menu", () => {
  const g = guard();
  g.fire("pointerdown", { pointerType: "mouse" });
  g.fire("contextmenu");
  g.draw("a");
  g.run();
  assert.deepEqual(g.drawn, ["a"]);
});
