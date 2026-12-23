// /stats in chi web (stats_command.js): which lines are it, the read, and
// the bubble with the server's text. The send that calls it: send_turn.test.js.
import "./dom_shim.js";
import test from "node:test";
import assert from "node:assert/strict";
import { createStatsCommand, getStats, isStatsLine } from "../../../lib/samagotchi/web/public/stats_command.js";
import { webLocalReply } from "../../../lib/samagotchi/web/public/commands.js";

const TEXT = "turns:            2\ntool calls:       1 (0 errors)";

// +read+: the stand-in for the route. The draft of s1 holds "/stats".
function harness({ read = async () => ({ text: TEXT }), owner = "worker" } = {}) {
  const drafts = { s1: "/stats", s2: "for the other one" };
  const world = { open: "s1", owner };
  const bubbles = [];
  const asked = [];
  const button = { disabled: false };
  const focused = [];
  const command = createStatsCommand({
    session: () => world.open,
    ownedByTui: () => world.owner === "tui",
    composer: { button, text: (key) => drafts[key], clear: (key) => { drafts[key] = ""; }, focus: () => focused.push(world.open) },
    addCommandBubble: (view) => bubbles.push(view),
    read: (id) => { asked.push(id); return read(id); },
  });
  return { show: command.show, drafts, world, bubbles, asked, button, focused };
}

function held() {
  let settle;
  const promise = new Promise((resolve, reject) => { settle = { resolve, reject }; });
  return { read: () => promise, ...settle };
}

test("isStatsLine takes the lines the page's own reply takes: /stats, any case, words after it", () => {
  for (const line of ["/stats", " /STATS ", "/stats please", "/statsx", "/status", "stats", "", null]) {
    assert.equal(isStatsLine(line), /^\/stats: /.test(webLocalReply(line) ?? ""), String(line));
  }
  assert.equal(isStatsLine("/stats"), true);
  assert.equal(isStatsLine("/statsx"), false);
});

test("getStats reads the session's stats route", async () => {
  const calls = [];
  const answer = await getStats("a/b", { api: async (path, opts) => { calls.push([path, opts.method, opts.body]); return { text: TEXT }; } });
  assert.deepEqual(calls, [["/api/sessions/a%2Fb/stats", "GET", undefined]]);
  assert.equal(answer.text, TEXT);
});

test("the server's text is the command bubble, as it is; the draft goes, the button waits for it", async () => {
  const out = held();
  const h = harness({ read: out.read });
  const showing = h.show("s1", "/stats");
  assert.equal(h.button.disabled, true);
  assert.deepEqual(h.bubbles, []);
  assert.equal(h.drafts.s1, "/stats");
  out.resolve({ text: TEXT });
  await showing;
  assert.deepEqual(h.asked, ["s1"]);
  assert.deepEqual(h.bubbles, [{ label: null, line: "/stats", text: TEXT }]);
  assert.equal(h.drafts.s1, "");
  assert.equal(h.button.disabled, false);
  assert.deepEqual(h.focused, ["s1"]);
});

test("a second Enter while the read is out asks nothing more", async () => {
  const out = held();
  const h = harness({ read: out.read });
  const showing = h.show("s1", "/stats");
  await h.show("s1", "/stats");
  out.resolve({ text: TEXT });
  await showing;
  assert.deepEqual(h.asked, ["s1"]);
  assert.equal(h.bubbles.length, 1);
  await h.show("s1", "/stats");
  assert.equal(h.bubbles.length, 2);
});

test("text typed while it waited stays", async () => {
  const out = held();
  const h = harness({ read: out.read });
  const showing = h.show("s1", "/stats");
  h.drafts.s1 = "and now";
  out.resolve({ text: TEXT });
  await showing;
  assert.equal(h.bubbles.length, 1);
  assert.equal(h.drafts.s1, "and now");
});

test("a failed read: the server's words in a failed bubble, the draft kept, the button back", async () => {
  const words = "the session's worker did not answer, so the stats were not read";
  const h = harness({ read: async () => { throw Object.assign(new Error(words), { status: 504, code: "worker_timeout" }); } });
  await h.show("s1", "/stats");
  assert.deepEqual(h.bubbles, [{ label: null, line: "/stats", text: words, failed: true }]);
  assert.equal(h.drafts.s1, "/stats");
  assert.equal(h.button.disabled, false);
});

test("another session opened meanwhile: nothing is drawn there, no draft changes, the button comes back", async () => {
  for (const end of ["resolve", "reject"]) {
    const out = held();
    const h = harness({ read: out.read });
    const showing = h.show("s1", "/stats");
    h.world.open = "s2";
    out[end](end === "resolve" ? { text: TEXT } : new Error("boom"));
    await showing;
    assert.deepEqual(h.bubbles, [], end);
    assert.deepEqual(h.drafts, { s1: "/stats", s2: "for the other one" }, end);
    assert.equal(h.button.disabled, false, end);
  }
});

test("a terminal took the session meanwhile: the button stays off", async () => {
  const out = held();
  const h = harness({ read: out.read });
  const showing = h.show("s1", "/stats");
  h.world.owner = "tui";
  out.resolve({ text: TEXT });
  await showing;
  assert.equal(h.button.disabled, true);
});
