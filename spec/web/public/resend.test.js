// The lines an earlier page left without an answer (resend.js), over the real
// drafts and storage: what goes again, to where, and what comes back.
import "./dom_shim.js";
import test from "node:test";
import assert from "node:assert/strict";
import { createDrafts } from "../../../lib/samagotchi/web/public/drafts.js";
import { createResend } from "../../../lib/samagotchi/web/public/resend.js";
import { keepUnanswered, newSendId, unanswered } from "../../../lib/samagotchi/web/public/unanswered.js";

const refusal = (code, status = 409) => Object.assign(new Error(`why ${code}`), { code, status });

function setup({ open = "s1", answer = async () => ({ enqueued_id: "e1" }), who = "owner", typed = "", leaving = false, read = async () => ({}) } = {}) {
  localStorage.clear();
  const promptEl = document.createElement("textarea");
  let chips = [];
  const armed = [];
  const log = [];
  const calls = [];
  const drafts = createDrafts({
    promptEl, view: { chips: () => chips, setChips: (list) => { chips = list; } }, shownKey: () => open, rearm: (what) => armed.push(what),
  });
  drafts.show(open);
  if (typed) drafts.setText(open, typed);
  const sentIds = new Set();
  const send = (kind) => (id, line, opts) => { calls.push([kind, id, line, opts]); return answer(id, line); };
  const resend = createResend({
    drafts, api: { sendTurn: send("turn"), sendCommand: send("command"), getSession: read }, clientId: "web:2", who, session: () => open, sentIds,
    leaving: { soon: () => leaving }, actions: () => ({ resent: (...args) => log.push(["resent", ...args]) }),
    addCommandBubble: ({ line, text }) => log.push(["bubble", line, text]), select: (id) => log.push(["select", id]),
    followWokenWorker: () => log.push("follow"), resync: async () => log.push("resync"), refreshHistory: () => {},
    toast: (text, action) => log.push(["toast", text, action?.label ?? null]),
  });
  const entry = (fields = {}) => {
    const kept = { id: newSendId(), session: "s1", who: "owner", kind: "turn", send: "hello", request: { images: [], history: true, delivery: null }, line: "hello", at: Date.now(), ...fields };
    keepUnanswered(kept);
    return kept;
  };
  return { drafts, promptEl, armed, log, calls, resend, sentIds, entry, chips: () => chips };
}

test("newSendId: a v4 UUID, each its own", () => {
  assert.match(newSendId(), /^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/);
  assert.notEqual(newSendId(), newSendId());
});

test("a line sent less than a minute ago goes again as it was, with its id; taken, nothing is left of it", async () => {
  const h = setup();
  const { id } = h.entry({ request: { images: [{ file: "a.png" }], history: true, delivery: "queue", revises: { turn_id: "t" }, revise: { turn_id: "t", label: "L" } } });
  await h.resend.run();
  assert.deepEqual(h.calls, [["turn", "s1", "hello", { images: [{ file: "a.png" }], history: true, delivery: "queue", revises: { turn_id: "t" }, clientId: "web:2", sendId: id, resend: true }]]);
  assert.deepEqual([unanswered(), h.log, h.sentIds.has("e1"), h.promptEl.value], [[], ["follow"], true, ""]);
});

test("one of another session goes there, the page stays; a command as a command, a button's lets go of it", async () => {
  const h = setup();
  h.entry({ session: "s2", kind: "command", send: "/btw about t1\nwhy?", line: "why?", request: { card: true } });
  await h.resend.run();
  assert.deepEqual(h.calls[0].slice(0, 3), ["command", "s2", "/btw about t1\nwhy?"]);
  assert.deepEqual(h.log, [["resent", "s2", "/btw about t1\nwhy?"]]);
});

test("chi had it: the open session is read again; a finished command says that it ran", async () => {
  const h = setup({ answer: async () => ({ known: true, state: "done", outcome: "completed" }) });
  h.entry({ kind: "command", send: "/title x", line: "/title x", request: {} });
  await h.resend.run();
  assert.deepEqual(h.log, ["resync", ["bubble", "/title x", "already ran"]]);
});

