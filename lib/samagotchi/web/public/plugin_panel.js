// The bundles' declared panels (a manifest's panels:, docs/plugins.md Panels) on chi web's bars. chi web serves them
// as rows {key, bundle, name, slot, label, title, blocks} (Web::PluginPanelRows): the owner's session_bar ones on GET
// …/context (context_chips.js hands each read over: read), a participant's participant_bar ones on their show
// (participant_main.js: participantBarWords). A block is {type: "participants"} (core's who-block), {type: "text",
// html} (session_bar: sanitised markdown) or {type: "text", text} (participant_bar: one plain line).
//
//   - A session_bar panel with the who-block lends core's Participants chip and panel (participants_panel.js): same
//     chip, same place, same popover, its head the panel's title and its text blocks around the who-block (whoFrame).
//   - A text-only session_bar panel: a chip of its own (its label) after the Participants chip, in that chip's look,
//     whose popover is its title and its text blocks (createPanelChips); a ⋯ row on a phone (more_sheet.js).
//   - A participant_bar panel: its line in the participant bar's rules place (participant_bar.js).
//
// Until the participants bundle declares its panels (B4), core draws the Participants chip and the bar's words with
// no panel too: WHO_FALLBACK and participant_bar.js RULES_TEXT. A block of a kind this page doesn't know (a newer chi
// web's) is one muted line, never a blank or a throw. Pure but for createPanelChips' popover shell.

import { html, nothing, render } from "./vendor/lit-html.js";
import { unsafeHTML } from "./vendor/directives/unsafe-html.js";
import { createChipPopover } from "./chip_popover.js";

// Core's who-block's type.
export const WHO = "participants";
// With no who-block panel declared, the Participants chip still shows (today's chip, before the participants bundle
// declares it). B4 turns it off with the bundle.
export const WHO_FALLBACK = true;
// The participant bar's lines at most.
export const BAR_WORDS_MAX = 2;

const rowsOf = (rows, slot) => (Array.isArray(rows) ? rows : [])
  .filter((row) => row && typeof row.key === "string" && row.slot === slot && Array.isArray(row.blocks));
const hasWho = (row) => row.blocks.some((block) => block?.type === WHO);
const idOf = (row) => `${row.bundle}/${row.name}`;

// The session_bar rows as the bar uses them: +who+, the first panel with the who-block (null: none), and +texts+,
// the panels without one, as chips {id, text, title, bundle}.
export function sessionBarPanels(rows) {
  const list = rowsOf(rows, "session_bar");
  const who = list.find(hasWho) || null;
  const texts = list.filter((row) => !hasWho(row)).map((row) => ({
    id: idOf(row), text: row.label || row.title || row.name, title: row.title || row.label || row.name, bundle: row.bundle,
  }));
  return { who, texts };
}

// The Participants chip the bar draws: core's +chip+ (participants_panel.js chipModel; null before its list is read or
// without participants_admin) when a who-block panel lends it, or with none declared (WHO_FALLBACK).
export function participantsChipFor(rows, chip) {
  return (sessionBarPanels(rows).who || WHO_FALLBACK) ? chip ?? null : null;
}

// One block in a panel's popover: a text block as a plugin chip's body, an unknown one as a muted line.
export function blockTemplate(block) {
  if (block?.type === "text" && typeof block.html === "string") return html`<div class="ctx-plugin-body">${unsafeHTML(block.html)}</div>`;
  if (block?.type === "text") return html`<div class="ctx-plugin-body"><p>${String(block.text ?? "")}</p></div>`;
  return html`<div class="ctx-pop-meta pnl-unknown">A ${String(block?.type || "")} block this chi web doesn't draw.</div>`;
}

// What a who-block panel puts around core's panel (participants_panel.js panelTemplate's +frame+): its title (the
// head's word) and its other blocks before and after the who-block, in their order; null without a who-block panel.
export function whoFrame(rows) {
  const { who } = sessionBarPanels(rows);
  if (!who) return null;
  const at = who.blocks.findIndex((block) => block?.type === WHO);
  const around = (blocks) => (blocks.length ? blocks.map(blockTemplate) : nothing);
  return { title: who.title || null, before: around(who.blocks.slice(0, at)), after: around(who.blocks.slice(at + 1)) };
}

// A text panel's chips, in one span (the bar folds them as one item: info_bar_model.js BAR_ITEMS "panels").
export function panelChipsTemplate(chips) {
  if (!chips?.length) return nothing;
  return html`<span class="panel-chips">${chips.map((chip) => html`<button type="button" class="model panel-chip" data-panel=${chip.id}
    title=${chip.title} aria-label=${chip.title} aria-haspopup="dialog" aria-expanded="false">${chip.text}</button>`)}</span>`;
}

// ⋯'s go: target for a text panel's row (more_sheet.js): "panel=<bundle>/<name>" → its chip; null for another name.
export const PANEL_GO = "panel=";
export function panelTarget(go) {
  return go.startsWith(PANEL_GO) ? `#infoText .panel-chip[data-panel="${go.slice(PANEL_GO.length)}"]` : null;
}

// A text panel's popover: the title, the bundle, ×; its blocks.
export function panelPopoverTemplate(row) {
  return html`<div class="ctx-pop-head"><strong>${row.title || row.label || row.name}</strong><span class="ctx-pop-kind">${row.bundle}</span
    ><button type="button" class="ctx-pop-close" data-act="close" aria-label="Close">×</button></div>${row.blocks.map(blockTemplate)}`;
}

// A participant's bar lines: the participant_bar panels' text, at most BAR_WORDS_MAX; [] for none.
export function participantBarWords(rows) {
  return rowsOf(rows, "participant_bar")
    .flatMap((row) => row.blocks.filter((block) => block?.type === "text" && block.text).map((block) => String(block.text)))
    .slice(0, BAR_WORDS_MAX);
}

// The owner's session_bar panels. el: #infoText (where the chips are drawn); session(): the open session's id;
// onChange(): the panels changed (redraw the bar). read(data): GET …/context's answer (its +panels+; none from an
// older chi web). bar(chip): {participants, panels}, the bar model's (participantsChipFor and the text chips);
// whoFrame(): the who-block panel's frame for participants_panel.js, or null.
export function createPanelChips({ el, session = () => null, onChange = () => {}, doc = document, win = window }) {
  let rows = [];
  let seen = "[]";
  let openId = null;
  const rowOf = (id) => rowsOf(rows, "session_bar").find((row) => !hasWho(row) && idOf(row) === id) || null;
  const shell = createChipPopover({
    id: "panelPopover", className: "ctx-popover panel-popover", width: 380, el, anchor: ".panel-chip", sheet: true,
    summary: (anchor) => (session() ? rowOf(anchor ? anchor.dataset.panel : openId) : null), session,
    show: (row) => {
      openId = idOf(row);
      shell.pop.setAttribute("aria-label", row.title || row.label || row.name);
      render(panelPopoverTemplate(row), shell.pop);
    },
    onClose: () => { openId = null; },
    onSubmit: () => {},
    doc, win,
  });

  return {
    read(data) {
      rows = Array.isArray(data?.panels) ? data.panels : [];
      const now = JSON.stringify(rows);
      if (now === seen) return;
      seen = now;
      shell.refresh();
      onChange();
    },
    bar: (chip) => ({ participants: participantsChipFor(rows, chip), panels: sessionBarPanels(rows).texts }),
    whoFrame: () => whoFrame(rows),
    close: () => shell.close(),
  };
}
