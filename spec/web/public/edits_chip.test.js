// The ✂ chip (edits_chip.js, messages-edit P4b): only with an edit in force
// (`✂ 37`), a bare ✂ with only chi's own stubs, none otherwise; its dot and
// its on state; drawn by the info bar beside the working set chip, a ⋯
// sheet row "Edits · 37" on a phone.
import { htmlOf } from "./dom_shim.js";
import test from "node:test";
import assert from "node:assert/strict";
import { render } from "../../../lib/samagotchi/web/public/vendor/lit-html.js";
import { editsChipModel, editsChipTemplate, editsRow } from "../../../lib/samagotchi/web/public/edits_chip.js";
import { infoBarHtml } from "../../../lib/samagotchi/web/public/info_bar.js";
import { BAR_ITEMS, barItemKeys, sessionBar } from "../../../lib/samagotchi/web/public/info_bar_model.js";
import { moreRows } from "../../../lib/samagotchi/web/public/more_sheet.js";
import { emptySessionState } from "../../../lib/samagotchi/web/public/session_state.js";

const elOf = (template) => {
  const el = document.createElement("div");
  render(template, el);
  return el;
};

test("editsChipModel: none without an edit or a stub; the count; a bare ✂ for chi's stubs alone; the dot and on", () => {
  assert.equal(editsChipModel(null), null);
  assert.equal(editsChipModel({ count: 0, stubs: 0, waiting: 1 }), null);
  const chip = editsChipModel({ count: 37, stubs: 46, waiting: 0 }, { changed: true });
  assert.equal(chip.text, "✂ 37");
  assert.equal(chip.changed, true);
  assert.equal(chip.on, false);
  assert.match(chip.title, /^Edits: 37 edits in force on what the model is sent, changed since you last looked\. Open the list\.$/);
  assert.equal(editsChipModel({ count: 0, stubs: 3 }).text, "✂");
  assert.equal(editsChipModel({ count: 1, stubs: 0 }, { on: true }).on, true);
});

test("editsChipTemplate: a button with its dot; changed and on as classes", () => {
  const el = elOf(editsChipTemplate(editsChipModel({ count: 2 }, { changed: true, on: true })));
  const button = el.querySelector("button.edits-chip");
  assert.ok(button.classList.contains("changed") && button.classList.contains("on"));
  assert.equal(button.textContent, "✂ 2");
  assert.ok(button.querySelector(".edits-dot"));
  assert.equal(elOf(editsChipTemplate(null)).innerHTML.replace(/<!--[^]*?-->/g, ""), "");
});

test("the info bar draws the chip in the setup group, after the working set's; sessionBar passes it through", () => {
  const bar = { id: "s1", status: "idle", model: { text: "m", title: "m" }, ctx: { text: "ctx 1%", tip: "" }, chain: {}, dir: "/p",
                memories: [], workingSet: { chip: { n: 1, changed: false } }, edits: editsChipModel({ count: 3 }) };
  const el = elOf(infoBarHtml(bar));
  const chip = el.querySelector(".bar-group.setup .edits-chip");
  assert.ok(chip);
  assert.ok(el.querySelector(".ws-chip").compareDocumentPosition(chip) & Node.DOCUMENT_POSITION_FOLLOWING);
  assert.ok(elOf(infoBarHtml({ ...bar, edits: null })).querySelector(".edits-chip") === null);
  const state = { ...emptySessionState(), status: "idle" };
  const made = sessionBar({ id: "s1", state, sessions: [], versions: {}, cardTitle: () => "", continuing: new Set(), restarting: new Set(),
                            streaming: false, running: false, edits: editsChipModel({ count: 3 }) });
  assert.equal(made.bar.edits.text, "✂ 3");
});

test("BAR_ITEMS: the chip folds into ⋯ on a phone; barItemKeys has it only with a chip", () => {
  const item = BAR_ITEMS.find((i) => i.key === "edits");
  assert.equal(item.selector, ".edits-chip");
  assert.equal(item.phone, "menu");
  const base = { id: "s1", status: "idle", model: { text: "m" }, ctx: { text: "c" }, chain: {}, memories: [] };
  assert.ok(barItemKeys({ ...base, edits: editsChipModel({ count: 1 }) }).includes("edits"));
  assert.ok(!barItemKeys(base).includes("edits"));
});

test("the ⋯ sheet's row: Edits · 37, its dot as the chip's", () => {
  assert.deepEqual(editsRow(editsChipModel({ count: 37 })), { key: "edits", label: "Edits", value: "37", go: "edits", attention: null });
  assert.equal(editsRow(editsChipModel({ count: 0, stubs: 2 })).value, "✂");
  assert.equal(editsRow(editsChipModel({ count: 1 }, { changed: true })).attention, "accent");
  const bar = { id: "s1", status: "idle", model: { text: "m", title: "m" }, chain: {}, memories: [], edits: editsChipModel({ count: 37 }) };
  const row = moreRows(bar).find((r) => r.key === "edits");
  assert.equal(`${row.label} · ${row.value}`, "Edits · 37");
  assert.equal(moreRows({ ...bar, edits: null }).find((r) => r.key === "edits"), undefined);
});
