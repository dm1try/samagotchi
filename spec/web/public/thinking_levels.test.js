import test from "node:test";
import assert from "node:assert/strict";
import { modelRows } from "../../../lib/samagotchi/web/public/model_pick.js";
import { thinkingModelFor, thinkingNote } from "../../../lib/samagotchi/web/public/thinking_levels.js";

test("the session's model row is found by alias or host and id, not its displayed name", () => {
  const rows = modelRows({
    default_host: "main",
    models: [
      { name: "model", host: "main", id: "model", thinking: { level: "high", levels: ["low", "high"] } },
      { name: "other:model", host: "other", id: "model", thinking: { level: "low", levels: ["off", "low"] } },
    ],
    aliases: [
      { name: "fast", host: "main", ref: "main:model", thinking: { level: "max", levels: ["off", "max"] } },
    ],
  });

  assert.deepEqual(thinkingModelFor(rows, "main:model"), { level: "high", levels: ["low", "high"] });
  assert.deepEqual(thinkingModelFor(rows, "model"), { level: "high", levels: ["low", "high"] });
  assert.deepEqual(thinkingModelFor(rows, "other:model"), { level: "low", levels: ["off", "low"] });
  assert.deepEqual(thinkingModelFor(rows, "main:model", "fast"), { level: "max", levels: ["off", "max"] });
  assert.equal(thinkingModelFor(rows, "missing:model"), null);
});

test("thinking notes explain offered, unlisted and failed mappings only when runs_at names the asked level", () => {
  const mapped = { level: "max", runs_at: { max: "xhigh" } };
  assert.deepEqual(thinkingNote({ ...mapped, why: "not_offered" }, "max"),
    { id: "sset-thinking-level-note",
      text: "This model has no max: it runs at xhigh, the nearest. Back on a model with max, it is max again." });
  assert.deepEqual(thinkingNote({ ...mapped, why: "not_offered" }),
    { id: "sset-thinking-level-note", text: "This model has no max: it runs at xhigh, the nearest." });
  assert.equal(thinkingNote({ ...mapped, why: "unlisted" }).text,
    "This host doesn't say which levels the model takes: max runs at xhigh.");
  assert.equal(thinkingNote({ ...mapped, why: "failed" }).text,
    "The host's model list couldn't be read: max runs at xhigh for now.");
  assert.equal(thinkingNote({ level: "max", why: "failed" }), null);
});
