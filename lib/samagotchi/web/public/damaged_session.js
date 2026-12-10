// A broken session (docs/sessions.md, Messages file): its file reads, but
// its messages file doesn't hold what the file commits (a crash), so it
// can't be opened. The lists carry it as a row with `damaged`, the words a
// full load's "Session file corrupted" gives; the page shows them and opens
// nothing that would load its messages. A delete still takes it.
import { html, nothing } from "./vendor/lit-html.js";

// The badge a broken session's card or row wears (the error look), its
// words in the tooltip; nothing for a healthy one.
export function damagedBadge(s) {
  return s?.damaged ? html`<span class="error-badge" title=${s.damaged}>can't open: file damaged</span>` : nothing;
}

// The notice a tap on one shows, in place of opening it.
export function damagedNotice(id, words) {
  return `Can't open session ${String(id).slice(0, 8)}: its file is damaged (${words}).`;
}

// The words of +id+'s row in +sessions+ (the page's list) when a tap must
// stop there, else null. Not for one a worker runs: it heals the file on
// its next save, and the read's 404 still catches one that stays broken.
export function damagedIn(sessions, id) {
  const row = (sessions || []).find((s) => s.id === id);
  return row?.owner === "worker" ? null : row?.damaged || null;
}
