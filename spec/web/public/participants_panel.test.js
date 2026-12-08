import { htmlOf } from "./dom_shim.js";
import test from "node:test";
import assert from "node:assert/strict";
import {
  agoText, capValue, chipModel, chipTemplate, createParticipantsControl, inviteBody, lateInviteText, revokeConfirmText, rowModel, untilText, PRESENT_MS,
} from "../../../lib/samagotchi/web/public/participants_panel.js";
import { authorBadge, nameUnnamedBadges, participantName, setParticipantNames, UNNAMED } from "../../../lib/samagotchi/web/public/participant_names.js";
import { render } from "../../../lib/samagotchi/web/public/vendor/lit-html.js";
import { replyFromGrants } from "../../../lib/samagotchi/web/public/participants_reply.js";
import { replyTemplate } from "../../../lib/samagotchi/web/public/reply_drawer.js";
import { CONTACT_WORDS } from "../../../lib/samagotchi/web/public/no_contact_fill.js";

const NOW = Date.parse("2026-10-23T12:00:00Z");
const iso = (ms) => new Date(ms).toISOString();
const grant = (over = {}) => ({
  id: "p_0001abcd", name: "Alex", state: "active", cap: 2, spend: 0.5, turns: 3,
  expires_at: iso(NOW + 7 * 864e5), last_used_at: iso(NOW - 30_000), ...over,
});
// The panel as the control draws it: the list's grants as a reply, drawn.
const panelOf = (grants, opts = {}, ui = {}) => replyTemplate(replyFromGrants(grants, { now: NOW, ...opts }), ui);
const elOf = (template) => {
  const div = document.createElement("div");
  render(template, div);
  return div;
};
const WHO = '[placeholder="Who (Alex)"]';
const capButtons = (pop) => [...pop.querySelectorAll(".pp-actions button")].filter((b) => b.textContent === "Cap");
const ACCOUNT = '[placeholder="Their account (alex@example.com)"]';
const markupOf = (template) => {
  const frag = document.createDocumentFragment();
  render(template, frag);
  return htmlOf(frag);
};

test("participants: times read as people say them", () => {
  assert.equal(untilText(iso(NOW + 7 * 864e5 - 1000), NOW), "in 7 days");
  assert.equal(untilText(iso(NOW + 5 * 3600e3), NOW), "in 5 hours");
  assert.equal(untilText(iso(NOW + 90e3), NOW), "in 2 minutes");
  assert.equal(untilText(iso(NOW - 1), NOW), "ended");
  assert.equal(agoText(null, NOW), "never");
  assert.equal(agoText(iso(NOW - 10e3), NOW), "just now");
  assert.equal(agoText(iso(NOW - 5 * 60e3), NOW), "5 min ago");
  assert.equal(agoText(iso(NOW - 3 * 3600e3), NOW), "3 h ago");
});

test("participants: a row says here now, spend of cap, turns, expiry; a reached cap and an ended link are marked", () => {
  const row = rowModel(grant(), NOW);
  assert.equal(row.state, "here now");
  assert.ok(row.present);
  assert.equal(row.spend, "$0.50 of $2.00");
  assert.equal(row.turns, "3 turns");
  assert.equal(row.expires, "expires in 7 days");
  assert.equal(rowModel(grant({ last_used_at: iso(NOW - PRESENT_MS - 1) }), NOW).state, "seen 2 min ago");
  assert.ok(rowModel(grant({ spend: 2 }), NOW).capReached);
  const ended = rowModel(grant({ state: "revoked", revoked_by: "owner" }), NOW);
  assert.deepEqual([ended.active, ended.state, ended.expires, ended.present], [false, "revoked (owner)", "", false]);
  assert.equal(rowModel(grant({ state: "expired" }), NOW).state, "expired");
  const outdated = rowModel(grant({ state: "outdated" }), NOW);
  assert.deepEqual([outdated.active, outdated.state, outdated.expires], [false, "ended (older link)", ""]);
});

test("participants: the chip invites with nobody, else counts the active ones with a dot while one is here", () => {
  assert.ok(chipModel(null, NOW) === null);
  assert.equal(chipModel([], NOW).text, "participants · invite");
  assert.equal(chipModel([grant({ state: "revoked" })], NOW).text, "participants · invite");
  const two = chipModel([grant(), grant({ id: "p_2", name: "Sam", last_used_at: null })], NOW);
  assert.deepEqual([two.text, two.count, two.present], ["2 participants", 2, true]);
  assert.match(two.title, /Alex, Sam \(here now: Alex\)/);
  assert.match(markupOf(chipTemplate(two)), /class="model participants-chip present"/);
  assert.match(markupOf(chipTemplate(chipModel([], NOW))), /participants-chip none/);
});

