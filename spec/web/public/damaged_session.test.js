import { htmlOf } from "./dom_shim.js";
import test from "node:test";
import assert from "node:assert/strict";
import { damagedBadge, damagedIn, damagedNotice } from "../../../lib/samagotchi/web/public/damaged_session.js";
import { cardTemplate } from "../../../lib/samagotchi/web/public/lists_view.js";
import { familyRowsTemplate } from "../../../lib/samagotchi/web/public/families_view.js";
import { families } from "../../../lib/samagotchi/web/public/sessions_list.js";
import { render } from "../../../lib/samagotchi/web/public/vendor/lit-html.js";

const markupOf = (template) => {
  const frag = document.createDocumentFragment();
  render(template, frag);
  return htmlOf(frag);
};
const WORDS = "messages-0badc0de.jsonl holds 101 of its 106 committed bytes";
const broken = { id: "b1234567-0000", short_id: "b1234567", status: "error", updated_at: "2026-12-10T11:58:00Z", damaged: WORDS };

test("a broken session's badge: the error look, can't open, its words in the tooltip; none for a healthy one", () => {
  assert.equal(markupOf(damagedBadge(broken)), `<span class="error-badge" title="${WORDS}">can't open: file damaged</span>`);
  assert.equal(markupOf(damagedBadge({ id: "h" })), "");
});

test("a broken session's card and family row wear it in place of the error badge", () => {
  const card = markupOf(cardTemplate(broken, {}, { title: "plan review" }));
  assert.match(card, /can't open: file damaged/);
  assert.doesNotMatch(card, />error</);
  const fam = families([{ id: "p", short_id: "p" }, { ...broken, parent_id: "p", delegate: true }])[0];
  const rows = markupOf(familyRowsTemplate(fam));
  assert.match(rows, /can't open: file damaged/);
  assert.doesNotMatch(rows, />error</);
});

test("the notice names the session and the words; a row's words by id", () => {
  assert.equal(damagedNotice(broken.id, WORDS),
    `Can't open session b1234567: its file is damaged (${WORDS}).`);
  assert.equal(damagedIn([{ id: "h" }, broken], broken.id), WORDS);
  assert.equal(damagedIn([{ id: "h" }], "h"), null);
  assert.equal(damagedIn(undefined, "h"), null);
  // A worker runs it: its next save heals the file, so a tap opens it.
  assert.equal(damagedIn([{ ...broken, owner: "worker" }], broken.id), null);
});
