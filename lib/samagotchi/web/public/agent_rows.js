// The closed row of an item agents write to each other: a delegate report
// (a user line chi brought in, data-source "delegate_report"), a turn's
// opening the owner didn't type (data-agent: an agent's, a schedule's, a
// child brief, a plugin's, chi send's: "‹origin label› · ‹first line› · N
// lines", opening_words.js) and a peer's answer (peer_note.js, `.bubble.note.peer-answer`). Its element and its
// words, drawn from the bubble it sits before: a report's "delegate report ·
// ‹first line› · N lines", a peer answer's "<name> <verdict> <summary> N
// lines" (peer_row.js). Which bubble gets one, its key and its stored open
// state are the owner's (answer_fold.js); this module only draws.
//
// A module of its own: static JS is cached at unversioned URLs, and a new
// export on an old module would blank the page. It imports only what
// answer_fold.js exports, and opening_words.js.
import { bubbleCopyText } from "./copy.js";
import { clip } from "./format.js";
import { foldLabel, foldRowText, lineCount } from "./answer_fold.js";
import { isDelegateReport, openingLine } from "./opening_words.js";
import { peerRowWords } from "./peer_row.js";
import { rowLabel } from "./quiet_notes.js";

// A delegate report, or a turn's opening the owner didn't type (data-agent:
// an agent's, a session's question, a schedule's, a child brief, a plugin's,
// chi send's; MessageDisplay's and :turn_started's agent mark, from
// ClientId.closed?), drawn as a report is.
export const REPORTS = '.bubble.user[data-source="delegate_report"], .bubble.user[data-agent]';
export const PEERS = ".bubble.note.peer-answer";
export const AGENT_ITEMS = `${REPORTS}, ${PEERS}`;

const ROW_CLASS = "answer-fold";
// A row's label, at most this long (CSS cuts it to the row's width).
const LABEL_CHARS = 160;

export const isReport = (bubble) => !!bubble?.matches?.(REPORTS);
export const isPeer = (bubble) => !!bubble?.matches?.(PEERS);

// A delegate report's lines before its body: "session: <id>",
// "status: <s>", "---".
const REPORT_HEADER = /^(?:(?:session|status):\s|---\s*$)/;

// A report row's label: its origin label (the bubble's) and its first
// heading or first line after the header.
export function reportLabel(text, origin = "") {
  const body = String(text ?? "").replace(/\r\n?/g, "\n").split("\n").filter((l) => !REPORT_HEADER.test(l.trim())).join("\n");
  const first = foldLabel(body);
  return clip([origin.trim(), first].filter(Boolean).join(" · "), LABEL_CHARS);
}

// An opening's row label: its origin label and its first line as sent (a
// prompt's, no heading picked, no report header stripped; a quote or code
// skipped: opening_words.js openingLine), the origin label alone without one.
function agentLabel(text, origin = "") {
  return clip([origin.trim(), openingLine(text)].filter(Boolean).join(" · "), LABEL_CHARS);
}

// A peer answer's row words (peer_row.js) from its bubble: the peer's label
// (".peer-who" is "<label> answered"), the server's verdict (the pill's
// class), the summary it sent (none: `.note-text` is a fallback,
// peer_note.js marks it), the lines of its own text (`.peer-text`'s
// source; none without a body).
const VERDICTS = { ok: "OK", changes: "CHANGES", unsure: "UNSURE" };

// The server's verdict of a peer answer's bubble (OK, CHANGES, UNSURE), or
// null.
export function peerVerdict(bubble) {
  const pill = bubble.querySelector(":scope > .peer-head .peer-verdict");
  const verdict = pill ? Object.keys(VERDICTS).find((k) => pill.classList.contains(k)) : null;
  return verdict ? VERDICTS[verdict] : null;
}

// A peer answer's name as its bubble says it ("<label> answered").
export function peerName(bubble) {
  const who = bubble.querySelector(":scope > .peer-head > .peer-who")?.textContent || "";
  return who.replace(/\s+answered\s*$/, "").trim() || bubble.dataset.peerName || "peer";
}

function peerRowOf(bubble) {
  const note = bubble.querySelector(":scope > .note-text");
  const body = bubble.querySelector(":scope > .peer-text");
  const text = body ? (body.dataset.peerMd ?? body.textContent) : null;
  const who = bubble.querySelector(":scope > .peer-head > .peer-who")?.textContent || "";
  return peerRowWords({
    name: who.replace(/\s+answered\s*$/, ""),
    verdict: peerVerdict(bubble),
    summary: note && !note.hasAttribute("data-fallback") ? note.textContent : "",
    said: bubble.dataset.peerSaid, // the server's (PeerNote.said); none on an older note
    first: (text !== null ? foldLabel(text, { display: true }) : "") || note?.textContent || "",
    lines: text !== null ? lineCount(text) : null,
  });
}

// Writes only what changed: the owner's settle redraws every row, and a
// write that changes nothing still wakes the other observers on #history.
function setText(el, text) {
  if (el && el.textContent !== text) el.textContent = text;
}

function setState(row, { folded, title, classes = {} }) {
  const expanded = folded ? "false" : "true";
  if (row.getAttribute("aria-expanded") !== expanded) row.setAttribute("aria-expanded", expanded);
  if (row.title !== title) row.title = title;
  for (const [name, on] of Object.entries({ folded, ...classes })) {
    if (row.classList.contains(name) !== on) row.classList.toggle(name, on);
  }
}

