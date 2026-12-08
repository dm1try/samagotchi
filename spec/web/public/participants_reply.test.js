import "./dom_shim.js";
import test from "node:test";
import assert from "node:assert/strict";
import { replyFromGrants } from "../../../lib/samagotchi/web/public/participants_reply.js";
import { EMPTY, revokeConfirmText } from "../../../lib/samagotchi/web/public/participants_panel.js";

const NOW = Date.parse("2026-10-23T12:00:00Z");
const iso = (ms) => new Date(ms).toISOString();
// GET …/participants' rows: Grant#public_h with spend and turns.
const grant = (over = {}) => ({
  id: "p_0001abcd", name: "Alex", state: "active", cap: 2, spend: 0.5, turns: 3, identity: null, revoked_by: null,
  created_at: iso(NOW - 864e5), expires_at: iso(NOW + 7 * 864e5), last_used_at: iso(NOW - 30_000), ...over,
});
const LIST = {
  participants: [
    grant(),
    grant({ id: "p_2", name: "Kim", spend: 2, cap: 2, turns: 1, last_used_at: null, identity: "kim@corp.example" }),
    grant({ id: "p_3", name: "Old", state: "revoked", revoked_by: "owner" }),
    grant({ id: "p_4", name: "Gone", state: "expired" }),
  ],
  warning: "3f9a1c2e: a participant's turns act in this session",
  identity_header: null,
  link_base: "http://x/",
};

test("replyFromGrants: a row per participant, the active first, the ended grouped", () => {
  const reply = replyFromGrants(LIST.participants, { working: LIST.warning, now: NOW });
  assert.equal(reply.title, "Participants");
  assert.deepEqual(reply.rows, [
    { title: "Alex", note: "here now", sub: "$0.50 of $2.00 · 3 turns · expires in 7 days", dot: "on", state: null, group: null },
    { title: "Kim", note: "seen never", sub: "$2.00 of $2.00 · 1 turn · expires in 7 days · bound to kim@corp.example",
      dot: "off", state: "warn", group: null },
    { title: "Old", note: "revoked (owner)", sub: "$0.50 of $2.00 · 3 turns", dot: "off", state: null, group: "Ended" },
    { title: "Gone", note: "expired", sub: "$0.50 of $2.00 · 3 turns", dot: "off", state: null, group: "Ended" },
  ]);
  assert.equal(reply.body, null);
  assert.equal(reply.warn, LIST.warning);
  assert.equal(reply.secret, null);
});

test("replyFromGrants: Cap (asks the dollars, the cap filled in) and Revoke (asks first) per active row only", () => {
  const { actions } = replyFromGrants(LIST.participants, { now: NOW });
  const rowActions = actions.filter((a) => a.row != null);
  assert.deepEqual(rowActions.map((a) => [a.label, a.row, a.values]), [
    ["Cap", 0, { action: "cap", who: "p_0001abcd" }], ["Revoke", 0, { action: "revoke", who: "p_0001abcd" }],
    ["Cap", 1, { action: "cap", who: "p_2" }], ["Revoke", 1, { action: "revoke", who: "p_2" }],
  ]);
  const cap = rowActions[0];
  assert.deepEqual(cap.ask.map((f) => [f.name, f.type, f.label, f.value]), [["dollars", "number", "Cap $", 2]]);
  assert.ok(!cap.open);
  assert.equal(rowActions[1].confirm, revokeConfirmText("Alex"));
});

test("replyFromGrants: nobody active: the empty line and the open Invite form; the account field behind a proxy", () => {
  const plain = replyFromGrants([grant({ state: "expired" })], { now: NOW });
  assert.equal(plain.body, EMPTY);
  const invite = plain.actions.find((a) => a.label === "Invite");
  assert.deepEqual([invite.command, invite.open, invite.primary, invite.row], ["/share", true, true, null]);
  assert.deepEqual(invite.ask.map((f) => f.name), ["name", "expires", "cap"]);
  assert.deepEqual(invite.ask[0], { name: "name", type: "string", input: null, label: null, placeholder: "Who (Alex)", help: null,
                                    required: false, max: 64, choices: null, value: null });
  assert.deepEqual(invite.ask[1].choices, [["1d", "1 day"], ["3d", "3 days"], ["7d", "7 days"], ["30d", "30 days"]]);
  assert.equal(invite.ask[1].value, "7d");
  assert.deepEqual([invite.ask[2].type, invite.ask[2].label, invite.ask[2].placeholder], ["number", "Cap $", "2"]);
  const proxied = replyFromGrants([], { identityHeader: "X-Forwarded-Email", now: NOW }).actions.at(-1);
  assert.deepEqual(proxied.ask.map((f) => f.name), ["name", "identity", "expires", "cap"]);
  assert.match(proxied.ask[1].help, /^Bound to their account, the link opens only for them/);
  assert.equal(proxied.ask[1].label, null, "a row of its own");
  assert.equal(proxied.ask[1].input, "email", "the email keyboard");
});

test("replyFromGrants: an invite's link: the secret with today's note and QR, its own warning, Invite another", () => {
  const reply = replyFromGrants([grant()], { working: "w", now: NOW, invite: {
    name: "Kim", link: "http://x/?token=chp_t", qr_svg: "<svg></svg>", lan: false, warning: "inv warning", identity: "kim@x.y" } });
  assert.deepEqual(reply.secret, { text: "http://x/?token=chp_t", label: "Kim's link", qr: true, qr_svg: "<svg></svg>",
    note: "Kim's link: shown once (chi keeps only its digest). It opens this session only, for kim@x.y only. "
      + "This chi web has no LAN address: the link opens on this machine only." });
  assert.equal(reply.warn, "inv warning");
  assert.deepEqual(reply.actions.at(-1), { label: "Invite another", row: null, command: "/participants", private: true, values: {} });
  assert.ok(!reply.actions.some((a) => a.label === "Invite"));
  assert.equal(replyFromGrants([], { working: "w", now: NOW, invite: { name: "A", link: "x", lan: true } }).warn, null,
    "no invite warning: none, not the list's");
});

test("replyFromGrants: no list yet is an empty one", () => {
  assert.equal(replyFromGrants(null, { now: NOW }).body, EMPTY);
});
