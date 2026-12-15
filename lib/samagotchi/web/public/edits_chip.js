// The ✂ chip in the session bar (messages-edit P4b; the design:
// ~/.claude/plans/messages-edit.mockup.html, sections 1 and 2): `✂ 37`, the
// edits in force on what the model is sent (the agent's, yours and plugins'),
// a bare ✂ when only chi's own stubs are, none when nothing is. A dot: the
// list changed since you last opened it (the working set chip's rule). On:
// the Model's view is showing. A tap opens the list (edits_panel.js); on a
// phone the chip is a row of the ⋯ sheet, "Edits · 37" (more_sheet.js).
//
// A module of its own: the page's modules are cached at unversioned URLs,
// and a new export on an old module would blank the page.

import { html, nothing } from "./vendor/lit-html.js";

// The chip for the open session: +edits+ the show's {count, stubs, waiting}
// (store.current.llmEdits), +changed+ (the dot), +on+ (the Model's view).
// @return {count, text, title, changed, on} or null (no chip)
export function editsChipModel(edits, { changed = false, on = false } = {}) {
  const count = Number(edits?.count) || 0;
  const stubs = Number(edits?.stubs) || 0;
  if (!count && !stubs) return null;
  const what = count ? `${count} edit${count === 1 ? "" : "s"} in force on what the model is sent` : "chi's own stubs of outdated outputs only";
  const title = `Edits: ${what}${changed ? ", changed since you last looked" : ""}. Open the list.`;
  return { count, text: count ? `✂ ${count}` : "✂", title, changed: !!changed, on: !!on };
}

export function editsChipTemplate(chip) {
  if (!chip) return nothing;
  const cls = `model edits-chip${chip.changed ? " changed" : ""}${chip.on ? " on" : ""}`;
  return html`<button type="button" class=${cls} title=${chip.title} aria-label=${chip.title} aria-haspopup="dialog" aria-expanded="false"><span class="edits-dot" aria-hidden="true"></span>${chip.text}</button>`;
}

// The ⋯ sheet's row for the folded chip: "Edits · 37".
export function editsRow(chip) {
  return { key: "edits", label: "Edits", value: chip.count ? String(chip.count) : "✂", go: "edits", attention: chip.changed ? "accent" : null };
}