function drawPeerRow(row, bubble) {
  const folded = bubble.classList.contains("folded");
  const words = peerRowOf(bubble);
  setState(row, { folded, title: folded ? "Show the answer" : "Fold the answer" });
  for (const part of ["name", "verdict", "summary", "size"]) setText(row.querySelector(`.answer-fold-${part}`), words[part]);
}

// The row's spans: a report's own row "label size", a compact row (a peer
// answer's, a report's or a note's inside a run line, the mock-up's panel
// row) "name verdict summary size". Rebuilt when the shape changes.
const SHAPES = { label: ["label", "size"], compact: ["name", "verdict", "summary", "size"] };

function shape(row, want) {
  if (row.dataset.shape === want) return;
  const doc = row.ownerDocument;
  row.replaceChildren(...SHAPES[want].map((part) => {
    const el = doc.createElement("span");
    el.className = `answer-fold-${part}`;
    return el;
  }));
  row.dataset.shape = want;
}

const squash = (text) => String(text ?? "").replace(/\s+/g, " ").trim();

// A report's name in a line: the child's session ("child ab12cd", its
// header's `session:`), else its origin label.
function reportName(text, origin) {
  const id = /^session:\s*(\S+)/m.exec(String(text ?? ""))?.[1];
  return id ? `child ${id.slice(0, 6)}` : squash(origin) || "report";
}

// A row's title: a report's, an agent's message's.
const showTitle = (bubble, folded) => `${folded ? "Show" : "Fold"} the ${isDelegateReport(bubble) ? "report" : "message"}`;

// A report inside a run line: the mock-up's panel row, "child ab12cd ‹first
// line› N lines", opening to its text (CSS joins them). An agent's opening:
// its origin label and its first line as sent (no report header).
function drawReportLineRow(row, bubble) {
  shape(row, "compact");
  const folded = bubble.classList.contains("folded");
  const text = bubbleCopyText(bubble);
  setState(row, {
    folded, title: showTitle(bubble, folded),
    classes: { report: false, prompt: false, steered: false, compact: true, "report-row": true },
  });
  const n = lineCount(text);
  const origin = bubble.querySelector(":scope > .origin-label")?.textContent || "";
  const report = isDelegateReport(bubble);
  const words = { name: report ? reportName(text, origin) : squash(origin) || "agent", verdict: "",
    summary: report ? reportLabel(text) : openingLine(text), size: `${n} line${n === 1 ? "" : "s"}` };
  for (const part of SHAPES.compact) setText(row.querySelector(`:scope > .answer-fold-${part}`), words[part]);
}

function drawReportRow(row, bubble) {
  shape(row, "label");
  const folded = bubble.classList.contains("folded");
  const text = bubbleCopyText(bubble);
  const origin = bubble.querySelector(":scope > .origin-label")?.textContent || "";
  const own = { label: isDelegateReport(bubble) ? reportLabel(text, origin) : agentLabel(text, origin) };
  const { label, size } = foldRowText(text, { folded, ...own });
  setState(row, {
    folded, title: showTitle(bubble, folded),
    classes: { report: true, prompt: false, steered: bubble.classList.contains("steered"), compact: false, "report-row": false },
  });
  const [labelEl, sizeEl] = row.children;
  setText(labelEl, label);
  setText(sizeEl, size);
}

// Draws +row+ from +bubble+ (a report or a peer answer): its words, and its
// folded state from the bubble's class. +inLine+: under a run line, where a
// report's row is the compact panel row (a peer answer's always is).
export function drawAgentRow(row, bubble, { inLine = false } = {}) {
  if (isPeer(bubble)) drawPeerRow(row, bubble);
  else if (inLine) drawReportLineRow(row, bubble);
  else drawReportRow(row, bubble);
}

// A quiet item's words as its compact row in a line: its name (the notes
// row's, quiet_notes.js) and its text after that name.
export function noteRowWords(el) {
  const name = rowLabel([el]).names[0] || "note";
  let text;
  if (el.matches(".steer-row")) text = el.querySelector(".steer-text")?.textContent;
  else if (el.querySelector(":scope > .note-text")) text = el.querySelector(":scope > .note-text").textContent;
  else text = el.textContent;
  let said = squash(text);
  if (said.startsWith(`${name}: `)) said = said.slice(name.length + 2);
  if (el.matches(".objectives-entry")) said = said.replace(/^Objectives\s*/, "");
  return { name, summary: said };
}

// A note's compact row in a line (closed: the note is hidden under it; a tap
// shows it, never stored).
export function makeNoteRow(doc) {
  const row = doc.createElement("button");
  row.type = "button";
  row.className = `${ROW_CLASS} compact note-row folded`;
  shape(row, "compact");
  row.setAttribute("aria-expanded", "false");
  return row;
}

export function drawNoteRow(row, el, open) {
  const { name, summary } = noteRowWords(el);
  setState(row, { folded: !open, title: open ? "Hide the note" : "Show the note" });
  for (const [part, text] of [["name", name], ["verdict", ""], ["summary", summary], ["size", ""]]) {
    setText(row.querySelector(`:scope > .answer-fold-${part}`), text);
  }
}

// A new row for +bubble+ (a report or a peer answer), not drawn yet.
export function makeAgentRow(doc, bubble) {
  const peer = isPeer(bubble);
  const row = doc.createElement("button");
  row.type = "button";
  row.className = peer ? `${ROW_CLASS} peer compact` : ROW_CLASS;
  shape(row, peer ? "compact" : "label");
  return row;
}
