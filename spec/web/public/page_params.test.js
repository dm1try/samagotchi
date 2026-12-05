// A page's params (page_params.js): the stored list, the values shown, and
// the words naming the choices a run asked for.
import test from "node:test";
import assert from "node:assert/strict";
import { askedText, pageParams, shownValues } from "../../../lib/samagotchi/web/public/page_params.js";

const NOW = Date.parse("2026-11-23T12:00:00Z");
const ago = (minutes) => new Date(NOW - minutes * 60_000).toISOString();
const PERIOD = { name: "days", label: "Period", value: "7", choices: [
  { value: "7", label: "7 days" }, { value: "14", label: "14 days" }, { value: "30", label: "30 days" }] };
const GROUP = { name: "group", label: "Group by", value: "model", choices: [
  { value: "model", label: "Model" }, { value: "day", label: "Day" }] };

test("a page's params: the stored list for a page that ran, [] otherwise; the shown values", () => {
  const ran = { ran_at: ago(2), params: [PERIOD, GROUP] };
  assert.deepEqual(pageParams(ran), [PERIOD, GROUP]);
  assert.deepEqual(pageParams({ ran_at: null, params: [PERIOD] }), []);
  assert.deepEqual(pageParams({ ran_at: ago(2) }), []);
  assert.deepEqual(pageParams({ ran_at: ago(2), params: "x" }), []);
  assert.deepEqual(pageParams(null), []);
  assert.deepEqual(shownValues(ran), { days: "7", group: "model" });
  assert.deepEqual(shownValues({ ran_at: ago(2), params: [] }), {});
});

test("the asked-for words name only the choices that differ from the kept result's, by their labels", () => {
  const page = { ran_at: ago(2), params: [PERIOD, GROUP] };
  assert.equal(askedText(page, null), "");
  assert.equal(askedText(page, { days: "7", group: "model" }), "");
  assert.equal(askedText(page, { days: "30", group: "model" }), "Period: 30 days");
  assert.equal(askedText(page, { days: "30", group: "day" }), "Period: 30 days, Group by: Day");
  assert.equal(askedText(page, { days: "90" }), "Period: 90");
  assert.equal(askedText({ ran_at: ago(2), params: [{ ...PERIOD, label: undefined }] }, { days: "14" }), "days: 14 days");
});
