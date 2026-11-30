// The peer chips as a kind of the session bar's context chips (context_chips.js asks its kinds instead of
// branching on peer or source): one chip per peer the peers model (peer_data.js, GET …/peers) names as paired
// (peer_chip.js) or waited for (peer_wait.js), their popovers, and a message's read. A wrapper: the chips, their
// popovers and their words stay in those two modules. docs/internals/web-frontend.md, The peer exchange. Its own
// module: new exports go in new modules.

import { peerChipModel, peerGroups, peerKey, peerPopoverTemplate } from "./peer_chip.js";
import { waitingChipModel, waitingPopoverTemplate } from "./peer_wait.js";

// Wider than a source's (its actions on one line), and a bottom sheet in a phone's window (scene 2).
const SHAPE = Object.freeze({ width: 440, sheet: true, className: "peer-pop" });

// The peer kind. +peers+(): the peers model (null: none, no peer chips); +peerActions+: {status(name), drawn(id)}
// (context_chips.js createContextChips); +api+: {message(id, name, serial, box)}; +sessionId+(): the open session.
// @return a chip kind (context_chips.js), with peerOf(key): the peer of a chip's key, or null
export function createPeerChipKind({ peers = () => null, peerActions = {}, api, sessionId }) {
  const peerList = () => peerGroups(peers()?.peers?.() || []);
  const peerOf = (key) => peerList().find((peer) => peer.key === key) || null;
  const exchangesOf = (name) => peers()?.peer?.(name)?.exchanges || [];

  return {
    // A peer waited for and not paired yet: the waiting chip.
    chips: (now) => peerList().map((peer) => (peer.peer.paired_at ? peerChipModel(peer, exchangesOf(peer.name), now)
      : waitingChipModel(peer, now))),
    owns: (key) => !!peerOf(key),
    popover(key, { text, now }) {
      const peer = peerOf(key);
      if (!peer.peer.paired_at) return waitingPopoverTemplate(peer, now);
      return peerPopoverTemplate(peer, exchangesOf(peer.name), {
        text, now, status: peerActions.status?.(peer.name) || null, drawn: (id) => !!peerActions.drawn?.(id),
      });
    },
    label: (key) => peerOf(key).label,
    shape: SHAPE,
    // A message's text: +serial+, default the newest; none without a message.
    readText(key, { serial = null, box = null } = {}) {
      const peer = peerOf(key);
      const number = serial ?? peer?.peer.messages?.[0]?.serial;
      if (!peer || number === null || number === undefined) return null;
      return { name: `${peer.label}'s message #${number}`, read: () => api.message(sessionId(), peer.name, number, box) };
    },
    // At a session's open: the peers read (reusing the conversation's read if loaded or in flight).
    onLoad: () => { peers()?.refresh?.({ reuse: true }); },
    // Its chips count down or age ("waiting 8 min", "waiting 2m"): the minute's tick redraws them, sources or not.
    ticks: () => peerList().length > 0,
    keyFor: peerKey,
    peerOf,
  };
}
