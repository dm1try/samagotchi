// The now line's pieces as lit-html templates (its words: now_line.js),
// shared by the session cards (lists_view.js) and a family's rows
// (families_view.js).
import { html, nothing } from "./vendor/lit-html.js";
import { nowAgeText, nowLine } from "./now_line.js";

// The age a running or waiting line ends with (" · 12s"), which
// tickNowAges moves in place; nothing without a start. The text is bound
// as the .textContent property, never as a child: the tick replaces the
// span's children, and lit's marker for a child would go with them, so the
// next redraw in place would throw.
export function nowAgeTemplate(at, nowMs = Date.now()) {
  return at ? html`<span class="now-age" data-at=${at} .textContent=${nowAgeText(at, nowMs)}></span>` : nothing;
}

// A family row's second line: the member's live line, its words, mark,
// tooltip and phase colour (index.html .fr-now) a card's line 2 has;
// nothing when the session has none (+now+: its summary's `now`).
export function nowRowTemplate(now, nowMs = Date.now()) {
  const line = nowLine(now);
  return line
    ? html`<span class=${`fr-now now-${line.phase}`} title=${line.tip}>${line.text}${nowAgeTemplate(line.at, nowMs)}</span>`
    : nothing;
}
