// The owner's participants (docs/internals/participants.md): the info
// bar's chip (how many, someone here now) and its popover, the panel: each
// participant's state, expiry, spend against their cap, turns and when they
// were last seen, with Revoke and a new cap; Invite (name, person or agent,
// expiry, cap, and behind an auth proxy that names the signed-in user their
// email, which binds the link to that account) gives the link once, to
// copy, share (a phone's share sheet)
// or scan (its QR). The panel reads GET /api/sessions/:id/participants, again after
// every change and on a participants_changed event; it is drawn as a reply
// (participants_reply.js builds it, reply_drawer.js draws it).
//
// The names it learns feed the author badges on participants' prompts
// (setParticipantNames). Pure but for the injected api and the popover
// shell, so the models and templates run under node --test.

import { html, nothing } from "./vendor/lit-html.js";
import { createChipPopover } from "./chip_popover.js";
import { createReplyDrawer } from "./reply_drawer.js";
import { replyFromGrants } from "./participants_reply.js";
import { authorColor, participantAuthor } from "./participant_model.js";
import { setParticipantNames } from "./participant_names.js";
import { stillOn } from "./latest.js";

// Seen this recently: here now (the chip's dot). The gate writes
// last_used_at at most once a minute, so two minutes.
export const PRESENT_MS = 2 * 60 * 1000;
export const EXPIRY_DAYS = [1, 3, 7, 30];
export const DEFAULT_EXPIRY_DAYS = 7;

const DAY_MS = 24 * 60 * 60 * 1000;

// "in 6 days", "in 3 hours", "in 12 minutes", "ended".
export function untilText(iso, now) {
  const at = Date.parse(iso || "");
  if (!Number.isFinite(at)) return "";
  const left = at - now;
  if (left <= 0) return "ended";
  if (left >= 2 * DAY_MS) return `in ${Math.round(left / DAY_MS)} days`;
  if (left >= 2 * 60 * 60 * 1000) return `in ${Math.floor(left / (60 * 60 * 1000))} hours`;
  return `in ${Math.max(1, Math.round(left / 60000))} minutes`;
}

// "just now", "5 min ago", "3 h ago", "2 days ago", "never".
export function agoText(iso, now) {
  const at = Date.parse(iso || "");
  if (!Number.isFinite(at)) return "never";
  const ago = Math.max(0, now - at);
  if (ago < 60000) return "just now";
  if (ago < 60 * 60000) return `${Math.floor(ago / 60000)} min ago`;
  if (ago < DAY_MS) return `${Math.floor(ago / (60 * 60000))} h ago`;
  return `${Math.floor(ago / DAY_MS)} days ago`;
}

export const money = (n) => `$${(Number(n) || 0).toFixed(2)}`;

// One participant's row: what the panel says of a grant (Grant#public_h,
// with spend and turns).
export function rowModel(grant, now) {
  const active = grant.state === "active";
  const seen = Date.parse(grant.last_used_at || "");
  const present = active && Number.isFinite(seen) && now - seen < PRESENT_MS;
  const spend = Number(grant.spend) || 0;
  const cap = Number(grant.cap) || 0;
  return {
    id: grant.id,
    name: grant.name,
    identity: typeof grant.identity === "string" ? grant.identity : null,
    active,
    present,
    color: authorColor(participantAuthor(grant.id)),
    state: active ? (present ? "here now" : `seen ${agoText(grant.last_used_at, now)}`)
      : grant.state === "expired" ? "expired"
        : grant.state === "outdated" ? "ended (older link)" : `revoked${grant.revoked_by ? ` (${grant.revoked_by})` : ""}`,
    expires: active ? `expires ${untilText(grant.expires_at, now)}` : "",
    spend: `${money(spend)} of ${money(cap)}`,
    capReached: active && cap > 0 && spend >= cap,
    turns: `${grant.turns || 0} turn${grant.turns === 1 ? "" : "s"}`,
    cap,
  };
}

// The chip: "participants · invite" with nobody yet, else the active
// participants' count and a dot while one is here.
export function chipModel(grants, now) {
  if (!Array.isArray(grants)) return null;
  const active = grants.map((g) => rowModel(g, now)).filter((row) => row.active);
  if (active.length === 0) {
    return { text: "participants · invite", count: 0, present: false, title: "Invite someone into this session" };
  }
  const present = active.filter((row) => row.present).map((row) => row.name);
  const names = active.map((row) => row.name).join(", ");
  return {
    text: `${active.length} participant${active.length === 1 ? "" : "s"}`,
    count: active.length,
    present: present.length > 0,
    title: `Participants: ${names}${present.length ? ` (here now: ${present.join(", ")})` : ""}. Open the list.`,
  };
}

export function chipTemplate(chip) {
  if (!chip) return nothing;
  return html`<button type="button" class=${`model participants-chip${chip.count ? "" : " none"}${chip.present ? " present" : ""}`}
    title=${chip.title} aria-label=${chip.title} aria-haspopup="dialog" aria-expanded="false"><span class="pc-dot" aria-hidden="true"></span>${chip.text}</button>`;
}

