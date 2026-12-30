import test from "node:test";
import assert from "node:assert/strict";
import { exampleOf, offeredDraft, startCommands } from "../../../lib/samagotchi/web/public/start_commands.js";

test("startCommands reads the owner's body data; none, or what doesn't read, is an empty list", () => {
  const cap = { name: "/cap", description: "cap it: /cap 5", source: "cost-cap" };
  assert.deepEqual(startCommands({ coreCommands: "/help /model", startCommands: JSON.stringify([cap, null, { name: "/x" }]) }),
    { core: ["/help", "/model"], offered: [cap] });
  for (const data of [{}, { startCommands: "{" }, { startCommands: "{}" }]) assert.deepEqual(startCommands(data), { core: [], offered: [] });
});

test("offeredDraft: a lone offered command stays with a space for its words", () => {
  const offered = [{ name: "/cap", description: "x" }];
  assert.deepEqual(["/cap", "/cap ", "/cap 5", "/help"].map((line) => offeredDraft(line, offered)), ["/cap ", "/cap ", null, null]);
});

test("exampleOf: from the name's last use to the end, else the words", () => {
  assert.equal(exampleOf({ name: "/cap", description: "cap /cap costs: /cap 5" }), "/cap 5");
  assert.equal(exampleOf({ name: "/cap", description: "cap the cost" }), "cap the cost");
});
