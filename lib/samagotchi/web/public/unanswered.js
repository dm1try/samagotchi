// The lines sent from this browser that have no answer yet, one entry in its
// storage each, from just before the request until its answer (drafts.js
// sending, settle). A page that ends in between (a reload, iOS) leaves its
// entry: the next load sends the line again with the same id, or puts it back
// into its session's draft (resend.js). The id (send_id) is what lets chi web
// tell a line sent again from a new one (KnownInput): it runs once.
//
// An entry: {id, session, who, kind, send, request, line, at}: +who+ the page's
// ("owner", "participant": one browser may hold both, and neither sends the
// other's), +kind+ "turn" or "command", +send+ the prompt or command line,
// +request+ the request's other fields, +line+ the draft's text it came from.
import { readStored, removeStored, storedKeys, writeStored } from "./storage.js";

const KEY = "chi_unanswered:";
// How long after its send a line is still sent again by itself. Later the
// person may have gone on: the line only goes back into its draft.
const FRESH_MS = 60 * 1000;

export const fresh = (entry, now = Date.now()) => now - entry.at < FRESH_MS;

// A random UUID (v4); crypto.randomUUID is missing on a page over plain http.
export function newSendId() {
  const bytes = globalThis.crypto.getRandomValues(new Uint8Array(16));
  bytes[6] = (bytes[6] & 0x0f) | 0x40;
  bytes[8] = (bytes[8] & 0x3f) | 0x80;
  const hex = [...bytes].map((b) => b.toString(16).padStart(2, "0")).join("");
  return [hex.slice(0, 8), hex.slice(8, 12), hex.slice(12, 16), hex.slice(16, 20), hex.slice(20)].join("-");
}

// @return false when this browser didn't store it (a full or blocked storage)
export function keepUnanswered(entry) {
  writeStored(KEY + entry.id, JSON.stringify(entry));
  return isUnanswered(entry.id);
}

export const isUnanswered = (id) => readStored(KEY + id) !== null;

export const forgetUnanswered = (id) => removeStored(KEY + id);

// Every entry, the oldest first; one that can't be read is removed.
export function unanswered() {
  return storedKeys(KEY).flatMap((key) => {
    try {
      const entry = JSON.parse(readStored(key));
      if (["id", "session", "kind", "send", "line"].every((field) => typeof entry?.[field] === "string") && Number.isFinite(entry.at)) return [entry];
    } catch (_) {}
    removeStored(key);
    return [];
  }).sort((a, b) => a.at - b.at);
}
