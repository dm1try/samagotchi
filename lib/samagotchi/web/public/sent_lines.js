// The lines on their way from this browser, per session: kept from the send
// until its answer (drafts.js sending, settle). A page that ends before the
// answer leaves its line here, and only here when the request was cut before
// chi web read it: the draft's saved copy leaves it out, and the prompt
// history has only what a worker took. So ↑ in that session offers it.
import { forget, read, write } from "./session_prefs.js";
import { SENT_LINES } from "./sent_lines_key.js";

const KEEP_MS = 24 * 60 * 60 * 1000;

// +session+'s lines, oldest first: [{line, at, after}]; +after+: the history's
// newest entry when the line was first offered (null: it had none), its place.
function lines(session, now) {
  try {
    const list = JSON.parse(read(SENT_LINES, session) ?? "[]");
    return (Array.isArray(list) ? list : []).filter((l) => typeof l?.line === "string" && now - l.at < KEEP_MS);
  } catch (_) {
    return [];
  }
}

function save(session, list) {
  if (list.length) write(SENT_LINES, session, JSON.stringify(list));
  else forget(SENT_LINES, session);
}

export function keepSent(session, line, { now = Date.now() } = {}) {
  const kept = String(line).trim();
  if (!session || !kept) return;
  save(session, [...lines(session, now).filter((l) => l.line !== kept), { line: kept, at: now }]);
}

export function forgetSent(session, line, { now = Date.now() } = {}) {
  if (!session) return;
  const kept = String(line).trim();
  save(session, lines(session, now).filter((l) => l.line !== kept));
}

// +entries+ (the ↑ history, oldest first) with +session+'s lines that aren't
// in it, each after the entry that was the newest when it was first offered.
// One the history has by now, or whose place fell off it, is forgotten.
export function withSent(session, entries, { now = Date.now() } = {}) {
  if (!session) return entries;
  const list = [...entries];
  // From the newest line: an older one with the same place goes before it.
  const rest = lines(session, now).filter((l) => !entries.includes(l.line)).reverse().flatMap((l) => {
    const after = l.after === undefined ? entries.at(-1) ?? null : l.after;
    const at = after === null ? 0 : list.lastIndexOf(after) + 1;
    if (after !== null && !at) return [];
    list.splice(at, 0, l.line);
    return [{ ...l, after }];
  });
  save(session, rest.reverse());
  return list;
}

// The composer's loadHistory (null: this viewer has no ↑) with the open session's lines in it.
export function withSentLines(load, selected) {
  return load && (() => {
    const session = selected();
    return load().then((entries) => withSent(session, entries));
  });
}
