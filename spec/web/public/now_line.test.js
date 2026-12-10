import { htmlOf } from "./dom_shim.js";
import test from "node:test";
import assert from "node:assert/strict";
import { nowAge, nowAgeText, nowLine, tickNowAges } from "../../../lib/samagotchi/web/public/now_line.js";
import { cardTemplate } from "../../../lib/samagotchi/web/public/lists_view.js";
import { render } from "../../../lib/samagotchi/web/public/vendor/lit-html.js";

const at = "2026-12-10T12:00:00Z";
const t0 = Date.parse(at);

test("nowAge: seconds, minutes, hours, days since; nothing without a time", () => {
  assert.equal(nowAge(at, t0 + 12_000), "12s");
  assert.equal(nowAge(at, t0 + 4 * 60_000), "4m");
  assert.equal(nowAge(at, t0 + 2 * 3_600_000), "2h");
  assert.equal(nowAge(at, t0 + 3 * 86_400_000), "3d");
  assert.equal(nowAge(null, t0), "");
  assert.equal(nowAgeText(at, t0 + 12_000), " · 12s");
  assert.equal(nowAgeText("", t0), "");
});

test("nowLine: each phase's mark and words; ages for running and waiting only", () => {
  assert.deepEqual(nowLine({ phase: "running", text: "rspec spec/foo_spec.rb", tool: "execute", at }),
    { phase: "running", text: "▸ rspec spec/foo_spec.rb", tip: "execute: rspec spec/foo_spec.rb", at });
  assert.equal(nowLine({ phase: "running", text: null, at: null }).text, "▸ working");
  assert.equal(nowLine({ phase: "waiting", kind: "question", text: "Which design: A or B?", at }).text, "? Which design: A or B?");
  assert.deepEqual(nowLine({ phase: "waiting", kind: "approval", text: "approve: execute `rake db:reset`", at }),
    { phase: "waiting", text: "approve: execute `rake db:reset`", tip: "approve: execute `rake db:reset`", at });
  assert.deepEqual(nowLine({ phase: "done", text: "Tests pass now.", at }),
    { phase: "done", text: "✓ Tests pass now.", tip: "Tests pass now.", at: null });
  assert.equal(nowLine({ phase: "failed", text: "rate limit", at }).text, "✗ failed: rate limit");
  assert.equal(nowLine({ phase: "canceled", text: null, at }).text, "■ canceled");
  assert.equal(nowLine(null), null);
  assert.equal(nowLine({ phase: "done", text: "" }), null);
  assert.equal(nowLine({ phase: "other", text: "x" }), null);
});

// A card's two lines, as drawn: its title and line 2 (its tooltip too).
const linesOf = (s, title) => {
  const frag = document.createDocumentFragment();
  render(cardTemplate(s, {}, { title }), frag);
  const line = frag.querySelector(".recap");
  const age = line?.querySelector(".now-age")?.textContent ?? "";
  return { title: frag.querySelector(".preview").textContent, line: line && line.textContent.replace(age, ""), tip: line?.getAttribute("title") };
};

// The three line-2 branches (an untitled card, a recap under a title, a first message under a title).
test("cardTemplate: the now line replaces line 2 in each of its three branches, and only line 2", () => {
  const now = { phase: "running", text: "edit lib/a.rb", tool: "edit", at };
  const untitled = { id: "a", short_id: "a", status: "running", first_preview: "fix the parser", now };
  // Untitled: the first message becomes the title line, the now line line 2.
  assert.deepEqual(linesOf(untitled, "fix the parser"), { title: "fix the parser", line: "\u25b8 edit lib/a.rb", tip: "edit: edit lib/a.rb" });
  assert.equal(linesOf({ ...untitled, now: null }, "fix the parser").title, "Untitled");
  // No first message either ("—"): no "Untitled" swap to make, line 2 is the now line.
  const blank = { id: "d", short_id: "d", status: "running", first_preview: "", now };
  assert.deepEqual(linesOf(blank, "\u2014"), { title: "\u2014", line: "\u25b8 edit lib/a.rb", tip: "edit: edit lib/a.rb" });

  const recapped = { id: "b", short_id: "b", status: "idle", title: "Parser", recap: "The parser was fixed.", now: { phase: "done", text: "Tests pass now." } };
  assert.deepEqual(linesOf(recapped, "Parser"), { title: "Parser", line: "\u2713 Tests pass now.", tip: "Tests pass now." });

  const titled = { id: "c", short_id: "c", status: "idle", title: "Parser", first_preview: "fix the parser", now: { phase: "failed", text: "rate limit" } };
  assert.equal(linesOf(titled, "Parser").line, "\u2717 failed: rate limit");
  // No now: today's line 2.
  assert.equal(linesOf({ ...recapped, now: null }, "Parser").line, "The parser was fixed.");
});

test("cardTemplate: the now line with its tooltip and a ticking age", () => {
  const s = { id: "a", short_id: "a", status: "running", title: "Parser",
    now: { phase: "waiting", kind: "approval", text: "approve: execute `rake db:reset`", at } };
  const frag = document.createDocumentFragment();
  render(cardTemplate(s, {}, { title: "Parser" }), frag);
  const line = frag.querySelector(".recap");
  assert.equal(line.getAttribute("class"), "recap now now-waiting");
  assert.equal(line.getAttribute("title"), "approve: execute `rake db:reset`");
  const age = line.querySelector(".now-age");
  assert.equal(age.getAttribute("data-at"), at);

  const root = document.createElement("div");
  root.appendChild(frag);
  // A hidden page writes nothing; shown again, the next tick catches up.
  Object.defineProperty(document, "hidden", { value: true, configurable: true });
  try {
    tickNowAges(root, t0 + 75_000);
    assert.doesNotMatch(root.querySelector(".now-age").textContent, /1m/);
  } finally {
    delete document.hidden;
  }
  tickNowAges(root, t0 + 75_000);
  assert.equal(root.querySelector(".now-age").textContent, " · 1m");
  assert.match(htmlOf(root), /approve: execute `rake db:reset`<span class="now-age" data-at="2026-12-10T12:00:00Z"> · 1m<\/span>/);
});