// A cap field's dollars (a leading $ allowed): {value}, {value: null} when
// empty (the Invite then leaves the default cap), or {error}. Both forms read
// it, so one rule and one wording.
// @return {{value: number|null}|{error: string}}
export const CAP_ERROR = "A cap is dollars, 0 to 1000.";
export function capValue(text) {
  const clean = String(text ?? "").trim();
  if (!clean) return { value: null };
  const value = Number(clean.replace(/^\$/, ""));
  if (!Number.isFinite(value) || value < 0 || value > 1000) return { error: CAP_ERROR };
  return { value };
}

// An email as chi binds a link to it (Grants.clean_identity, which has the
// last word): one @, no spaces, commas, quotes or angle brackets.
const EMAIL_RE = /^[^@\s,<>"\\]+@[^@\s,<>"\\]+$/;

// What POST …/participants gets from the Invite form's values. +identity+
// (behind a proxy that names the user): their email, which binds the link;
// the name defaults to its local part.
// @return {{body}|{error, field}} (+field+: the Invite field the error is about)
export function inviteBody({ name, days, cap, identity }) {
  const email = String(identity || "").trim().toLowerCase();
  if (email && !EMAIL_RE.test(email)) return { error: "An email is one address: name@domain.", field: "identity" };
  const clean = String(name || "").trim() || email.split("@")[0];
  if (!clean) return { error: "Give them a name: it is what the model and the thread show.", field: "name" };
  const body = { name: clean };
  if (email) body.identity = email;
  const d = Number(days);
  body.ttl = Math.round((EXPIRY_DAYS.includes(d) ? d : DEFAULT_EXPIRY_DAYS) * 24 * 60 * 60);
  const capped = capValue(cap);
  if (capped.error) return { error: capped.error, field: "cap" };
  if (capped.value !== null) body.cap = capped.value;
  return { body };
}

// The toast for an invite whose panel closed before its answer came.
export function lateInviteText(name, sessionId) {
  return `${name}'s link for ${String(sessionId).slice(0, 8)} is ready (the panel closed before it came); it shows only once.`;
}

// What Revoke asks first: it can't be undone (chi keeps only the link's
// digest), as a delete asks.
export function revokeConfirmText(name) {
  return `Revoke ${name}'s link? Their page and stream stop and their queued comments are dropped. This can't be undone: a new invite gives a new link.`;
}

// The empty list's line.
export const EMPTY = "Nobody yet. Invite someone to work with you here: their turns act with this session's tools under your guardrails, and their asks come to you.";

