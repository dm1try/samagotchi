// The owner's participants as the page still needs them (participants_feed.js): their names for the author badges,
// and a claim link's target; and participants_panel.js' shims for a cached older importer. Their panel is the
// participants bundle's view panel (view_panel.test.js; its rows and forms are the bundle's: its own specs).
import { htmlOf } from "./dom_shim.js";
import test from "node:test";
import assert from "node:assert/strict";
import { createParticipantsFeed } from "../../../lib/samagotchi/web/public/participants_feed.js";
import { chipTemplate, createParticipantsControl } from "../../../lib/samagotchi/web/public/participants_panel.js";
import { authorBadge, nameUnnamedBadges, participantName, setParticipantNames, UNNAMED } from "../../../lib/samagotchi/web/public/participant_names.js";
import { render } from "../../../lib/samagotchi/web/public/vendor/lit-html.js";

const NOW = Date.parse("2026-10-23T12:00:00Z");
const iso = (ms) => new Date(ms).toISOString();
const grant = (over = {}) => ({
  id: "p_0001abcd", name: "Alex", state: "active", cap: 2, spend: 0.5, turns: 3,
  expires_at: iso(NOW + 7 * 864e5), last_used_at: iso(NOW - 30_000), ...over,
});
const markupOf = (template) => {
  const frag = document.createDocumentFragment();
  render(template, frag);
  return htmlOf(frag);
};

// A feed on session s1 (switchTo moves it), the list answered by +api.list+.
function feedOn({ api = { list: async () => ({ participants: [grant()] }) }, onNames = () => {} } = {}) {
  let sid = "s1";
  const feed = createParticipantsFeed({ session: () => sid, api, onNames });
  return { feed, switchTo: (id) => { sid = id; } };
}

test("the shims: a control that does nothing and whose chip is null; a chip that draws nothing", () => {
  const ctl = createParticipantsControl({ el: null, session: () => "s1", api: {} });
  assert.equal(ctl.chip(), null);
  assert.equal(ctl.claimTarget(), null);
  assert.equal(ctl.isOpen(), false);
  assert.equal(ctl.load("s1"), undefined);
  assert.equal(markupOf(chipTemplate({ text: "2 participants", count: 2 })), "");
});

test("the feed: a list with new names asks for the badges to be named; the same list doesn't; no session, no names", async () => {
  let named = 0;
  setParticipantNames([]);
  const { feed } = feedOn({ onNames: () => { named += 1; } });
  await feed.load();
  assert.equal(named, 1);
  assert.equal(participantName("p:p_0001abcd"), "Alex");
  await feed.reload();
  assert.equal(named, 1);
  await feed.load(null);
  assert.ok(participantName("p:p_0001abcd") === null, "no session, no names");
});

test("the feed: a claim link's target is the list's link base and the active participants' names, an agent-kind grant too", async () => {
  const { feed, switchTo } = feedOn({ api: { list: async () => ({
    participants: [grant(), grant({ id: "p_old", name: "Kim", state: "expired" }), grant({ id: "p_b", kind: "agent", name: "Bot" })],
    link_base: "http://192.168.1.5:4567/" }) } });
  assert.ok(feed.claimTarget() === null, "nothing read yet");
  await feed.load();
  assert.deepEqual(feed.claimTarget(), { base: "http://192.168.1.5:4567/", names: ["Alex", "Bot"] });
  switchTo("s2");
  assert.ok(feed.claimTarget() === null, "another session's list");
  setParticipantNames([]);
});

test("the feed: no claim target without a link base (an older chi web) or anyone active", async () => {
  const older = feedOn();
  await older.feed.load();
  assert.ok(older.feed.claimTarget() === null);
  const ended = feedOn({ api: { list: async () => ({ participants: [grant({ state: "revoked" })], link_base: "http://x/" }) } });
  await ended.feed.load();
  assert.ok(ended.feed.claimTarget() === null);
  setParticipantNames([]);
});

test("the feed: a failed list for another session drops the previous session's names; a late answer for one left is dropped", async () => {
  let fail = false;
  let answer = null;
  const { feed, switchTo } = feedOn({ api: { list: async () => {
    if (fail) throw new Error("down");
    if (answer) return answer;
    return { participants: [grant()], link_base: "http://x/" };
  } } });
  await feed.load();
  assert.ok(feed.claimTarget());
  fail = true;
  switchTo("s2");
  await feed.load("s2");
  assert.ok(participantName("p:p_0001abcd") === null);
  switchTo("s1");
  assert.ok(feed.claimTarget() === null, "s1's read was forgotten with s2's failure");
  // A read for s1 that answers after s2 opened: dropped.
  fail = false;
  let release;
  answer = new Promise((resolve) => { release = resolve; });
  const late = feed.load("s1");
  switchTo("s2");
  release({ participants: [grant({ name: "Late" })], link_base: "http://x/" });
  await late;
  assert.ok(participantName("p:p_0001abcd") === null);
  setParticipantNames([]);
});

