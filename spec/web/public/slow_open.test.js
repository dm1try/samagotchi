import test from "node:test";
import assert from "node:assert/strict";
import { SLOW_OPEN_MS, createSlowOpen } from "../../../lib/samagotchi/web/public/slow_open.js";
import { getSession } from "../../../lib/samagotchi/web/public/data.js";

// A page whose clock, paint and visibility the test moves; +told+ is what chi web got.
function fakePage() {
  const page = { ms: 5000, hidden: false, told: [], paints: [] };
  page.slow = createSlowOpen({
    tell: (slow) => page.told.push(slow), now: () => page.ms, painted: (fn) => page.paints.push(fn), hidden: () => page.hidden,
  });
  page.paint = (after = 0) => { page.ms += after; page.paints.splice(0).forEach((fn) => fn()); };
  return page;
}

// A read answered +wait+ ms after it went out and read +read+ ms later, through data.js.
function read(page, id, { wait, read: reading, length = "1200000" }) {
  const answer = { ok: true, status: 200, headers: new Headers(length ? { "Content-Length": length } : {}),
    json: async () => { page.ms += reading; return { replay: [{}, {}, {}], messages: [{ content: "secret" }] }; } };
  return getSession(id, { marks: page.slow.asked(id), fetchImpl: async () => { page.ms += wait; return answer; } });
}

test("a slow open is told once, in its parts, with no text of the session", async () => {
  const page = fakePage();
  page.slow.start("s1");
  page.slow.drawn("s1", await read(page, "s1", { wait: 400, read: 900 }));
  assert.deepEqual(page.told, [], "not before it is painted");
  page.paint(250);
  assert.deepEqual(page.told, [{ id: "s1", ms: 1550, wait_ms: 400, read_ms: 900, draw_ms: 250, events: 3, sent_bytes: 1200000, tries: 1 }]);

  // The same session read again later (a dropped stream): no open.
  assert.equal(page.slow.asked("s1"), null);
  page.slow.drawn("s1", {});
  page.paint(5000);
  assert.equal(page.told.length, 1);
});

test("an open below the limit, one left for another session and one in the background are not told", async () => {
  const page = fakePage();
  page.slow.start("s1");
  page.slow.drawn("s1", await read(page, "s1", { wait: 10, read: 10 }));
  page.paint(SLOW_OPEN_MS - 21);
  page.slow.start("s1");
  const left = await read(page, "s1", { wait: 3000, read: 10 });
  page.slow.start("s2");
  page.slow.drawn("s1", left);
  page.hidden = true;
  page.slow.start("s3");
  assert.equal(page.slow.asked("s3"), null);
  page.paint();
  assert.deepEqual(page.told, []);
});

test("a read that failed first counts in the whole and the tries; no Content-Length leaves the bytes out", async () => {
  const page = fakePage();
  page.slow.start("s1");
  await assert.rejects(getSession("s1", { marks: page.slow.asked("s1"), fetchImpl: async () => { throw new Error("offline"); } }));
  page.ms += 3000;
  page.slow.drawn("s1", await read(page, "s1", { wait: 100, read: 20, length: null }));
  page.paint(30);
  assert.deepEqual(page.told, [{ id: "s1", ms: 3150, wait_ms: 100, read_ms: 20, draw_ms: 30, events: 3, tries: 2 }]);
});
