// A closed opening's words and whether it takes a row (opening_words.js).
import "./dom_shim.js";
import test from "node:test";
import assert from "node:assert/strict";

const { ROW_LABEL_CHARS, isDelegateReport, openingLine, takesRow } = await import("../../../lib/samagotchi/web/public/opening_words.js");

test("openingLine: the first line as sent, a quote or a code block skipped, plain words; none left is empty", () => {
  assert.equal(openingLine("Read the CI log for main.\nSkip known flakes."), "Read the CI log for main.");
  assert.equal(openingLine("\n> Error: timeout\n> at x.js:1\n\nsame bug as yesterday?"), "same bug as yesterday?");
  assert.equal(openingLine("```ruby\n# not this\nputs 1\n```\nRun **this** one"), "Run this one");
  assert.equal(openingLine("~~~\ncode\n~~~"), "");
  assert.equal(openingLine("> only a quote"), "");
  assert.equal(openingLine("# Heading first\nbody"), "Heading first");
  assert.equal(openingLine(null), "");
});

test("takesRow: more than one line, or one line longer than a row's label; a short one-line item takes none", () => {
  assert.equal(takesRow("done, tests green"), false);
  assert.equal(takesRow("done\n"), false, "a trailing newline adds no line");
  assert.equal(takesRow("x".repeat(ROW_LABEL_CHARS)), false);
  assert.equal(takesRow("x".repeat(ROW_LABEL_CHARS + 1)), true);
  assert.equal(takesRow("two\nlines"), true);
});

test("isDelegateReport: by its data-source", () => {
  const el = document.createElement("div");
  assert.equal(isDelegateReport(el), false);
  el.setAttribute("data-source", "delegate_report");
  assert.equal(isDelegateReport(el), true);
  assert.equal(isDelegateReport(null), false);
});
