// A peer's answer in the conversation (turn_html.js noteBubbleTemplate
// draws a note with `peer` here): a bubble from the peer, its verdict and
// summary, and chi's instruction to the model folded behind "what chi told
// the agent". It keeps what a note that opens a wake turn carries (the
// classes `bubble note` and `turn-start`, data-opening-id, the time title):
// TURN_PROMPT (bubbles.js), card_stamps.js, stage_handoff.js OPENING,
// reload_check.js and revise_stack.js (its `.note-text`, the summary) read
// it as any wake note. A mailbox message's note has a `box` in its peer
// hash (data-peer-box); an older context answer's has none. The ↑ to the
// send and "Read the full answer" are
// slots peer_links.js fills (data-peer-slot: history_shape.js leaves them
// out, so live and an offscreen reload read alike). A note whose peer hash
// says `inline` holds the peer's text (peer_text.js): the bubble shows it
// in `.peer-text` under the summary: as the markdown the history read
// rendered (the note's `peer_html`, MessageDisplay#peer_text_html), else
// (a live context_added, an older server) as plain text that peer_links.js
// swaps for its markdown; its source kept in data-peer-md. The fold shows
// the rest, and the bubble is marked data-peer-inline (no "Read the full
// answer"). A summary the peer didn't send (`.note-text` is then the
// note's first line) is marked data-fallback (answer_fold.js's row reads the
// peer's text instead).
// Its own module: new exports go in new modules (web-frontend.md).

import { html, nothing } from "./vendor/lit-html.js";
import { unsafeHTML } from "./vendor/directives/unsafe-html.js";
import { fullTime } from "./format.js";
import { peerBlock } from "./peer_text.js";

const VERDICT_CLASS = { OK: "ok", CHANGES: "changes", UNSURE: "unsure" };

// The answer's verdict pill (the note's peer.verdict, the server's word):
// "VERDICT OK" with "round closed" when the peer agreed, CHANGES, UNSURE;
// nothing for none. The phone shows the bare word (CSS).
export function verdictTemplate(peer) {
  const kind = VERDICT_CLASS[peer?.verdict];
  if (!kind) return nothing;
  const closed = peer.agreed && peer.verdict === "OK"
    ? html`<span class="peer-closed">round closed</span>` : nothing;
  return html`<span class="peer-mark">${closed}<span class=${`peer-verdict ${kind}`}><span class="peer-long">VERDICT </span>${peer.verdict}</span></span>`;
}

// What the bubble says the peer answered: its summary, else the note's
// first line that says something (a quote's `> ` dropped), else "(no
// summary)". revise_stack.js labels a Revise version with it.
export function peerSummaryText(note) {
  const summary = String(note?.peer?.summary ?? "").trim();
  if (summary) return summary;
  const line = String(note?.content ?? "").split("\n").map((l) => l.replace(/^\s*>\s?/, "").trim()).find(Boolean);
  return line || "(no summary)";
}

// The bubble for +note+ (a context note with `peer`: {peer, label, re,
// summary, serial, verdict, said, agreed, inline}).
export function peerNoteTemplate(note) {
  const peer = note.peer || {};
  const name = peer.label || peer.peer || "Your peer";
  const cls = note.turn_start ? "bubble note turn-start peer-answer" : "bubble note peer-answer";
  const opening = note.turn_start && note.turn_id ? String(note.turn_id) : nothing;
  // A mailbox message's note (its peer hash has a box) reads its text by
  // its number; an older context answer's by its outbox source.
  const source = note.context_source || (peer.peer && !peer.box ? `${peer.peer}-outbox` : "");
  const attr = (value) => (value === null || value === undefined || value === "" ? nothing : String(value));
  const block = peer.inline ? peerBlock(note.content) : null;
  // Sanitized on the server (MarkdownRenderer), as an answer's html.
  const rendered = block && typeof note.peer_html === "string" && note.peer_html;
  const body = !block ? nothing
    : rendered ? html`<div class="peer-text markdown md-compact" data-peer-md=${block.text}>${unsafeHTML(rendered)}</div>`
      : html`<div class="peer-text" data-peer-md=${block.text}>${block.text}</div>`;
  const told = block ? block.rest : (note.content ?? "");
  return html`<div class=${cls} title=${fullTime(note.at) || nothing} data-opening-id=${opening} data-peer-source=${attr(source)} data-peer-name=${attr(peer.peer)} data-peer-re=${attr(peer.re)} data-peer-serial=${attr(peer.serial)} data-peer-box=${attr(peer.box)} data-peer-said=${attr(peer.said)} data-peer-inline=${block ? "1" : nothing}><div class="peer-head"><span class="peer-who">${name} answered</span><span class="peer-up-slot" data-peer-slot="up"></span>${verdictTemplate(peer)}</div><div class="note-text" data-fallback=${String(peer.summary ?? "").trim() ? nothing : "1"}>${peerSummaryText(note)}</div>${body}<div class="peer-foot"><span class="peer-full-slot" data-peer-slot="full"></span><details class="peer-told"><summary>what chi told the agent</summary><div class="peer-told-text">${told}</div></details></div></div>`;
}
