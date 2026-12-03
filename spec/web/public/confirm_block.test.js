import "./dom_shim.js";
import test from "node:test";
import assert from "node:assert/strict";
import { commandView, drawCommandBubble, keptCommandBubbles } from "../../../lib/samagotchi/web/public/commands.js";
import { confirmBlockOf } from "../../../lib/samagotchi/web/public/confirm_block.js";

const ME = "web:me";
const CONFIRM = {
  line: "/model qwen-3.5 --yes",
  text: "The next turn starts without a prompt cache: qwen-3.5 reads the whole conversation again (about 41k tokens).\n" +
        "Nothing has changed yet: send `/model qwen-3.5 --yes` to apply.",
  title: "Switch to qwen-3.5?",
  body: "The next turn starts without a prompt cache: qwen-3.5 reads the whole conversation again (about 41k tokens). " +
        "Nothing has changed yet.",
  button: "Switch model",
};
const ran = (fields = {}) => ({ type: "command_ran", client_id: ME, line: "/model qwen-3.5", status: "ok",
                                output: `runtime model: gemma-4\nSwitch to qwen-3.5?\n${CONFIRM.text}`, changed: [], confirm: CONFIRM, ...fields });

function drawn(view) {
  const div = document.createElement("div");
  div.dataset.keptFor = "s1";
  drawCommandBubble(div, view);
  return div;
}

test("confirmBlockOf: the worker's title, body and button; an older worker's confirm has none", () => {
  assert.deepEqual(confirmBlockOf(CONFIRM), { title: "Switch to qwen-3.5?", body: CONFIRM.body, button: "Switch model" });
  assert.equal(confirmBlockOf({ line: "/x --yes", text: "Nothing changed yet" }), null);
  assert.equal(confirmBlockOf(null), null);
  assert.equal(confirmBlockOf({ ...CONFIRM, button: undefined }).button, "Apply");
});

test("this tab's own confirm is the warning block: title, body, one button that sends the --yes line", () => {
  const div = drawn(commandView(ran(), ME));
  assert.equal(div.className, "bubble command cache-confirm");
  assert.equal(div.querySelector(".cc-title").textContent, "Switch to qwen-3.5?");
  assert.equal(div.querySelector(".cc-body").textContent, CONFIRM.body);
  assert.ok(div.querySelector(".command-output") === null, "no output: the body says it, without the line to send");
  const buttons = div.querySelectorAll("button");
  assert.equal(buttons.length, 1);
  assert.equal(buttons[0].textContent, "Switch model");
  assert.equal(buttons[0].dataset.confirmLine, "/model qwen-3.5 --yes");
  assert.equal(div.querySelector(":scope > .command-line").textContent, "/model qwen-3.5");
  // Still a kept command bubble (a resync keeps it).
  const history = document.createElement("div");
  history.appendChild(div);
  assert.equal(keptCommandBubbles(history, "s1").length, 1);
});

test("another tab's view of the confirm, and an older worker's, stay today's bubble", () => {
  const other = drawn(commandView(ran({ client_id: "web:other" }), ME));
  assert.equal(other.className, "bubble command");
  assert.ok(other.querySelector("[data-confirm-line]") === null);
  const old = drawn(commandView(ran({ confirm: { line: CONFIRM.line, text: "Nothing changed yet" } }), ME));
  assert.equal(old.className, "bubble command");
  assert.equal(old.querySelector("[data-confirm-line]").textContent, "Apply (restarts the cache)");
});

test("a block drawn again as a plain bubble loses its block look", () => {
  const div = drawn(commandView(ran(), ME));
  drawCommandBubble(div, { label: null, line: "/model qwen-3.5 --yes", text: "runtime model set to qwen-3.5" });
  assert.equal(div.className, "bubble command");
  assert.equal(div.getAttribute("role"), null);
});
