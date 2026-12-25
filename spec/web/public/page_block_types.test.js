// Every block type a page can hold is drawn by chi web: the samples are the
// ones spec/pages_block_types_spec.rb ties to the script's `ui` and to
// `chi page`'s text forms.
import "./dom_shim.js";
import test from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs";
import { render } from "../../../lib/samagotchi/web/public/vendor/lit-html.js";
import { blockTemplate } from "../../../lib/samagotchi/web/public/page_blocks.js";
import { tableTemplate } from "../../../lib/samagotchi/web/public/page_table.js";

const SAMPLES = JSON.parse(fs.readFileSync(new URL("../../fixtures/page_block_samples.json", import.meta.url), "utf8"));

function drawn(block) {
  const root = document.createElement("div");
  render(blockTemplate(block, { table: tableTemplate }), root);
  return root;
}

test("each block type is drawn, none as a block this chi web doesn't draw", () => {
  assert.ok(Object.keys(SAMPLES).length > 0);
  for (const [type, block] of Object.entries(SAMPLES)) {
    const root = drawn(block);
    assert.ok(root.firstElementChild !== null, type);
    assert.ok(root.querySelector(".pg-unknown") === null, type);
  }
});

test("a type it doesn't know is one muted line", () => {
  assert.equal(drawn({ type: "list" }).querySelector(".pg-unknown").textContent, "A list block this chi web doesn't draw.");
});