test("refused (the session was stopped): back in its session's draft with its id, said", async () => {
  const h = setup({ answer: async () => { throw refusal("session_stopped"); } });
  const { id } = h.entry();
  await h.resend.run();
  assert.equal(h.promptEl.value, "hello");
  assert.equal(h.log[0][1], "Your message to s1 wasn't sent again: the session is stopped. It is in its draft. Enter there sends it and starts the session again");
  assert.equal(h.drafts.sending("s1", "hello"), id);

  const other = setup({ answer: async () => { throw refusal("not_live", 503); }, typed: "mine" });
  other.entry({ session: "s2" });
  other.entry();
  await other.resend.run();
  assert.deepEqual([other.drafts.text("s2"), other.promptEl.value], ["hello", "mine\nhello"]);
  assert.deepEqual(other.log.map((l) => l[2]).sort(), ["Open", null]);
  const said = (id) => other.log.find((l) => l[1].includes(`message to ${id}`))[1];
  assert.match(said("s2"), /^No answer yet .* Enter is safe if you change nothing: it won't run twice$/, "the first try may still run");
  assert.match(said("s1"), /is back in its draft, with the text that was there\. chi may already have it: check the session/, "its id is gone");
  assert.ok(!said("s1").includes("safe"));
});

test("refused by a stopped or an archived session: words that are true for who reads them", async () => {
  const words = async (code, { who = "owner", kind = "turn" } = {}) => {
    const h = setup({ who, answer: async () => { throw refusal(code); } });
    h.entry({ who, kind });
    await h.resend.run();
    return h.log[0][1].split("again: ")[1];
  };
  assert.equal(await words("session_archived"), "the session is archived. It is in its draft. Enter there sends it and brings the session back");
  assert.equal(await words("session_archived", { kind: "command" }), "the session is archived. It is in its draft. Unarchive the session to run it");
  for (const why of ["stopped", "archived"]) {
    assert.equal(await words(`session_${why}`, { who: "participant" }), `the session is ${why}. It is in its draft. Only its owner can start it again`);
  }
});

test("it waits in a stopped session: out of the box, and said", async () => {
  for (const [open, label] of [["s1", null], ["s9", "Open"]]) {
    const h = setup({ open, answer: async () => ({ enqueued_id: "e1", known: true, state: "queued", waits_in: "stopped" }) });
    h.entry();
    await h.resend.run();
    assert.deepEqual([h.promptEl.value, h.drafts.text("s1"), unanswered()], ["", "", []]);
    assert.deepEqual(h.log[0], ["toast", "Your message to s1 wasn't sent twice. It waits in the stopped session and runs when that starts again", label]);
  }
});

test("its images come back with it", async () => {
  const h = setup({ answer: async () => { throw refusal("session_stopped"); } });
  h.entry({ request: { images: [{ file: "a.png", name: "a" }], history: true, delivery: null } });
  await h.resend.run();
  assert.deepEqual(h.chips().map((c) => [c.name, c.ref.file, c.session]), [["a", "a.png", "s1"]]);
});

test("a session that is gone: the start page's draft", async () => {
  const h = setup({ answer: async () => { throw refusal("not_found", 404); } });
  h.entry();
  await h.resend.run();
  assert.deepEqual([h.drafts.text(""), h.promptEl.value, unanswered()], ["hello", "", []]);
});

test("chi had it and it didn't get through: back in the draft, for a new id", async () => {
  const h = setup({ answer: async () => ({ known: true, state: "removed" }) });
  const { id } = h.entry();
  await h.resend.run();
  assert.equal(h.promptEl.value, "hello");
  assert.match(h.log[0][1], /taken back/);
  assert.notEqual(h.drafts.sending("s1", "hello"), id);
});

test("chi dropped it (its worker crashed on it twice): the text is back, said, and the next Enter is a new send", async () => {
  const h = setup({ answer: async () => ({ known: true, state: "failed" }) });
  const { id } = h.entry();
  await h.resend.run();
  assert.deepEqual([h.promptEl.value, unanswered()], ["hello", []]);
  assert.deepEqual(h.log, [["toast", "Your message to s1 wasn't sent again. chi had it already and it failed. Enter sends it again.", null]]);
  assert.notEqual(h.drafts.sending("s1", "hello"), id);
});

test("over a minute old: not sent, back in the draft with its id and what was armed", async () => {
  const h = setup();
  const verify = { turn_id: "t", quote: "q" };
  const { id } = h.entry({ at: Date.now() - 61_000, request: { images: [], verify } });
  await h.resend.run();
  assert.deepEqual([h.calls, h.promptEl.value, h.armed, h.log], [[], "hello", [{ verify, revise: null }], []]);
  assert.equal(h.drafts.sending("s1", "hello", { request: { verify } }), id);
});

test("over a minute old, under a text of the draft: its id is gone, so chi may have it already", async () => {
  const h = setup({ typed: "mine" });
  h.entry({ at: Date.now() - 61_000 });
  await h.resend.run();
  assert.equal(h.promptEl.value, "mine\nhello");
  assert.match(h.log[0][1], /chi may already have it: check the session/);
});

test("over a minute old and its session deleted: in the start page's draft, said; one that can't be asked keeps its own", async () => {
  const at = Date.now() - 61_000;
  const h = setup({ read: async () => { throw refusal("not_found", 404); } });
  h.entry({ session: "s2", at });
  h.entry({ at, send: "here", line: "here" });
  await h.resend.run();
  assert.deepEqual([h.calls, h.drafts.text(""), h.drafts.text("s2"), h.promptEl.value, unanswered()], [[], "hello", "", "here", []]);
  assert.deepEqual(h.log, [["toast", "Session s2 is gone; your message is in the new-session draft", null]]);
  const off = setup({ read: async () => { throw new TypeError("Failed to fetch"); } });
  off.entry({ session: "s2", at });
  await off.resend.run();
  assert.deepEqual([off.drafts.text(""), off.drafts.text("s2")], ["", "hello"]);
});

test("answered in another tab meanwhile: nothing comes back; this page ends too: the entry waits for the next one", async () => {
  const h = setup({ answer: async () => { localStorage.clear(); throw refusal("session_stopped"); } });
  h.entry();
  await h.resend.run();
  assert.deepEqual([h.promptEl.value, h.log], ["", []]);
  const ends = setup({ leaving: true, answer: async () => { throw new TypeError("Failed to fetch"); } });
  ends.entry();
  await ends.resend.run();
  assert.deepEqual([ends.promptEl.value, unanswered().length], ["", 1]);
});

test("a session's lines go in their order, one after the other; another page's kind of viewer sends none of them", async () => {
  const h = setup();
  h.entry({ send: "two", line: "two", at: Date.now() });
  h.entry({ send: "one", line: "one", at: Date.now() - 1000 });
  await h.resend.run();
  assert.deepEqual(h.calls.map((c) => c[2]), ["one", "two"]);
  const invited = setup({ who: "participant" });
  invited.entry();
  await invited.resend.run();
  assert.deepEqual([invited.calls, unanswered().length], [[], 1]);
});

test("an entry that can't be read is removed", () => {
  localStorage.clear();
  localStorage.setItem("chi_unanswered:x", "{oops");
  localStorage.setItem("chi_unanswered:y", JSON.stringify({ id: "y" }));
  assert.deepEqual([unanswered(), localStorage.length], [[], 0]);
});
