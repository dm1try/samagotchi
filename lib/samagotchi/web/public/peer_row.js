// A peer's answer as its closed row (answer_fold.js draws it): "<name> ·
// <verdict> · <summary> · N lines". Pure, no DOM. The summary is the one the
// peer sent without the verdict it wrote into it (PeerNote.payload parses
// the verdict out of the summary, so the row would say it twice); no summary,
// the first line of the peer's text. N counts the peer's own text only (the
// note's body), never the bubble's copy text; no body, no length.
// docs/internals/web-frontend.md, The peer exchange.
// Its own module: new exports go in new modules (web-frontend.md).
import { verdictWord } from "./peer_exchange.js";

// PeerNote::VERDICT, the Ruby side's: `VERDICT CHANGES`, `VERDICT: OK`; a
// copied template's `VERDICT OK|CHANGES` is none. It and summaryWithoutVerdict
// stay for notes saved before the payload carried `said` and an older
// worker's live notes: remove two releases on (a pre-said note's row then says
// its verdict twice, cosmetic). spec/fixtures/peer_said_cases.json pins both sides.
const VERDICT = /\bVERDICT:?\s*([A-Z]+)(?![A-Za-z|])/g;

const squash = (s) => s.replace(/\s+/g, " ").trim();

// +summary+ without its last verdict mark when that mark is +verdict+ (the
// server's word: the last mark it parsed), the punctuation it leaves tidied.
export function summaryWithoutVerdict(summary, verdict) {
  const s = String(summary ?? "");
  const last = [...s.matchAll(VERDICT)].at(-1);
  if (!last || !verdict || last[1] !== verdict) return squash(s);
  const before = s.slice(0, last.index).replace(/[\s([]+$/, "");
  const after = s.slice(last.index + last[0].length).replace(/^[\s)\]]*[,;.:—–-]?\s*/, "");
  const joined = squash(`${before} ${after}`).replace(/\(\s*\)|\[\s*\]/g, "");
  return squash(joined.replace(/[\s,;:—–-]+$/, ""));
}

// The row's words: {name, verdict, summary, size}. +verdict+: the server's
// word (OK, CHANGES, UNSURE) or none; +summary+: the summary the peer sent,
// or none; +said+: the server's summary without its verdict (PeerNote.said,
// the payload's `said`), else made here from +summary+; +first+: the first
// line of the peer's text (no summary); +lines+: the peer's text's lines,
// null with no text.
export function peerRowWords({ name = "", verdict = null, summary = "", said: given, first = "", lines = null } = {}) {
  const said = typeof given === "string" ? given : summaryWithoutVerdict(summary, verdict);
  const size = lines === null || lines === undefined ? "" : `${lines} line${lines === 1 ? "" : "s"}`;
  return { name: squash(String(name ?? "")), verdict: verdictWord(verdict), summary: said || squash(String(first ?? "")), size };
}
