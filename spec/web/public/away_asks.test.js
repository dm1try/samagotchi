import test from "node:test";
import assert from "node:assert/strict";
import { AWAY_PATH, LIMIT_MS, createAwayAsks } from "../../../lib/samagotchi/web/public/away_asks.js";

const settle = () => new Promise((resolve) => setImmediate(resolve));
const LIST = { since_s: 7200, fixed: false, rows: [{ id: "a", group: "finished" }] };
const FIXED = { ...LIST, fixed: true };

// The asks over a chi web the test answers: +posts+ is what went to
// POST /api/away, each with its resolve and reject; +told+ what the view got.
function asks() {
  const posts = [];
  const told = [];
  const limits = [];
  const page = createAwayAsks({
    later: (fn, ms) => limits.push({ fn, ms }), forget: (at) => { limits[at - 1].over = true; },
    api: (method, path, body) => new Promise((resolve, reject) => posts.push({ call: [method, path], body, resolve, reject })),
    onList: (list, how) => told.push([list, how]),
  });
  // A presence report's answer: resolves or fails when the test says.
  const report = (body = { look: true }) => {
    let done;
    page.answer(new Promise((resolve, reject) => { done = { resolve, reject }; }), body);
    return done;
  };
  return { ...page, limits, page, posts, told, report };
}
async function known() {
  const a = asks();
  a.report().resolve({ away: null });
  await settle();
  a.told.length = 0;
  return a;
}
const refusal = (status) => Object.assign(new Error("no"), { status });

test("a report's answer is the list; an older one landing late is dropped", async () => {
  const a = asks();
  const older = a.report();
  const newer = a.report({ look: false });
  newer.resolve({ away: LIST });
  await settle();
  older.resolve({ away: null });
  await settle();
  assert.deepEqual(a.told, [[LIST, { look: false, own: false }]]);
});

test("an older chi web (204: an empty answer) has no list, and is never asked to open one", async () => {
  const a = asks();
  a.open("a");
  a.report().resolve({});
  await settle();
  a.open("b");
  await settle();
  assert.deepEqual([a.told, a.posts, a.asking()], [[], [], false]);
  // Updated while the page stays: the next answer has the key.
  a.report().resolve({ away: null });
  await settle();
  a.open("c");
  assert.deepEqual(a.posts.map((p) => p.body), [{ open: "c" }]);
});

test("a failed report is asked again: the page keeps asking until one is answered", async () => {
  const a = asks();
  a.report().reject(new Error("offline"));
  await settle();
  assert.equal(a.asking(), true);
  a.report().resolve({ away: null });
  await settle();
  assert.equal(a.asking(), false);
});

test("null after a list may mean chi web was busy: the page asks once more", async () => {
  const a = asks();
  a.report().resolve({ away: FIXED });
  await settle();
  a.report().resolve({ away: null });
  await settle();
  assert.equal(a.asking(), true);
  a.report().resolve({ away: null });
  await settle();
  assert.equal(a.asking(), false);
});

test("an open goes at once and its answer wins over a report's asked meanwhile", async () => {
  const a = await known();
  const before = a.report();
  a.open("a");
  const during = a.report();
  assert.deepEqual(a.posts.map((p) => [p.call, p.body]), [[["POST", AWAY_PATH], { open: "a" }]]);
  before.resolve({ away: LIST });
  a.posts[0].resolve({ away: null });
  await settle();
  during.resolve({ away: LIST });
  await settle();
  assert.deepEqual(a.told, [[null, { look: false, own: true }]]);
});

test("an open made before the first answer waits for it, and only its own answer is shown", async () => {
  const a = asks();
  const first = a.report();
  a.open("a", { touch: false });
  assert.equal(a.posts.length, 0);
  first.resolve({ away: LIST });
  await settle();
  assert.deepEqual([a.told, a.posts[0].body], [[], { open: "a", touch: false }]);
  a.posts[0].resolve({ away: FIXED });
  await settle();
  assert.deepEqual(a.told, [[FIXED, { look: false, own: true }]]);
});

