import "./dom_shim.js";
import test from "node:test";
import assert from "node:assert/strict";
import { groupChipModel, groupListTemplate, groupRows, isGroup } from "../../../lib/samagotchi/web/public/context_groups.js";
import { chipsTemplate } from "../../../lib/samagotchi/web/public/context_chips.js";
import { render } from "../../../lib/samagotchi/web/public/vendor/lit-html.js";
import { execFileSync } from "node:child_process";
import path from "node:path";
import { fileURLToPath } from "node:url";

const here = path.dirname(fileURLToPath(import.meta.url));
const lib = path.join(here, "../../../lib/samagotchi/web/public");

const drawn = (template) => {
  const div = document.createElement("div");
  render(template, div);
  return div;
};

const NOW = Date.parse("2026-11-30T12:00:00Z");
const ago = (s) => new Date(NOW - s * 1000).toISOString();
const pr = (n, over = {}) => ({ name: `pr-${n}`, scope: "session", kind: "cmd", every_seconds: 300, summary: `PR ${n}`, error: null,
  fetched_at: ago(240), has_text: true, unread: false, muted: false, provider: "github-pr", group: "PRs", ...over });
const plain = (name, over = {}) => ({ ...pr(0, over), name, provider: null, group: null, ...over });
const shape = (entries) => entries.map((entry) => (isGroup(entry) ? [entry.key, entry.rows.map((r) => r.name)] : entry.name));

test("one source of a bundle keeps its own chip; two or more are one group at the first one's place, among the others", () => {
  assert.deepEqual(shape(groupRows([pr(1), plain("ci")])), ["pr-1", "ci"]);
  assert.deepEqual(shape(groupRows([plain("a"), pr(1), plain("ci"), pr(2), pr(3)])),
                   ["a", ["group:github-pr", ["pr-1", "pr-2", "pr-3"]], "ci"]);
  const [group] = groupRows([pr(1), pr(2)]);
  assert.deepEqual([group.label, group.provider], ["PRs", "github-pr"]);
});

test("muted sources are left out before counting; a bundle with no label and a source with no bundle never group", () => {
  assert.deepEqual(shape(groupRows([pr(1), pr(2, { muted: true })])), ["pr-1"]);
  assert.deepEqual(shape(groupRows([pr(1, { group: null }), pr(2, { group: null })])), ["pr-1", "pr-2"]);
  assert.deepEqual(shape(groupRows([plain("a"), plain("b")])), ["a", "b"]);
});

test("two bundles make two groups, each at its own first source", () => {
  const issue = (n) => pr(n, { name: `issue-${n}`, provider: "tracker", group: "Issues" });
  assert.deepEqual(shape(groupRows([issue(1), pr(1), issue(2), pr(2)])),
                   [["group:tracker", ["issue-1", "issue-2"]], ["group:github-pr", ["pr-1", "pr-2"]]]);
});

test("the group chip: label, count and the newest age; the worst state; a dot when any is unread", () => {
  const model = (rows) => groupChipModel(groupRows(rows)[0], NOW);
  const chip = model([pr(1, { fetched_at: ago(600) }), pr(2, { fetched_at: ago(120), unread: true }), pr(3)]);
  assert.deepEqual([chip.name, chip.state, chip.dot], ["group:github-pr", "unread", true]);
  const el = drawn(chipsTemplate([chip]));
  assert.equal(el.querySelector(".ctx-chip").textContent, "PRs 3 · 2m");
  assert.equal(el.querySelector(".ctx-count").textContent, "3");
  assert.equal(el.querySelectorAll(".ctx-dot").length, 1);
  assert.equal(chip.title, "3 sources · github-pr · a change the agent hasn't read");
  // A failure is worse than an unread change; the dot stays.
  const failing = model([pr(1, { unread: true }), pr(2, { error: "gh: not logged in" })]);
  assert.deepEqual([failing.state, failing.dot, failing.title], ["error", true, "2 sources · github-pr · 1 of them failed their last refresh"]);
  assert.equal(model([pr(1), pr(2)]).state, "ok");
  assert.equal(model([pr(1), pr(2, { has_text: false, fetched_at: null })]).state, "ok");
  const empty = model([pr(1, { has_text: false, fetched_at: null }), pr(2, { has_text: false, fetched_at: null })]);
  assert.equal(empty.state, "empty");
  assert.equal(drawn(chipsTemplate([empty])).textContent, "PRs 2");
});

test("the group's list: one button per source with its name, summary or failure, age and dot; no group action", () => {
  const group = groupRows([pr(1, { unread: true, fetched_at: ago(120) }), pr(2, { error: "gh: not logged in", fetched_at: ago(1560) }),
                           pr(3, { has_text: false, summary: null, fetched_at: null })])[0];
  const el = drawn(groupListTemplate(group, NOW));
  assert.equal(el.querySelector("strong").textContent, "PRs");
  assert.equal(el.querySelector(".ctx-pop-kind").textContent, "3 sources · github-pr");
  const rows = [...el.querySelectorAll("button.ctx-group-row")];
  assert.deepEqual(rows.map((row) => [row.dataset.act, row.dataset.member, row.className,
                                     row.querySelector(".ctx-group-sum").textContent, row.querySelector(".ctx-group-age").textContent]),
                   [["member", "pr-1", "ctx-group-row unread", "PR 1", "2m"],
                    ["member", "pr-2", "ctx-group-row error", "last refresh failed: gh: not logged in", "26m"],
                    ["member", "pr-3", "ctx-group-row empty", "no text yet", ""]]);
  assert.equal(rows[0].querySelectorAll(".ctx-dot").length, 1);
  assert.equal(el.querySelectorAll(".ctx-dot").length, 1);
  assert.deepEqual([...el.querySelectorAll("[data-act]")].map((b) => b.dataset.act), ["close", "member", "member", "member"]);
});

// A fresh node that imports +first+, then +second+: a top-level use of the other side's binding throws in one order.
function loadInOrder(first, second) {
  const code = `await import(${JSON.stringify(path.join(here, "dom_shim.js"))});
    const a = await import(${JSON.stringify(path.join(lib, first))});
    const b = await import(${JSON.stringify(path.join(lib, second))});
    console.log(Object.keys(a).length > 0 && Object.keys(b).length > 0 ? "loaded" : "empty");`;
  return execFileSync(process.execPath, ["--input-type=module", "-e", code], { encoding: "utf8" }).trim();
}

test("context_groups.js and context_chips.js load in either order (their import cycle)", () => {
  assert.equal(loadInOrder("context_groups.js", "context_chips.js"), "loaded");
  assert.equal(loadInOrder("context_chips.js", "context_groups.js"), "loaded");
});
