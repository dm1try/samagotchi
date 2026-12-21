// The now line's pieces as lit-html templates (its words: now_line.js),
// shared by the session cards (lists_view.js).
import { html, nothing } from "./vendor/lit-html.js";
import { nowAgeText } from "./now_line.js";

// The age a running or waiting line ends with (" · 12s"), which
// tickNowAges moves in place; nothing without a start. The text is bound
// as the .textContent property, never as a child: the tick replaces the
// span's children, and lit's marker for a child would go with them, so the
// next redraw in place would throw.
export function nowAgeTemplate(at, nowMs = Date.now()) {
  return at ? html`<span class="now-age" data-at=${at} .textContent=${nowAgeText(at, nowMs)}></span>` : nothing;
}
