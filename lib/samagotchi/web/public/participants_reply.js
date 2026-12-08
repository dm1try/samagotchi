// The owner's participants panel as a reply (reply_drawer.js draws it):
// today's list route (GET …/participants) and an invite's answer turned into
// rows, Cap and Revoke per active participant, the warning, the Invite form or
// the link it gave. participants_panel.js's control sends the drawer's actions
// back to today's routes (invite, cap, revoke), keyed by the command and values
// built here.

import { DEFAULT_EXPIRY_DAYS, EMPTY, EXPIRY_DAYS, revokeConfirmText, rowModel } from "./participants_panel.js";

// The Invite's account field's help line (behind an auth proxy that names the
// signed-in user).
const BIND_NOTE = "Bound to their account, the link opens only for them, signed in through the proxy. "
  + "Without one, anyone the proxy lets in who gets the link can open it.";

const field = (over) => ({ type: "string", input: null, label: null, placeholder: null, help: null, required: false, max: null,
                           choices: null, value: null, ...over });

// The link's note: shown once, where it opens.
function linkNote(invite) {
  return `${invite.name}'s link: shown once (chi keeps only its digest). It opens this session only${
    invite.identity ? `, for ${invite.identity} only` : ""}.${
    invite.lan ? "" : " This chi web has no LAN address: the link opens on this machine only."}`;
}

// +grants+: the list's participants (Grant#public_h with spend and turns).
// +working+: the list's warning; +identityHeader+: the proxy's identity header
// (the Invite's account field), null without one; +invite+: the invite just
// made ({name, link, qr_svg, lan, warning, identity}), null for none.
export function replyFromGrants(grants, { working = null, identityHeader = null, invite = null, now = Date.now() } = {}) {
  const models = (grants || []).map((g) => rowModel(g, now));
  const active = models.filter((row) => row.active);
  const ordered = [...active, ...models.filter((row) => !row.active)];
  const rows = ordered.map((row) => ({
    title: row.name,
    note: row.state,
    sub: [row.spend, row.turns, row.expires, row.identity ? `bound to ${row.identity}` : ""].filter(Boolean).join(" · "),
    dot: row.present ? "on" : "off",
    state: row.capReached ? "warn" : null,
    group: row.active ? null : "Ended",
  }));
  const actions = active.flatMap((row, i) => [
    { label: "Cap", row: i, command: "/participants", private: true, values: { action: "cap", who: row.id },
      ask: [field({ name: "dollars", type: "number", label: "Cap $", value: row.cap })] },
    { label: "Revoke", row: i, command: "/participants", private: true, values: { action: "revoke", who: row.id },
      confirm: revokeConfirmText(row.name) },
  ]);
  if (invite) {
    actions.push({ label: "Invite another", row: null, command: "/participants", private: true, values: {} });
  } else {
    actions.push({ label: "Invite", row: null, command: "/share", private: true, open: true, primary: true, values: {}, ask: [
      field({ name: "name", placeholder: "Who (Alex)", max: 64 }),
      ...(identityHeader ? [field({ name: "identity", input: "email", placeholder: "Their account (alex@example.com)", help: BIND_NOTE })] : []),
      field({ name: "expires", label: "Expires", value: `${DEFAULT_EXPIRY_DAYS}d`,
              choices: EXPIRY_DAYS.map((d) => [`${d}d`, d === 1 ? "1 day" : `${d} days`]) }),
      field({ name: "cap", type: "number", label: "Cap $", placeholder: "2" }),
    ] });
  }
  return {
    title: "Participants",
    body: active.length ? null : EMPTY,
    warn: invite ? invite.warning || null : working,
    rows,
    secret: invite ? { text: invite.link, label: `${invite.name}'s link`, note: linkNote(invite), qr: !!invite.qr_svg, qr_svg: invite.qr_svg || null } : null,
    actions,
  };
}
