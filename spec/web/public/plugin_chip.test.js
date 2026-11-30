import { htmlOf } from "./dom_shim.js";
import test from "node:test";
import assert from "node:assert/strict";
import { pluginChipModel, pluginChipOpens, pluginPopoverTemplate } from "../../../lib/samagotchi/web/public/plugin_chip.js";
import { render } from "../../../lib/samagotchi/web/public/vendor/lit-html.js";

const NOW = Date.parse("2026-11-30T12:00:00Z");
const ago = (s) => new Date(NOW - s * 1000).toISOString();
const chip = (over = {}) => ({ key: "chip:cost-cap/cap", bundle: "cost-cap", name: "cap", label: "cap · $4.10 of $5.00",
  state: "warn", dot: false, title: "cost-cap: 82% of this session's cap", at: null,
  body_html: "<p>This session has used <strong>$4.10</strong> of its <strong>$5.00</strong> cap.</p>\n<p>At the cap the turn pauses.</p>",
  actions: [{ label: "Raise to $10", command: "/cap 10", primary: true }, { label: "Turn the cap off", command: "/cap off" }],
  ...over });
const drawn = (template) => {
  const div = document.createElement("div");
  render(template, div);
  return div;
};

test("pluginChipModel: the label, a ticking age only with a time, core's looks, the dot, whether it opens", () => {
  assert.deepEqual(pluginChipModel(chip(), NOW), { name: "chip:cost-cap/cap", label: "cap · $4.10 of $5.00", state: "warn",
    dot: false, title: "cost-cap: 82% of this session's cap", opens: true });
  assert.equal(pluginChipModel(chip({ at: ago(180) }), NOW).label, "cap · $4.10 of $5.00 · 3m");
  assert.equal(pluginChipModel(chip({ at: ago(180) }), NOW + 60_000).label, "cap · $4.10 of $5.00 · 4m");
  assert.equal(pluginChipModel(chip({ state: "error" }), NOW).state, "error");
  assert.equal(pluginChipModel(chip({ state: "purple" }), NOW).state, "ok");
  assert.equal(pluginChipModel(chip({ dot: true }), NOW).dot, true);
  assert.equal(pluginChipModel(chip({ title: null }), NOW).title, "cap · $4.10 of $5.00");
  const label = chip({ body_html: "", actions: [] });
  assert.equal(pluginChipOpens(label), false);
  assert.equal(pluginChipModel(label, NOW).opens, false);
  assert.equal(pluginChipOpens(chip({ body_html: "" })), true);
  assert.equal(pluginChipOpens(chip({ actions: [] })), true);
});

test("pluginPopoverTemplate: the name and bundle, the text, a command button per action (the primary solid), ×", () => {
  const el = drawn(pluginPopoverTemplate(chip(), NOW));
  assert.equal(el.querySelector(".ctx-pop-head strong").textContent, "cap");
  assert.equal(el.querySelector(".ctx-pop-kind").textContent, "cost-cap");
  assert.ok(el.querySelector('.ctx-pop-close[data-act="close"]'));
  assert.equal(el.querySelector(".ctx-plugin-body strong").textContent, "$4.10");
  const buttons = [...el.querySelectorAll(".ctx-plugin-btn")];
  assert.deepEqual(buttons.map((b) => [b.className, b.dataset.act, b.dataset.command, b.textContent]),
                   [["ctx-plugin-btn primary", "plugin-command", "/cap 10", "Raise to $10"],
                    ["ctx-plugin-btn", "plugin-command", "/cap off", "Turn the cap off"]]);
  assert.ok(el.querySelector(".ctx-plugin-opens") === null);
  // Nothing of a card's classes: what selects .card-action posts the command or counts the card as asking.
  assert.ok(el.querySelector(".card-action") === null);
});

test("pluginPopoverTemplate: a url action is a link to a new tab whose host is named; a bad address is left out", () => {
  const el = drawn(pluginPopoverTemplate(chip({ actions: [{ label: "Billing", url: "https://openrouter.ai/credits" },
                                                          { label: "Bad", url: "javascript:alert(1)" }] }), NOW));
  const links = [...el.querySelectorAll("a.ctx-plugin-btn")];
  assert.deepEqual(links.map((a) => [a.getAttribute("href"), a.target, a.rel, a.title]),
                   [["https://openrouter.ai/credits", "_blank", "noopener noreferrer", "openrouter.ai"]]);
  assert.equal(el.querySelector(".ctx-plugin-opens").textContent, "opens openrouter.ai");
  assert.match(htmlOf(el), /Billing/);
  assert.doesNotMatch(htmlOf(el), /Bad/);
});

test("pluginPopoverTemplate: no text and no buttons draw neither; a time shows how long ago", () => {
  const el = drawn(pluginPopoverTemplate(chip({ body_html: "", actions: [], at: ago(120) }), NOW));
  assert.ok(el.querySelector(".ctx-plugin-body") === null);
  assert.ok(el.querySelector(".ctx-plugin-actions") === null);
  assert.equal(el.querySelector(".ctx-pop-kind").textContent, "cost-cap · 2m ago");
});
