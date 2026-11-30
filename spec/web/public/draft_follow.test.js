import "./dom_shim.js";
import test from "node:test";
import assert from "node:assert/strict";
import { continuedDrafts } from "../../../lib/samagotchi/web/public/draft_follow.js";

const at = (day) => `2026-10-0${day}T10:00:00.000Z`;
const link = (id, day, continues = null) => ({ id, created_at: at(day), continues });
const hasIn = (ids) => (id) => ids.includes(id);

test("continuedDrafts: a continued session with a draft hands it to its next link", () => {
  const list = [link("a", 1), link("a2", 2, "a"), link("b", 1)];
  assert.deepEqual(continuedDrafts(list, { has: hasIn(["a", "b"]) }), [["a", "a2"]]);
});

test("continuedDrafts: no draft, nothing to hand over", () => {
  const list = [link("a", 1), link("a2", 2, "a")];
  assert.deepEqual(continuedDrafts(list, { has: hasIn([]) }), []);
});

test("continuedDrafts: the session on view and this tab's in-flight continue are skipped", () => {
  const list = [link("a", 1), link("a2", 2, "a"), link("c", 1), link("c2", 2, "c")];
  const has = hasIn(["a", "c"]);
  assert.deepEqual(continuedDrafts(list, { has, skip: (id) => id === "a" }), [["c", "c2"]]);
  const inFlight = new Set(["c"]);
  assert.deepEqual(continuedDrafts(list, { has, skip: (id) => inFlight.has(id) }), [["a", "a2"]]);
});

test("continuedDrafts: a chain of three takes the draft to the newest link, in one pass, each from once", () => {
  const list = [link("a3", 3, "a2"), link("a", 1), link("a2", 2, "a")];
  assert.deepEqual(continuedDrafts(list, { has: hasIn(["a"]) }), [["a", "a3"]]);
  assert.deepEqual(continuedDrafts(list, { has: hasIn(["a", "a2"]) }), [["a2", "a3"], ["a", "a3"]]);
});

test("continuedDrafts: the chain's end not listed (pruned): the last listed link; a continued link not listed (deleted) is none", () => {
  assert.deepEqual(continuedDrafts([link("a", 1), link("a2", 2, "a"), link("a4", 4, "a3")], { has: hasIn(["a"]) }), [["a", "a2"]]);
  // A delete's draft is dropped (session_actions.js afterDelete) or swept, never moved into the link after it.
  assert.deepEqual(continuedDrafts([link("a2", 2, "a"), link("a3", 3, "a2")], { has: hasIn(["a"]) }), []);
});

test("continuedDrafts: a session that continues itself (a hand-edited file) is no pair", () => {
  assert.deepEqual(continuedDrafts([link("a", 1, "a")], { has: () => true }), []);
});