test("opens go one after the other; one that failed goes again after the next report, no touch any more", async () => {
  const a = await known();
  a.open("a");
  a.open("b");
  assert.equal(a.posts.length, 1);
  a.posts[0].reject(new Error("offline"));
  await settle();
  assert.deepEqual([a.posts.length, a.asking()], [1, true]);
  a.report().resolve({ away: LIST });
  await settle();
  assert.deepEqual(a.posts[1].body, { open: "a", touch: false });
  a.posts[1].resolve({ away: LIST });
  await settle();
  assert.deepEqual(a.posts[2].body, { open: "b" });
  a.posts[2].resolve({ away: null });
  await settle();
  assert.deepEqual([a.told, a.asking()], [[[null, { look: false, own: true }]], false]);
});

test("a refused open (a session gone meanwhile) isn't tried again", async () => {
  const a = await known();
  a.open("a");
  a.posts[0].reject(refusal(404));
  await settle();
  a.report().resolve({ away: null });
  await settle();
  assert.deepEqual([a.posts.length, a.told], [1, [[null, { look: true, own: false }]]]);
});

test("a chi web too busy to keep an open or a Close (503) is told again with the next report; no list shows meanwhile", async () => {
  const a = await known();
  a.open("a");
  a.posts[0].reject(refusal(503));
  await settle();
  assert.deepEqual([a.told, a.asking()], [[], true]);
  a.report().resolve({ away: FIXED });
  await settle();
  assert.deepEqual([a.posts[1].body, a.told], [{ open: "a", touch: false }, []]);
  a.posts[1].resolve({ away: FIXED });
  await settle();
  a.close();
  a.posts[2].reject(refusal(503));
  await settle();
  a.told.length = 0;
  assert.equal(a.asking(), true);
  a.report().resolve({ away: FIXED });
  await settle();
  assert.deepEqual([a.posts[3].body, a.told], [{ close: true }, []]);
  a.posts[3].resolve({ away: null });
  await settle();
  assert.deepEqual([a.told, a.asking()], [[[null, { look: false, own: true }]], false]);
});

test("Close drops the opens still waiting; one that failed twice is given up, and the list is back", async () => {
  const a = await known();
  a.report().resolve({ away: FIXED });
  await settle();
  a.told.length = 0;
  a.open("a");
  a.open("b");
  a.close();
  a.posts[0].resolve({ away: FIXED });
  await settle();
  assert.deepEqual([a.posts[1].body, a.told], [{ close: true }, []]);
  for (const at of [1, 2]) {
    a.posts[at].reject(new Error("offline"));
    await settle();
    a.report().resolve({ away: FIXED });
    await settle();
  }
  assert.deepEqual([a.posts.length, a.told], [3, [[FIXED, { look: true, own: false }]]]);
});

test("an open or a Close that failed is said again for its own list only, not for the next break's", async () => {
  const next = { ...LIST, since_s: 3000 };
  for (const tell of [(a) => a.close(), (a) => a.open("a")]) {
    for (const [answer, posts] of [[next, 1], [FIXED, 2], [null, 2]]) {
      const a = await known();
      a.report().resolve({ away: FIXED });
      await settle();
      tell(a);
      a.posts[0].reject(new Error("offline"));
      await settle();
      a.told.length = 0;
      a.report().resolve({ away: answer });
      await settle();
      assert.equal(a.posts.length, posts);
      assert.deepEqual(a.told, posts === 1 ? [[next, { look: true, own: false }]] : []);
    }
  }
});

test("an open or a report without an answer in ten seconds has failed: the queue goes on, a late answer counts no more", async () => {
  const a = await known();
  a.open("a");
  a.open("b");
  const late = a.limits.at(-1);
  assert.deepEqual([late.ms, a.limits.filter((l) => !l.over).length], [LIMIT_MS, 1], "one that was answered needs no limit");
  late.fn();
  await settle();
  assert.equal(a.asking(), true);
  a.posts[0].resolve({ away: LIST });
  await settle();
  assert.deepEqual(a.told, []);
  a.report().resolve({ away: LIST });
  await settle();
  assert.deepEqual(a.posts[1].body, { open: "a", touch: false });

  const b = asks();
  const hung = b.report();
  b.limits.at(-1).fn();
  await settle();
  assert.equal(b.asking(), true);
  hung.resolve({ away: LIST });
  await settle();
  assert.deepEqual(b.told, []);
});
