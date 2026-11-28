// The closed row of an item agents write to each other: a delegate report
// (a user line chi brought in, data-source "delegate_report") and a peer's
// answer (peer_note.js, `.bubble.note.peer-answer`). Its element and its
// words, drawn from the bubble it sits before: a report's "delegate report ·
// ‹first line› · N lines", a peer answer's "<name> <verdict> <summary> N
// lines" (peer_row.js). Which bubble gets one, its key and its stored open
// state are the owner's (answer_fold.js); this module only draws.
//
// A module of its own: static JS is cached at unversioned URLs, and a new
// export on an old module would blank the page. It imports only what
// answer_fold.js exported in the last release, and neither module uses the
// other's bindings at its top level (answer_fold.js re-exports reportLabel
// from here: an import cycle that is safe that way).
import { bubbleCopyText } from "./copy.js";
import { clip } from "./format.js";
import { foldLabel, foldRowText, lineCount } from "./answer_fold.js";
import { peerRowWords } from "./peer_row.js";

export const REPORTS = '.bubble.user[data-source="delegate_report"]';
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

function drawReportRow(row, bubble) {
  const folded = bubble.classList.contains("folded");
  const text = bubbleCopyText(bubble);
  const own = { label: reportLabel(text, bubble.querySelector(":scope > .origin-label")?.textContent || "") };
  const { label, size } = foldRowText(text, { folded, ...own });
  setState(row, {
    folded, title: folded ? "Show the report" : "Fold the report",
    classes: { report: true, prompt: false, steered: bubble.classList.contains("steered") },
  });
  const [labelEl, sizeEl] = row.children;
  setText(labelEl, label);
  setText(sizeEl, size);
}

// Draws +row+ from +bubble+ (a report or a peer answer): its words, and its
// folded state from the bubble's class.
export function drawAgentRow(row, bubble) {
  if (isPeer(bubble)) drawPeerRow(row, bubble);
  else drawReportRow(row, bubble);
}

// A new row for +bubble+ (a report or a peer answer), not drawn yet.
export function makeAgentRow(doc, bubble) {
  const peer = isPeer(bubble);
  const row = doc.createElement("button");
  row.type = "button";
  row.className = peer ? `${ROW_CLASS} peer` : ROW_CLASS;
  const span = (part) => {
    const el = doc.createElement("span");
    el.className = `answer-fold-${part}`;
    return el;
  };
  row.append(...(peer ? ["name", "verdict", "summary", "size"] : ["label", "size"]).map(span));
  return row;
}
