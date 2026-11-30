// A session that waits for a peer (/claude pair, PeerPresence's mark; its row's `waiting: {until}` in GET …/peers):
// the waiting chip, "Claude · waiting 8 min", and its popover with Cancel (scene 4 of the peer-handshake mock-up).
// Pure templates and models: context_chips.js draws them; Cancel is the Unpair route (DELETE …/peers/NAME ends the
// wait too). docs/internals/web-frontend.md, The peer exchange. Its own module: new exports go in new modules.

import { html } from "./vendor/lit-html.js";

// The peer's app as its bundle words it: the waiting row's `app` (the wait mark's, PeerWaiting; chi web loads no
// plugins); else its label. APPS: the N-1 fallback for a wait an older worker wrote (it lives 10 minutes), remove in
// the release after next.
const APPS = { claude: "Claude Code" };
const appOf = (group) => group?.peer?.app || APPS[group?.name] || group?.label || group?.name || "peer";

// The whole minutes left until +until+ (rounded up, at least 1 while it waits); 0 past it or unparsable.
export function waitMinutesLeft(until, now = Date.now()) {
  const end = Date.parse(until || "");
  if (Number.isNaN(end) || end <= now) return 0;
  return Math.max(1, Math.ceil((end - now) / 60_000));
}

// The waiting chip of +group+ (peer_chip.js peerGroups): its own state, "awaiting", apart from a send's "waiting".
// @return {key, name, state, label, title, dot, peer}
export function waitingChipModel(group, now = Date.now()) {
  const minutes = waitMinutesLeft(group?.peer?.waiting?.until, now);
  return { key: group.key, name: group.key, state: "awaiting", label: `${group.label} · waiting ${minutes} min`,
           title: `waiting for a ${appOf(group)} session: one that starts in this project pairs on its own`, dot: false,
           peer: true };
}

// The waiting chip's popover: the wait, the minutes left, Cancel (data-act="cancel": no confirm, it pairs nothing).
export function waitingPopoverTemplate(group, now = Date.now()) {
  const minutes = waitMinutesLeft(group?.peer?.waiting?.until, now);
  return html`<div class="ctx-pop-head"><strong>${group.label}</strong><span class="ctx-pop-kind">waiting</span
    ><button type="button" class="ctx-pop-close" data-act="close" aria-label="Close">×</button></div
    ><div class="peer-wait"><div class="peer-wait-txt"><div class="peer-wait-main">Waiting for a ${appOf(group)} session</div
    ><div class="peer-wait-sub">Start one in this project and it pairs on its own · ${minutes} min left</div></div
    ><button type="button" class="ghost" data-act="cancel">Cancel</button></div>`;
}