test("participants: Invite's body: a name, the expiry in seconds, a cap in dollars; no kind", () => {
  assert.deepEqual(inviteBody({ name: " Alex ", days: "3", cap: "" }), { body: { name: "Alex", ttl: 259200 } });
  assert.deepEqual(inviteBody({ name: "Bot", days: "99", cap: "$5" }).body, { name: "Bot", ttl: 604800, cap: 5 });
  assert.match(inviteBody({ name: "  " }).error, /name/);
  assert.match(inviteBody({ name: "A", cap: "lots" }).error, /dollars/);
  assert.match(inviteBody({ name: "A", cap: "5000" }).error, /dollars/);
});

test("participants: Invite's email binds the link (lower case), names them by its local part, refuses a non-address", () => {
  assert.deepEqual(inviteBody({ name: "", days: "7", identity: " Alex.Doe@Corp.Example " }).body,
    { name: "alex.doe", ttl: 604800, identity: "alex.doe@corp.example" });
  assert.equal(inviteBody({ name: "Alex", identity: "alex@github" }).body.name, "Alex");
  assert.ok(!("identity" in inviteBody({ name: "Alex", identity: "  " }).body));
  for (const bad of ["alex", "a@b@c", "a b@c", "a,b@c", "<a@b>"]) {
    assert.match(inviteBody({ name: "A", identity: bad }).error, /one address/, bad);
  }
});

test("participants: the email field only behind a proxy that names the user; a bound row and link say so", () => {
  const plain = elOf(panelOf([]));
  assert.ok(plain.querySelector(ACCOUNT) === null);
  const proxied = elOf(panelOf([], { identityHeader: "X-Forwarded-Email" }));
  const account = proxied.querySelector(ACCOUNT);
  assert.equal(account.type, "text");
  assert.equal(account.name, "chi-f1", "by its place, after the name");
  assert.match(proxied.querySelector(".pp-bind-note").textContent, /anyone the proxy lets in who gets the link can open it/);
  const bound = markupOf(panelOf([grant({ identity: "alex@corp.example" })]));
  assert.match(bound, /bound to alex@corp\.example/);
  assert.doesNotMatch(markupOf(panelOf([grant()])), /bound to/);
  const shown = markupOf(panelOf([], {
    invite: { name: "Alex", link: "https://x/#code=chc_c", lan: true, identity: "alex@corp.example" } }));
  assert.match(shown, /It opens this session only, for alex@corp\.example only\./);
});

test("participants: the Invite form's text fields ask iOS for no contact AutoFill", () => {
  const doc = elOf(panelOf([], { identityHeader: "X-Forwarded-Email" }));
  const fields = [...doc.querySelectorAll("form.pp-invite input")];
  assert.deepEqual(fields.map((f) => f.name), ["chi-f0", "chi-f1", "chi-f3"]);
  assert.equal(doc.querySelector("form.pp-invite select").name, "chi-f2");
  for (const f of fields) {
    assert.equal(f.getAttribute("autocomplete"), "off", f.name);
    assert.equal(f.type, "text", f.name);
    for (const wording of [f.name, f.placeholder, f.getAttribute("aria-label")]) {
      assert.doesNotMatch(wording, CONTACT_WORDS, wording);
    }
  }
});

test("participants panel: the list's identity_header shows the email field, and the invite sends it", async () => {
  const sent = [];
  const c = panelControl({ api: { list: async () => ({ participants: [], identity_header: "X-Forwarded-Email" }),
                                  invite: async (_id, body) => { sent.push(body); return { participant: { name: body.name, identity: body.identity }, link: "https://x/#code=chc_c", lan: true }; } } });
  await c.ctl.load();
  c.chip.click();
  await tick();
  const form = c.pop.querySelector("form.pp-invite");
  assert.ok(form.querySelector(ACCOUNT), "the email field");
  form.querySelector(ACCOUNT).value = "Kim@Corp.Example";
  c.submit(form);
  await tick();
  await tick();
  assert.deepEqual(sent.map(({ name, identity, kind }) => ({ name, identity, kind })), [{ name: "kim", identity: "kim@corp.example", kind: undefined }]);
  assert.match(c.pop.querySelector(".pp-invite-done").textContent, /for kim@corp\.example only/);
  c.done();
});