// The control: el (#infoText, where the chip is drawn), session() the open
// session's id, api {list(id), invite(id, body), revoke(id, pid), cap(id,
// pid, cap)}, onChange() (the chip's count or presence changed: redraw the
// bar), toast(text, action, {sticky}) (app.js showToast), onNames() (the participants' names changed: name the
// badges drawn before them, participant_names.js nameUnnamedBadges), frame() (a bundle's panel that lends
// this one, plugin_panel.js whoFrame: {title} the head's word, {before, after} its blocks around the rest; null
// for none). The panel is a reply (participants_reply.js replyFromGrants) that reply_drawer.js draws; the
// drawer's actions come back here as today's calls.
export function createParticipantsControl({ el, session, api, onChange = () => {}, toast = () => {}, frame = () => null,
                                            onNames = () => {}, clock = () => Date.now(), doc = document, win = window }) {
  let grants = null;
  // The open session's share warning (GET …/participants), null until read.
  let working = null;
  // The header chi web's proxy names the user in (GET …/participants), null
  // without one: the Invite's account field.
  let identityHeader = null;
  // Where a participant's link opens, no token (GET …/participants
  // link_base): a claim link's base (claimTarget).
  let linkBase = null;
  let loadedFor = null;
  // The invite just made (its link shows once), null for none.
  let invite = null;
  // Bumped by each close: an invite, cap or revoke answered after its panel
  // closed (or another session opened) is dropped, so a one-time link never
  // shows in a later panel, another session's.
  let visit = 0;
  const ask = () => ({ id: session(), visit });
  const stillOpen = (asked) => asked.id === session() && asked.visit === visit;
  // A dropped answer still moves the chip (a count, a spend) of its session.
  const dropped = (asked) => (asked.id === session() ? load() : undefined);

  const shell = createChipPopover({
    id: "participantsPopover", className: "ctx-popover participants-popover", width: 380, el, anchor: ".participants-chip",
    label: "Participants",
    summary: () => (session() && grants ? grants : null), session, sheet: true, doc, win,
    show: () => draw(),
    onClose: () => { visit += 1; invite = null; drawer.reset(); },
    onSubmit: (form) => drawer.submit(form),
    onAct: (name) => drawer.act(name),
  });
  const drawer = createReplyDrawer({ shell, onAction: (action, values) => perform(action, values), toast, win });
  // Opening the panel reads the list again (last seen, spend and turns
  // move while it is closed); the open form redraws when it comes.
  el.addEventListener("click", (e) => { if (e.target.closest(".participants-chip")) load(); });

  const current = () => replyFromGrants(grants, { working, identityHeader, invite, now: clock() });

  function draw() {
    const lent = frame();
    drawer.draw(current(), { title: lent?.title || null, before: lent?.before ?? null, after: lent?.after ?? null });
  }

  async function load(id = session()) {
    if (!id) {
      grants = null;
      working = null;
      linkBase = null;
      loadedFor = null;
      setParticipantNames([]);
      onChange();
      return;
    }
    const still = stillOn(session, id);
    try {
      const body = await api.list(id);
      if (!still()) return;
      grants = Array.isArray(body.participants) ? body.participants : [];
      working = typeof body.warning === "string" ? body.warning : null;
      identityHeader = typeof body.identity_header === "string" && body.identity_header ? body.identity_header : null;
      linkBase = typeof body.link_base === "string" && body.link_base ? body.link_base : null;
      loadedFor = id;
      if (setParticipantNames(grants)) onNames();
    } catch {
      if (!still()) return;
      // Another session's list and warning are not this one's.
      if (loadedFor !== id) {
        grants = [];
        working = null;
        linkBase = null;
        setParticipantNames([]);
      }
    }
    onChange();
    if (shell.isOpen()) draw();
  }

  // The drawer's action as today's call (participants_reply.js builds them):
  // /share invites; /participants caps, revokes, or with no action ("Invite
  // another") shows the Invite form again. → {reply}, {error, field}, or
  // null for an answer whose panel closed meanwhile.
  async function perform(action, values) {
    if (action.command === "/share") return invited(values);
    if (values.action === "cap") {
      // A cleared field is no cap to set (it would be a $0 cap).
      const { value, error: problem } = capValue(values.dollars);
      if (problem || value == null) return { error: CAP_ERROR, field: "dollars" };
      return called(() => api.cap(session(), values.who, value));
    }
    if (values.action === "revoke") return called(() => api.revoke(session(), values.who));
    invite = null;
    return { reply: current() };
  }

  // A cap or revoke: the list read again either way, the refusal's words in
  // the error line.
  async function called(call) {
    const asked = ask();
    let failed = null;
    try {
      await call();
    } catch (err) {
      failed = err.message;
    }
    // Answered after its panel closed (or another session opened): dropped.
    if (!stillOpen(asked)) {
      await dropped(asked);
      return null;
    }
    await load();
    return failed ? { error: failed } : { reply: current() };
  }

  async function invited(values) {
    const { body, error: problem, field } = inviteBody({ name: values.name, days: parseInt(values.expires, 10),
                                                         cap: values.cap, identity: values.identity });
    if (problem) return { error: problem, field };
    const asked = ask();
    let failed = null;
    try {
      const answer = await api.invite(asked.id, body);
      if (!stillOpen(asked)) {
        lateInvite(asked, answer.participant?.name || body.name, answer.link);
        await dropped(asked);
        return null;
      }
      invite = { name: answer.participant?.name || body.name, link: answer.link, qr_svg: answer.qr_svg, lan: answer.lan,
                 warning: answer.warning || null, identity: answer.participant?.identity || null };
    } catch (err) {
      if (!stillOpen(asked)) {
        await dropped(asked);
        return null;
      }
      failed = err.message;
    }
    await load();
    return failed ? { error: failed } : { reply: current() };
  }

  // An invite answered after its panel closed: the grant exists and its link
  // shows only once, so a sticky toast keeps it (Copy link; a failed copy
  // shows the link itself to select), never a later panel.
  function lateInvite(asked, name, link) {
    if (!link) return;
    const copy = async () => {
      try {
        await win.navigator.clipboard.writeText(link);
        toast(`${name}'s link copied`);
      } catch {
        toast(`${name}'s link: ${link}`, null, { sticky: true });
      }
    };
    toast(lateInviteText(name, asked.id), { label: "Copy link", run: copy }, { sticky: true });
  }

  return {
    load,
    // A participants_changed event, or a session's own refresh.
    reload: () => load(),
    chip: () => (session() && loadedFor === session() ? chipModel(grants, clock()) : null),
    // A claim link's target (claim_link.js): {base, names} the open
    // session's participant link base and its active participants' names;
    // null without either (an older chi web, nobody invited).
    claimTarget: () => {
      if (!session() || loadedFor !== session() || !linkBase) return null;
      const names = (grants || []).filter((g) => g.state === "active").map((g) => g.name);
      return names.length ? { base: linkBase, names } : null;
    },
    close: () => shell.close(),
    isOpen: () => shell.isOpen(),
  };
}
