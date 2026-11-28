// A session's peer mailbox through chi web, for the peer chip
// (context_chips.js): one message's text, and Unpair. Owner only (chi web's
// …/peers routes). docs/internals/web-frontend.md, The peer exchange.
// Its own module: new exports go in new modules (web-frontend.md).

import { api } from "./data.js";

const base = (id, name) => `/api/sessions/${encodeURIComponent(id)}/peers/${encodeURIComponent(name)}`;

// GET …/peers/NAME/messages/SERIAL → {serial, text, summary, re, at, wake, receipt}.
export function getPeerMessage(id, name, serial, box = null, opts = {}) {
  if (box && typeof box === "object") { opts = box; box = null; }
  const query = box ? `?box=${encodeURIComponent(box)}` : "";
  return api(`${base(id, name)}/messages/${encodeURIComponent(serial)}${query}`, opts);
}

// DELETE …/peers/NAME (Unpair) → {unpaired, forwarded_to}: the pairing ends, its messages stay; forwarded_to names
// the chain's live link whose pairing ended too, when the session was continued (absent otherwise).
export function unpairPeer(id, name, opts = {}) {
  return api(base(id, name), { ...opts, method: "DELETE" });
}