test("participants: the panel lists the active ones with Cap and Revoke, folds the ended; no participant view", () => {
  const out = elOf(panelOf([grant(), grant({ id: "p_old", name: "Kim", state: "expired" })]));
  assert.deepEqual([...out.querySelectorAll(":scope > .pp-list .pp-actions button")].map((b) => b.getAttribute("aria-label")),
    ["Cap Alex", "Revoke Alex"]);
  assert.equal(out.querySelector("details.pp-ended summary").textContent, "Ended (1)");
  assert.ok(out.querySelector("details.pp-ended .pp-row.ended .pp-actions") === null, "an ended row has no buttons");
  assert.ok(out.querySelector("form.pp-invite"));
  assert.doesNotMatch(out.innerHTML, /as=participant|Participant view/);
  const shown = markupOf(panelOf([], { invite: { name: "Alex", link: "http://x/?token=chp_t", lan: true } }, { canShare: true }));
  assert.match(shown, /shown once/);
  assert.match(shown, /data-act="share"/);
  assert.doesNotMatch(shown, /class="pp-invite"/);
  const warned = markupOf(panelOf([], { invite: { name: "Alex", link: "http://x/", lan: true, warning: "3f9a1c2e is a working session" } }));
  assert.match(warned, /class="pp-warning"[^>]*>3f9a1c2e is a working session</);
  assert.ok(warned.indexOf("pp-warning") < warned.indexOf("shown once"), "the warning before the note (decision g)");
  assert.doesNotMatch(shown, /pp-warning/);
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

// A prompt drawn before the panel's list came (neither its own author_name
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

test("participants panel: a list with new names asks for the badges to be named; the same list doesn't", async () => {
  let named = 0;
  setParticipantNames([]);
  const c = panelControl({ onNames: () => { named += 1; } });
  await c.ctl.load();
  assert.equal(named, 1);
  await c.ctl.load();
  assert.equal(named, 1);
  await c.ctl.load(null);
  assert.ok(participantName("p:p_0001abcd") === null, "no session, no names");
  c.done();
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

test("participants: the empty list says what a participant's turn does", () => {
  const empty = markupOf(panelOf([]));
  assert.match(empty, /their turns act with this session's tools under your guardrails, and their asks come to you/);
  assert.doesNotMatch(empty, /read-only|review/);
});

test("participants: the server's warning comes before the Invite, and goes with the invite's link", () => {
  const working = markupOf(panelOf([], { working: "3f9a1c2e: a participant's turns act" }));
  assert.match(working, /class="pp-warning"[^>]*>3f9a1c2e: a participant's turns act<\/div>/);
  assert.doesNotMatch(working, /start-review|Start a review/);
  assert.ok(working.indexOf("pp-warning") < working.indexOf('class="pp-invite"'));
  assert.doesNotMatch(markupOf(panelOf([])), /pp-warning/);
  assert.doesNotMatch(markupOf(panelOf([], { working: "w", invite: { name: "A", link: "x", lan: true } })), /pp-warning/);
});

// The control on the shim's document: the chip in +el+, an api whose
// answers the test settles (deferred), a stub window.
const deferred = () => {
  let resolve;
  let reject;
  const promise = new Promise((res, rej) => { resolve = res; reject = rej; });
  return { promise, resolve, reject };
};
const tick = () => new Promise((resolve) => setTimeout(resolve, 0));
function panelControl({ api: over = {}, win: winOver = {}, ...opts } = {}) {
  const el = document.createElement("div");
  el.innerHTML = '<button type="button" class="participants-chip">invite</button>';
  document.body.append(el);
  let open = "s1";
  const pending = [];
  const api = {
    list: async () => ({ participants: [grant()] }),
    invite: () => { const d = deferred(); pending.push(d); return d.promise; },
    cap: () => { const d = deferred(); pending.push(d); return d.promise; },
    revoke: () => { const d = deferred(); pending.push(d); return d.promise; },
    ...over,
  };
  const win = { innerWidth: 1000, innerHeight: 800, navigator: {}, confirm: () => true, ...winOver };
  const ctl = createParticipantsControl({ el, session: () => open, api, clock: () => NOW, win, ...opts });
  // This control's (a failed test leaves its own behind).
  const pop = [...document.querySelectorAll("#participantsPopover")].pop();
  const chip = el.querySelector(".participants-chip");
  const submit = (form) => form.dispatchEvent(new window.Event("submit", { bubbles: true, cancelable: true }));
  return {
    ctl, pop, chip, pending, submit,
    switchTo: (id) => { open = id; },
    done: () => { el.remove(); pop.remove(); },
  };
}

// An invite answered after its panel closed (or another session opened)
// never shows its one-time link in a later panel: a sticky toast keeps it.
test("participants panel: an invite answered after the panel closed doesn't show its link in the next panel", async () => {
  const toasts = [];
  const copied = [];
  const c = panelControl({
    toast: (text, action = null, options = {}) => toasts.push({ text, action, options }),
    win: { navigator: { clipboard: { writeText: async (text) => { copied.push(text); } } } },
  });
  await c.ctl.load();
  c.chip.click();
  await tick();
  assert.ok(c.ctl.isOpen());
  c.pop.querySelector(`form.pp-invite ${WHO}`).value = "Kim";
  c.submit(c.pop.querySelector("form.pp-invite"));
  c.ctl.close();
  c.pending[0].resolve({ participant: { name: "Kim" }, link: "http://x/?token=chp_late", lan: true });
  await tick();
  c.chip.click();
  await tick();
  assert.ok(c.ctl.isOpen());
  assert.ok(!c.pop.querySelector(".pp-invite-done"), "the late link isn't in the reopened panel");
  assert.ok(c.pop.querySelector("form.pp-invite"));
  assert.equal(toasts.length, 1);
  assert.equal(toasts[0].text, lateInviteText("Kim", "s1"));
  assert.doesNotMatch(toasts[0].text, /chp_late/, "the toast's words don't show the link");
  assert.deepEqual([toasts[0].action.label, toasts[0].options.sticky], ["Copy link", true]);
  await toasts[0].action.run();
  assert.deepEqual(copied, ["http://x/?token=chp_late"]);
  c.done();
});

test("participants panel: a late invite's Copy link that fails shows the link itself to select", async () => {
  const toasts = [];
  const c = panelControl({
    toast: (text, action = null, options = {}) => toasts.push({ text, action, options }),
    win: { navigator: { clipboard: { writeText: async () => { throw new Error("denied"); } } } },
  });
  await c.ctl.load();
  c.chip.click();
  await tick();
  c.pop.querySelector(`form.pp-invite ${WHO}`).value = "Kim";
  c.submit(c.pop.querySelector("form.pp-invite"));
  c.ctl.close();
  c.pending[0].resolve({ participant: { name: "Kim" }, link: "http://x/?token=chp_late", lan: true });
  await tick();
  await toasts[0].action.run();
  assert.deepEqual(toasts.slice(1).map((t) => [t.text, t.options.sticky]), [["Kim's link: http://x/?token=chp_late", true]]);
  c.done();
});

test("participants panel: a revoke's refusal after another session opened doesn't land in that session's panel", async () => {
  const c = panelControl();
  await c.ctl.load();
  c.chip.click();
  await tick();
  c.pop.querySelector(".pp-revoke").click();
  c.ctl.close();
  c.switchTo("s2");
  await c.ctl.load("s2");
  c.pending[0].reject(new Error("revoke failed"));
  await tick();
  c.chip.click();
  await tick();
  assert.equal(c.pop.querySelector(".ctx-pop-error").textContent, "");
  c.done();
});

test("participants panel: a failed list for another session drops the previous session's warning and rows", async () => {
  let fail = false;
  const c = panelControl({ api: { list: async () => {
    if (fail) throw new Error("down");
    return { participants: [grant()], warning: "s1 is a working session" };
  } } });
  await c.ctl.load();
  fail = true;
  c.switchTo("s2");
  await c.ctl.load("s2");
  // The panel s2 opens: no s1 rows, no s1 warning.
  c.chip.click();
  await tick();
  assert.ok(c.ctl.isOpen());
  assert.ok(c.pop.querySelector("form.pp-invite"));
  assert.doesNotMatch(c.pop.innerHTML, /s1 is a working session/);
  assert.doesNotMatch(c.pop.innerHTML, /pp-row/);
  c.done();
});

// Revoke can't be undone: it asks first, as a delete does.
test("participants panel: Revoke asks first, naming them; a No sends nothing", async () => {
  const asked = [];
  let yes = false;
  const revoked = [];
  const c = panelControl({
    api: { revoke: async (id, pid) => { revoked.push([id, pid]); } },
    win: { confirm: (text) => { asked.push(text); return yes; } },
  });
  await c.ctl.load();
  c.chip.click();
  await tick();
  c.pop.querySelector(".pp-revoke").click();
  await tick();
  assert.deepEqual(asked, [revokeConfirmText("Alex")]);
  assert.match(asked[0], /^Revoke Alex's link\? .*can't be undone/);
  assert.deepEqual(revoked, []);
  yes = true;
  c.pop.querySelector(".pp-revoke").click();
  await tick();
  assert.deepEqual(revoked, [["s1", "p_0001abcd"]]);
  c.done();
});

// The owner's controls name themselves: the dialog, each row's Cap and
// Revoke (several rows: which participant), and Cap's field takes the focus.
test("participants panel: the dialog and each row's Cap and Revoke are named; Cap's field takes the focus", async () => {
  const c = panelControl({ api: { list: async () => ({ participants: [grant(), grant({ id: "p_2", name: "Kim" })] }) } });
  await c.ctl.load();
  c.chip.click();
  await tick();
  assert.equal(c.pop.getAttribute("role"), "dialog");
  assert.equal(c.pop.getAttribute("aria-label"), "Participants");
  const labels = [...c.pop.querySelectorAll(".pp-actions button")].map((b) => b.getAttribute("aria-label"));
  assert.deepEqual(labels, ["Cap Alex", "Revoke Alex", "Cap Kim", "Revoke Kim"]);
  capButtons(c.pop)[1].click();
  const field = c.pop.querySelector(".pp-cap-form input");
  assert.equal(field.getAttribute("aria-label"), "Cap $");
  assert.equal(field.value, "2", "the current cap filled in");
  assert.equal(document.activeElement, field);
  c.done();
});

// One rule for both cap fields: the Invite's (empty = the default cap) and a
// row's Cap form (empty = nothing to set, never a $0 cap).
test("participants: capValue reads dollars 0 to 1000, empty as none, else one refusal", () => {
  assert.deepEqual(capValue(" $2.5 "), { value: 2.5 });
  assert.deepEqual(capValue("0"), { value: 0 });
  assert.deepEqual(capValue(""), { value: null });
  for (const bad of ["-1", "1001", "lots"]) assert.deepEqual(capValue(bad), { error: "A cap is dollars, 0 to 1000." });
});

test("participants panel: a cleared, negative, too-high or $-led cap is refused in the panel and sends nothing", async () => {
  const sent = [];
  const c = panelControl({ api: { cap: async (...args) => { sent.push(args); return {}; } } });
  await c.ctl.load();
  c.chip.click();
  await tick();
  capButtons(c.pop)[0].click();
  for (const text of ["", "  ", "-3", "5000"]) {
    const form = c.pop.querySelector(".pp-cap-form");
    form.elements["chi-f0"].value = text;
    c.submit(form);
    await tick();
    assert.match(c.pop.textContent, /A cap is dollars, 0 to 1000\./);
    assert.equal(form.elements["chi-f0"].getAttribute("aria-invalid"), "true", "the field outlined");
  }
  // A $ before the dollars is the form's own mistake now (decision g).
  const form = c.pop.querySelector(".pp-cap-form");
  form.elements["chi-f0"].value = "$3";
  c.submit(form);
  await tick();
  assert.match(c.pop.querySelector(".ctx-pop-error").textContent, /^Cap \$: a number/);
  assert.deepEqual(sent, []);
  form.elements["chi-f0"].value = "3";
  c.submit(form);
  await tick();
  assert.deepEqual(sent, [["s1", "p_0001abcd", 3]]);
  c.done();
});

test("participants panel: a claim link's target is the list's link base and the active participants' names", async () => {
  const c = panelControl({ api: { list: async () => ({ participants: [grant(), grant({ id: "p_old", name: "Kim", state: "expired" })],
                                                       link_base: "http://192.168.1.5:4567/" }) } });
  assert.ok(c.ctl.claimTarget() === null, "nothing read yet");
  await c.ctl.load();
  assert.deepEqual(c.ctl.claimTarget(), { base: "http://192.168.1.5:4567/", names: [grant().name] });
  c.switchTo("s2");
  assert.ok(c.ctl.claimTarget() === null, "another session's list");
  c.done();
});

test("participants panel: a claim target for every active participant, an older chi's agent-kind grant too", async () => {
  const c = panelControl({ api: { list: async () => ({ participants: [grant({ kind: "agent", name: "Bot" })], link_base: "http://x/" }) } });
  await c.ctl.load();
  assert.deepEqual(c.ctl.claimTarget(), { base: "http://x/", names: ["Bot"] });
  c.done();
});

test("participants panel: no person / agent choice, no agent tag", () => {
  const out = markupOf(panelOf([grant({ kind: "agent", name: "Bot" })], {}));
  assert.doesNotMatch(out, /name="kind"|pp-tag|>agent</);
});

test("participants panel: no claim target without a link base (an older chi web) or anyone active", async () => {
  const older = panelControl();
  await older.ctl.load();
  assert.ok(older.ctl.claimTarget() === null);
  older.done();
  const ended = panelControl({ api: { list: async () => ({ participants: [grant({ state: "revoked" })], link_base: "http://x/" }) } });
  await ended.ctl.load();
  assert.ok(ended.ctl.claimTarget() === null);
  ended.done();
});

test("participants panel: Invite sends today's body (expiry, cap); the link shows; Invite another brings the form back with no call", async () => {
  const sent = [];
  const listed = [];
  const c = panelControl({ api: {
    list: async (id) => { listed.push(id); return { participants: [] }; },
    invite: async (_id, body) => { sent.push(body); return { participant: { name: body.name }, link: "http://x/?token=chp_n", lan: true, qr_svg: "<svg></svg>" }; },
  } });
  await c.ctl.load();
  c.chip.click();
  await tick();
  const form = c.pop.querySelector("form.pp-invite");
  form.querySelector(WHO).value = "Sam";
  form.querySelector("select").value = "3d";
  form.elements["chi-f2"].value = "4.5";
  c.submit(form);
  await tick();
  await tick();
  assert.deepEqual(sent, [{ name: "Sam", ttl: 3 * 86400, cap: 4.5 }]);
  assert.equal(c.pop.querySelector(".pp-link input").value, "http://x/?token=chp_n");
  assert.ok(c.pop.querySelector(".pp-qr svg"));
  const calls = listed.length;
  [...c.pop.querySelectorAll(".pp-foot button")].find((b) => b.textContent === "Invite another").click();
  await tick();
  assert.ok(c.pop.querySelector("form.pp-invite"));
  assert.ok(c.pop.querySelector(".pp-link") === null);
  assert.equal(sent.length, 1);
  assert.equal(listed.length, calls, "no route called");
  c.done();
});

test("participants panel: a bad email is named on the account field and sends nothing", async () => {
  const sent = [];
  const c = panelControl({ api: { list: async () => ({ participants: [], identity_header: "X-Forwarded-Email" }),
                                  invite: async (_id, body) => { sent.push(body); return {}; } } });
  await c.ctl.load();
  c.chip.click();
  await tick();
  c.pop.querySelector(ACCOUNT).value = "not an address";
  c.submit(c.pop.querySelector("form.pp-invite"));
  await tick();
  assert.equal(c.pop.querySelector(".ctx-pop-error").textContent, "An email is one address: name@domain.");
  assert.equal(c.pop.querySelector(ACCOUNT).getAttribute("aria-invalid"), "true");
  assert.equal(c.pop.querySelector(ACCOUNT).value, "not an address", "the typed value stays");
  assert.deepEqual(sent, []);
  c.done();
});

// The other session's panel is open when the late answer comes: neither a
// refusal nor a success of s1's call lands in it.
for (const settle of ["reject", "resolve"]) {
  test(`participants panel: a revoke that settles (${settle}) while another session's panel is open leaves that panel alone`, async () => {
    const c = panelControl();
    await c.ctl.load();
    c.chip.click();
    await tick();
    c.pop.querySelector(".pp-revoke").click();
    await tick();
    c.ctl.close();
    c.switchTo("s2");
    await c.ctl.load("s2");
    c.chip.click();
    await tick();
    assert.ok(c.ctl.isOpen());
    if (settle === "reject") c.pending[0].reject(new Error("revoke failed"));
    else c.pending[0].resolve({});
    await tick();
    await tick();
    assert.equal(c.pop.querySelector(".ctx-pop-error").textContent, "");
    assert.ok(c.ctl.isOpen());
    c.done();
  });
}
