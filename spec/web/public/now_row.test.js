import { htmlOf } from "./dom_shim.js";
import test from "node:test";
import assert from "node:assert/strict";
import { tickNowAges } from "../../../lib/samagotchi/web/public/now_line.js";
import { nowAgeTemplate } from "../../../lib/samagotchi/web/public/now_row.js";
import { render } from "../../../lib/samagotchi/web/public/vendor/lit-html.js";

const at = "2026-12-10T12:00:00Z";
const t0 = Date.parse(at);
const secs = (n) => t0 + n * 1000;

test("nowAgeTemplate: the age with its start; nothing without one", () => {
  const root = document.createElement("div");
  render(nowAgeTemplate(at, secs(12)), root);
  assert.equal(htmlOf(root.cloneNode(true)), '<div><span class="now-age" data-at="2026-12-10T12:00:00Z"> · 12s</span></div>');
  render(nowAgeTemplate(null, secs(12)), root);
  assert.equal(root.textContent, "");
});

test("nowAgeTemplate: drawn again in place after a tick moved it, the same span shows the new age", () => {
  const root = document.createElement("div");
  render(nowAgeTemplate(at, secs(12)), root);
  const span = root.querySelector(".now-age");
  tickNowAges(root, secs(15));
  assert.equal(span.textContent, " · 15s");
  render(nowAgeTemplate(at, secs(16)), root);
  assert.ok(root.querySelector(".now-age") === span);
  assert.equal(span.textContent, " · 16s");
});
