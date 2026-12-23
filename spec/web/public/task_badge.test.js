import test from "node:test";
import assert from "node:assert/strict";
import { htmlOf } from "./dom_shim.js";
import { chainRowsTemplate, foldChains } from "../../../lib/samagotchi/web/public/chains.js";
import { familyRowsTemplate } from "../../../lib/samagotchi/web/public/families_view.js";
import { cardTemplate } from "../../../lib/samagotchi/web/public/lists_view.js";
import { families } from "../../../lib/samagotchi/web/public/sessions_list.js";
import { statusWords, taskBadge } from "../../../lib/samagotchi/web/public/task_badge.js";
import { render } from "../../../lib/samagotchi/web/public/vendor/lit-html.js";

const markupOf = (template) => {
  const frag = document.createDocumentFragment();
  render(template, frag);
  return htmlOf(frag);
};
const session = (id, extra = {}) => ({ id, short_id: id, status: "idle", owner: "worker", updated_at: "2026-12-23T10:00:00Z", ...extra });
// The badges' texts in the order a card or a row draws them.
const badges = (html) => [...html.matchAll(/class="(attn|tasks|owner)[^"]*"[^>]*>([^<]*)</g)].map((m) => m[2]);

test("the badge's words: one task or some, of an idle session or a stopped one", () => {
  assert.deepEqual(taskBadge(session("a", { running_tasks: 1 })), {
    text: "1 task", title: "1 background task goes on while no turn runs. Open the session to see or stop it." });
  assert.deepEqual(taskBadge(session("a", { running_tasks: 2 })), {
    text: "2 tasks", title: "2 background tasks go on while no turn runs. Open the session to see or stop them." });
  // With no worker nothing can stop them: Running now's own words.
  assert.deepEqual(taskBadge(session("a", { running_tasks: 1, owner: null })), {
    text: "1 task", title: "1 background task goes on while no turn runs. Open the session to see it; start the session to stop it." });
  assert.equal(taskBadge(session("a", { running_tasks: 2, owner: null, status: "stopped" })).text, "2 tasks");
  for (const s of [session("a"), session("a", { running_tasks: null }), session("a", { running_tasks: 0 }),
    session("a", { running_tasks: 2, status: "running" }), session("a", { running_tasks: 2, status: "error" })]) {
    assert.equal(taskBadge(s), null);
  }
});

test("a tooltip's status words: the chip's", () => {
  assert.equal(statusWords(session("a", { running_tasks: 2 })), "idle · 2");
  assert.equal(statusWords(session("a", { running_tasks: 1, status: "stopped" })), "stopped · 1");
  assert.equal(statusWords(session("a")), "idle");
  assert.equal(statusWords(session("a", { running_tasks: 2, status: "running" })), "running");
  assert.equal(statusWords({ id: "a" }), "");
});

test("a card says its tasks before live, beside a waiting badge too, and in its tooltip", () => {
  const card = markupOf(cardTemplate(session("a", { running_tasks: 2 }), {}, { title: "T" }));
  assert.deepEqual(badges(card), ["2 tasks", "live"]);
  assert.match(card, /title="a · updated 2026-12-23T10:00:00Z · idle · 2"/);
  const waiting = session("a", { running_tasks: 1, pending_question: { id: "q", kind: "continue" } });
  assert.equal(badges(markupOf(cardTemplate(waiting, {}, { title: "T" }))).at(-1), "1 task");
  assert.deepEqual(badges(markupOf(cardTemplate(session("a"), {}, { title: "T" }))), ["live"]);
});

test("a delegate's row and a chain's row say them too", () => {
  const child = session("c", { parent_id: "p", delegate: true, running_tasks: 2 });
  const row = markupOf(familyRowsTemplate(families([session("p"), child])[0]));
  assert.deepEqual(badges(row), ["2 tasks", "live"]);
  assert.match(row, /title="c · idle · 2"/);

  const earlier = session("d1", { created_at: "2026-12-22T10:00:00Z", archived: true, running_tasks: 1 });
  const head = session("d2", { created_at: "2026-12-23T10:00:00Z", continues: "d1" });
  const link = markupOf(chainRowsTemplate(foldChains(families([head]), [head, earlier])[0]));
  assert.deepEqual(badges(link), ["1 task"]);
  assert.match(link, /title="d1 · idle · 1/);
});
