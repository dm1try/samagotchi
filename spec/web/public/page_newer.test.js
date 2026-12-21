// Whether a page's last run is newer than the result on screen
// (page_newer.js), from the page's JSON and its row in the list.
import test from "node:test";
import assert from "node:assert/strict";
import { lastRunAt, newerRun, newerText } from "../../../lib/samagotchi/web/public/page_newer.js";

const T1 = "2026-12-22T10:00:00Z";
const T2 = "2026-12-22T10:05:00Z";
const T3 = "2026-12-22T10:09:00Z";
const row = (fields = {}) => ({ name: "usage", state: "ok", ran_at: T1, failed_at: null, ...fields });
const page = (fields = {}) => ({ name: "usage", state: "ok", ran_at: T1, error: null, ...fields });

test("the last run is the later of the good run and the failure, in a page and in a row", () => {
  assert.equal(lastRunAt(page()), Date.parse(T1));
  assert.equal(lastRunAt(page({ state: "failed", error: { message: "x", at: T2 } })), Date.parse(T2));
  assert.equal(lastRunAt(row({ state: "failed", failed_at: T2 })), Date.parse(T2));
  assert.equal(lastRunAt(page({ state: "never_ran", ran_at: null })), null);
  assert.equal(lastRunAt(null), null);
});

test("a later good run is a result, a later failure a failed one", () => {
  assert.equal(newerRun(page(), row({ ran_at: T2 })), "result");
  assert.equal(newerRun(page(), row({ state: "failed", failed_at: T2 })), "failed");
  // The failure on screen was fixed since; it failed again since.
  const failed = page({ state: "failed", error: { message: "x", at: T2 } });
  assert.equal(newerRun(failed, row({ ran_at: T3 })), "result");
  assert.equal(newerRun(failed, row({ state: "failed", failed_at: T3 })), "failed");
});

test("the same run, an older row (a list read before my own Refresh) and no row are nothing new", () => {
  assert.equal(newerRun(page(), row()), null);
  assert.equal(newerRun(page({ ran_at: T2 }), row()), null);
  assert.equal(newerRun(page({ state: "failed", error: { message: "x", at: T2 } }), row({ state: "failed", failed_at: T2 })), null);
  assert.equal(newerRun(page(), undefined), null);
  assert.equal(newerRun(null, row()), null);
});

test("a page that never ran: its first run is new, a row that never ran isn't", () => {
  const never = page({ state: "never_ran", ran_at: null });
  assert.equal(newerRun(never, row()), "result");
  assert.equal(newerRun(never, row({ state: "failed", ran_at: null, failed_at: T1 })), "failed");
  assert.equal(newerRun(never, row({ state: "never_ran", ran_at: null })), null);
});

test("the words", () => {
  assert.equal(newerText("result"), "new result, tap to see");
  assert.equal(newerText("failed"), "the last run failed, tap to see");
});
