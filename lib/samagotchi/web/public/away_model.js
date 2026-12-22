// "While you were away" in words: chi web's list (docs/internals/web-push.md,
// While you were away, has its fields) as what a row, the folded line and the
// header say, and which rows a list on screen keeps. Pure; away_view.js draws
// it.

import { fullTime, timeOf } from "./format.js";

const TITLES = [["need", "Needs you"], ["middle", "You were in the middle of"], ["finished", "Finished"], ["running", "Still running"]];
// The finished rows drawn before "+N more".
export const FINISHED_SHOWN = 3;
const MINUTE = 60;
const HOUR = 60 * MINUTE;
// From here on a time of yesterday is said by its day.
const BY_DAY = 12 * HOUR;

const line = (text, who = null) => ({ who, text });
const oneLine = (text) => String(text || "").replace(/\s+/g, " ").trim();

function waits(row) {
  const text = oneLine(row.text);
  if (!text) return "waiting for you";
  if (row.kind !== "approval") return text;
  // SessionNow says "approve: <tool> `<command>`".
  const command = /^approve: \S+ `(.*)`$/.exec(text);
  return command ? `Allow: ${command[1]}` : text.replace(/^approve: /, "Allow: ");
}

// How the session stands, for a row whose heading doesn't say it already
// (+named+: it does).
function stands(row, { named = false, running = null } = {}) {
  const text = oneLine(row.text);
  switch (row.state) {
    case "waiting": return line(waits(row));
    case "running": return running ? line(text, text ? `${running}:` : running) : line(text || "working");
    case "finished": return text ? line(text, named ? null : "Finished:") : line("finished");
    case "failed": return line(text ? `failed: ${text}` : "failed");
    case "stopped": return line(text ? `stopped by ${text}` : "stopped");
    default: return null;
  }
}

// The text not sent yet in a row's session. +draft+: this browser's own
// ({text, here} , here: it holds something; gone: it held it and doesn't any
// more).
function unsent(row, draft) {
  if (draft?.here) return line(oneLine(draft.text) || "an image", "Not sent yet:");
  return row.draft && !draft?.gone ? line("on another device", "Not sent yet:") : null;
}

// A row's one or two lines: [{who, text}], +who+ the muted words before it.
export function rowLines(row, draft = null) {
  const draftLine = row.draft || row.group === "middle" ? unsent(row, draft) : null;
  if (row.group !== "middle") return [stands(row, { named: row.group === "finished" }) || line(""), draftLine].filter(Boolean);
  const wrote = row.wrote ? line(oneLine(row.wrote.text), "You wrote:") : null;
  const lines = [wrote, draftLine || stands(row, { running: "Still running" })].filter(Boolean);
  return lines.length ? lines : [line("")];
}

// The age a row shows: for "in the middle of" its first line's, the owner's own.
export const rowAge = (row) => (row.group === "middle" && row.wrote ? row.wrote.age_s : row.age_s);

const midnight = (ms) => {
  const day = new Date(ms);
  return new Date(day.getFullYear(), day.getMonth(), day.getDate()).getTime();
};
// Calendar days between then and now, by this device's zone.
const daysAgo = (seconds, now) => Math.round((midnight(now) - midnight(now - seconds * 1000)) / (24 * HOUR * 1000));

// "25m", "7h", "yesterday", "3d"; "" for none.
export function ageWord(seconds, now = Date.now()) {
  if (seconds == null) return "";
  if (seconds < MINUTE) return "now";
  if (seconds < HOUR) return `${Math.floor(seconds / MINUTE)}m`;
  const days = daysAgo(seconds, now);
  if (seconds < BY_DAY || days < 1) return `${Math.floor(seconds / HOUR)}h`;
  return days === 1 ? "yesterday" : `${days}d`;
}

// How long the owner was away: "1 h 50 min"; a night or more by when they
// left: "since yesterday, 19:40", "since Sat, 19:30", "since 10 Dec, 09:30".
export function sinceText(seconds, now = Date.now()) {
  const days = daysAgo(seconds, now);
  if (seconds < BY_DAY || days < 1) {
    const hours = Math.floor(seconds / HOUR);
    const minutes = Math.floor((seconds % HOUR) / MINUTE);
    return [hours ? `${hours} h` : "", minutes || !hours ? `${minutes} min` : ""].filter(Boolean).join(" ");
  }
  // "Sat 19 Dec 2026 19:30:00"
  const [weekday, day, month, , clock] = fullTime(timeOf(now - seconds * 1000)).split(" ");
  const when = days === 1 ? "yesterday" : days < 7 ? weekday : `${day} ${month}`;
  return `since ${when}, ${clock.slice(0, 5)}`;
}

// The folded line's parts: [{text, need}].
export function lineParts({ need = 0, finished = 0 } = {}) {
  const parts = [need ? { text: `${need} need${need === 1 ? "s" : ""} you`, need: true } : null,
    finished ? { text: `${finished} finished`, need: false } : null].filter(Boolean);
  return parts.length ? parts : [{ text: "all seen", need: false }];
}

// The rows that keep a list alive, as chi web counts them (Rows::COUNTED):
// not the finished ones over its limit, which have no row to open.
export const waitsCount = (list) => (list?.rows || []).filter((row) => row.group === "need" || row.group === "finished").length;

// The groups with a row, in order: [{group, title, rows}].
export function groupsOf(rows) {
  return TITLES.map(([group, title]) => ({ group, title, rows: rows.filter((row) => row.group === group) })).filter((g) => g.rows.length);
}

// The list once session +id+ was opened, before chi web's answer says so: its
// rows leave, one that needs the owner stays until it no longer waits.
export function without(list, id) {
  const rows = list.rows.filter((row) => row.id !== id || row.group === "need");
  const left = list.rows.length - rows.length;
  const finished = left && list.rows.some((row) => row.id === id && row.group === "finished") ? 1 : 0;
  return { ...list, rows, opened: list.opened + 1, counts: { ...list.counts, finished: list.counts.finished - finished } };
}

// The rows on screen after a new answer to a fixed list: each keeps its
// place and group, those gone leave, and none comes under the finger (the
// next unfolding has them).
export function settled(shown, next) {
  const byId = new Map(next.map((row) => [row.id, row]));
  return shown.filter((row) => byId.has(row.id)).map((row) => ({ ...byId.get(row.id), group: row.group }));
}

// Two answers' breaks are one when they began at the same time (ms by this
// device's clock, from an age in whole seconds and a trip).
const SAME_BREAK_MS = 60_000;
export function sameBreak(a, b) {
  return a !== null && b !== null && Math.abs(a - b) < SAME_BREAK_MS;
}

// Whether a list that just came starts as one line. +sinceMs+: how long ago
// the owner left; +workedAgo+: since they last typed, sent or opened
// something on this page (null: never); +atEnd+: the reader is at the
// conversation's end.
export function startsFolded({ opened, sinceMs, workedAgo, atEnd }) {
  return opened > 0 || (workedAgo !== null && workedAgo < sinceMs - SAME_BREAK_MS) || !atEnd;
}