test("participants: names and badges for the owner's bubbles", () => {
  setParticipantNames([grant()]);
  assert.equal(participantName("p:p_0001abcd"), "Alex");
  assert.ok(authorBadge("owner") === null);
  assert.ok(authorBadge(null) === null);
  assert.ok(authorBadge("not-a-participant") === null);
  assert.deepEqual(Object.keys(authorBadge("p:p_0001abcd")), ["author", "name", "color"]);
  assert.equal(authorBadge("p:p_0001abcd").name, "Alex");
  assert.equal(authorBadge("p:p_0001abcd", "Alexandra").name, "Alexandra");
  assert.equal(authorBadge("p:p_unknown").name, "a participant");
  assert.equal(authorBadge("p:p_unknown").unnamed, true);
  assert.equal(setParticipantNames([grant()]), false, "the same names: nothing to redraw");
  assert.equal(setParticipantNames([grant(), grant({ id: "p_2", name: "Kim" })]), true);
  setParticipantNames([]);
});

// A prompt drawn before the feed's list came (neither its own author_name
// nor a known name) says "a participant"; the list's names name it then.
test("participants: a badge drawn before the names came is named when they come", async () => {
  const { userBubbleTemplate, elementOf } = await import("../../../lib/samagotchi/web/public/turn_html.js");
  setParticipantNames([]);
  const root = document.createElement("div");
  root.append(elementOf(userBubbleTemplate({ content: "q" }, { author: authorBadge("p:p_0001abcd") })),
              elementOf(userBubbleTemplate({ content: "r" }, { author: authorBadge("p:p_0001abcd", "Alex B") })));
  const [early, own] = root.querySelectorAll(".author-badge");
  assert.equal(early.textContent, `${UNNAMED} · pair`);
  assert.equal(early.dataset.unnamed, "1");
  assert.equal(own.dataset.unnamed, undefined);
  assert.equal(nameUnnamedBadges(root), 0, "no names yet: left as it is");
  setParticipantNames([grant()]);
  assert.equal(nameUnnamedBadges(root), 1);
  assert.equal(early.textContent, "Alex · pair");
  assert.match(early.title, /^A turn from Alex, a participant: /);
  assert.equal(early.dataset.unnamed, undefined);
  assert.equal(own.textContent, "Alex B · pair");
  setParticipantNames([]);
});

test("participants: a participant's queued or started prompt carries their badge; the owner's ops stay as they were", async () => {
  const { promptOps } = await import("../../../lib/samagotchi/web/public/turn_events.js");
  const { userBubbleTemplate } = await import("../../../lib/samagotchi/web/public/turn_html.js");
  setParticipantNames([grant()]);
  const known = () => false;
  const [queued] = promptOps({ type: "turn_enqueued", enqueued_id: "e1", client_id: "participant:p_0001abcd", prompt: "q", author: "p:p_0001abcd" }, { myId: "web:me", known });
  assert.equal(queued.author.name, "Alex");
  const [started] = promptOps({ type: "turn_started", prompt: "q", author: "p:p_0001abcd", author_name: "Alex B",
                                origin: { client_id: "participant:p_0001abcd", author: "p:p_0001abcd" } }, { myId: "web:me", known });
  assert.equal(started.author.name, "Alex B");
  const [owner] = promptOps({ type: "turn_enqueued", enqueued_id: "e2", client_id: "tui:1", prompt: "mine" }, { myId: "web:me", known });
  assert.ok(!("author" in owner));
  const bubble = markupOf(userBubbleTemplate({ content: "q" }, { author: started.author, label: "review" }));
  assert.match(bubble, /class="bubble user by-participant"/);
  assert.match(bubble, /style="--author-color:var\(--author-[1-6]\)"/);
  assert.match(bubble, /<span class="origin-label author-badge"[^>]*>Alex B · pair<\/span>/);
  setParticipantNames([]);
});

test("participants: a badge drawn while its turn was queued reads pair; an older chi's review stamp reads read-only", async () => {
  const { userBubbleTemplate, elementOf } = await import("../../../lib/samagotchi/web/public/turn_html.js");
  const { setBadgeMode } = await import("../../../lib/samagotchi/web/public/participant_names.js");
  setParticipantNames([grant()]);
  const bubble = elementOf(userBubbleTemplate({ content: "q" }, { author: authorBadge("p:p_0001abcd") }));
  const badge = bubble.querySelector(".author-badge");
  assert.equal(badge.textContent, "Alex · pair", "a queued prompt's mode isn't known yet: a participant's turn acts");
  setBadgeMode(bubble, "pair");
  assert.equal(badge.textContent, "Alex · pair");
  assert.match(badge.title, /^A turn from Alex, a participant: it acted with this session's tools/);
  assert.equal(bubble.dataset.participantMode, "pair");
  setBadgeMode(bubble, "review");
  assert.equal(badge.textContent, "Alex · read-only");
  assert.match(badge.title, /under an older chi: it could only read/);
  // Unnamed in the list now: the name is read back from the badge, its " · read-only" stripped.
  setParticipantNames([]);
  setBadgeMode(bubble, "pair");
  assert.equal(badge.textContent, "Alex · pair");
  setParticipantNames([]);
});
