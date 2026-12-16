import "./dom_shim.js";
import test from "node:test";
import assert from "node:assert/strict";
import { hookNoticeLine, hookNoticeTemplate } from "../../../lib/samagotchi/web/public/bubbles.js";
import { isModelMark } from "../../../lib/samagotchi/web/public/model_mark.js";
import { QUIET } from "../../../lib/samagotchi/web/public/quiet_notes.js";
import { elementOf } from "../../../lib/samagotchi/web/public/turn_html.js";

const LIVE = { type: "hook_notice", hook: "model", text: "gemma-4 → qwen-3.5 · Dec 3, 09:31", level: "info", between_turns: true };
const SAVED = { type: "hook_notice", hook: "model", text: LIVE.text, level: "info", in_turn: false, turns_since: 0 };

test("isModelMark: a hook model notice between turns, live or saved; a served follow's row is a turn's", () => {
  assert.equal(isModelMark(LIVE), true);
  assert.equal(isModelMark(SAVED), true);
  assert.equal(isModelMark({ ...SAVED, in_turn: true }), false);
  assert.equal(isModelMark({ hook: "model", text: "host main now serves y (was x)" }), false);
  assert.equal(isModelMark({ ...LIVE, hook: "skills" }), false);
  assert.equal(isModelMark(null), false);
});

test("the mark is a quiet divider with its line, the same live and after a reload, never in a notes row", () => {
  const live = elementOf(hookNoticeTemplate({ ...LIVE, line: hookNoticeLine(LIVE) }));
  const saved = elementOf(hookNoticeTemplate({ ...SAVED, line: hookNoticeLine(SAVED) }));
  assert.equal(live.className, "bubble hook-notice model-mark");
  assert.equal(live.textContent, "model: gemma-4 → qwen-3.5 · Dec 3, 09:31");
  assert.equal(saved.outerHTML, live.outerHTML);
  assert.equal(live.matches(QUIET), false);
  // Any other notice stays a quiet item; a step's row is never a mark.
  const other = elementOf(hookNoticeTemplate({ hook: "skills", between_turns: true, line: "skills: x" }));
  assert.equal(other.matches(QUIET), true);
  const row = elementOf(hookNoticeTemplate({ ...SAVED, line: "model: x" }, { bubble: false }));
  assert.equal(row.className, "hook-notice");
});

test("a failed switch is the same divider with the warn class, told apart from one that worked", () => {
  const failed = { ...SAVED, text: "still glm; deepseek-max: unknown host 'x'", level: "warn" };
  const el = elementOf(hookNoticeTemplate({ ...failed, line: hookNoticeLine(failed) }));
  assert.equal(el.className, "bubble hook-notice model-mark warn");
  assert.equal(el.textContent, "model: still glm; deepseek-max: unknown host 'x'");
});
