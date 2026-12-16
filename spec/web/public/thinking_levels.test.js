import test from "node:test";
import assert from "node:assert/strict";
import { setThinkingModels, thinkingModelFor, watchThinkingModels } from "../../../lib/samagotchi/web/public/thinking_levels.js";

test("the session's model row is found by alias or host and id, not its displayed name", () => {
  setThinkingModels({
    default_host: "main",
    models: [
      { name: "model", host: "main", id: "model", thinking: { level: "high", levels: ["low", "high"] } },
      { name: "other:model", host: "other", id: "model", thinking: { level: "low", levels: ["off", "low"] } },
    ],
    aliases: [
      { name: "fast", host: "main", ref: "main:model", thinking: { level: "max", levels: ["off", "max"] } },
    ],
  });

  assert.deepEqual(thinkingModelFor("main:model"), { level: "high", levels: ["low", "high"] });
  assert.deepEqual(thinkingModelFor("model"), { level: "high", levels: ["low", "high"] });
  assert.deepEqual(thinkingModelFor("other:model"), { level: "low", levels: ["off", "low"] });
  assert.deepEqual(thinkingModelFor("main:model", "fast"), { level: "max", levels: ["off", "max"] });
  assert.equal(thinkingModelFor("missing:model"), null);
  setThinkingModels(null);
});

test("a model list update notifies panel listeners and unsubscribe stops notifications", () => {
  let updates = 0;
  const unsubscribe = watchThinkingModels(() => { updates += 1; });

  setThinkingModels({ models: [{ name: "q", id: "q" }] });
  assert.equal(updates, 1);
  unsubscribe();
  setThinkingModels({ models: [{ name: "p", id: "p" }] });
  assert.equal(updates, 1);
  setThinkingModels(null);
});
