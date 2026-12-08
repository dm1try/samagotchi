// The bundles' declared panels (a manifest's panels:, docs/plugins.md Panels) on chi web's bars. chi web serves them
// as rows (Web::PluginPanelRows): the owner's session_bar ones on GET …/context (context_chips.js hands each read
// over: read), a participant's participant_bar ones on their show (participant_main.js: participantBarWords). A text
// panel's row is {key, bundle, name, slot, label, title, blocks}, a block {type: "text", html} (session_bar: sanitised
// markdown) or {type: "text", text} (participant_bar: one plain line); a view panel's {key, bundle, name, slot, label,
// title, view, version, tip, dot, dot_until, state, rev}: the bundle's words for its chip while its worker runs
// (ctx.panels), else the manifest's label.
//
//   - A session_bar panel is a chip in .panel-chips (one bar item, info_bar_model.js BAR_ITEMS "panels"), a ⋯ row on
//     a phone (more_sheet.js), its dot and state drawn as a bundle chip's. A text panel's chip opens its own popover
//     (its title and its text blocks: createPanelChips); a view panel's opens the view panel (view_panel.js), which
//     asks the session's command for what it shows.
//   - A participant_bar panel: its line in the participant bar's rules place (participant_bar.js).
//
// The participants bundle declares the Participants panel (a view panel) and the participant bar's line: without it,
// no Participants chip, panel or ⋯ row and no bar words. A block of a kind this page doesn't know (a newer chi web's)
// is one muted line, never a blank or a throw. Pure but for createPanelChips' popovers.

import { html, nothing, render } from "./vendor/lit-html.js";
import { unsafeHTML } from "./vendor/directives/unsafe-html.js";
import { createChipPopover } from "./chip_popover.js";
import { createViewPanel } from "./view_panel.js";

// The participant bar's lines at most.
export const BAR_WORDS_MAX = 2;

const isView = (row) => typeof row?.view === "string" && row.view !== "";
const rowsOf = (rows, slot) => (Array.isArray(rows) ? rows : [])
  .filter((row) => row && typeof row.key === "string" && row.slot === slot && (Array.isArray(row.blocks) || isView(row)))
  // An older chi web's panel with core's participants block: drawn nowhere.
  .filter((row) => isView(row) || !row.blocks.some((block) => block?.type === "participants"));
const idOf = (row) => `${row.bundle}/${row.name}`;

// A view panel's dot now: "on" until its dot_until, "off" after; else its dot ("on", "off") or none.
function dotOf(row, now) {
  const until = Date.parse(row.dot_until || "");
  if (Number.isFinite(until)) return now < until ? "on" : "off";
  return row.dot === "on" || row.dot === "off" ? row.dot : null;
}

// The session_bar rows as the bar's chips, text and view panels alike: [{id, text, title, heading, bundle, view, dot,
// state, rev}] (+title+ the tooltip: a view panel's tip, else its title; +heading+ the panel's title, its ⋯ row's
// name; +dot+ worked out against +now+ at each draw).
export function sessionBarPanels(rows, now = Date.now()) {
  return rowsOf(rows, "session_bar").map((row) => ({
    id: idOf(row), text: row.label || row.title || row.name, title: row.tip || row.title || row.label || row.name,
    heading: row.title || row.label || row.name, bundle: row.bundle,
    view: isView(row) ? row.view : null, dot: isView(row) ? dotOf(row, now) : null,
    state: row.state === "warn" || row.state === "error" ? row.state : null, rev: Number(row.rev) || 0,
  }));
}

// One block in a panel's popover: a text block as a plugin chip's body, an unknown one as a muted line.
export function blockTemplate(block) {
  if (block?.type === "text" && typeof block.html === "string") return html`<div class="ctx-plugin-body">${unsafeHTML(block.html)}</div>`;
  if (block?.type === "text") return html`<div class="ctx-plugin-body"><p>${String(block.text ?? "")}</p></div>`;
  return html`<div class="ctx-pop-meta pnl-unknown">A ${String(block?.type || "")} block this chi web doesn't draw.</div>`;
}

// The panels' chips, in one span (the bar folds them as one item: info_bar_model.js BAR_ITEMS "panels"): a dot (grey
// for "off", the accent for "on") and a warn or error look when the bundle says so; a view panel's chip is marked
// data-view (its popover is the view panel's).
export function panelChipsTemplate(chips) {
  if (!chips?.length) return nothing;
  return html`<span class="panel-chips">${chips.map((chip) => html`<button type="button" class=${`model panel-chip${
    chip.dot === "on" ? " present" : ""}${chip.state ? ` ${chip.state}` : ""}`} data-panel=${chip.id} data-view=${chip.view || nothing}
    title=${chip.title} aria-label=${chip.title} aria-haspopup="dialog" aria-expanded="false">${chip.dot
      ? html`<span class="pc-dot" aria-hidden="true"></span>` : nothing}${chip.text}</button>`)}</span>`;
}

// ⋯'s go: target for a panel's row (more_sheet.js): "panel=<bundle>/<name>" → its chip; null for another name.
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
    .flatMap((row) => (row.blocks || []).filter((block) => block?.type === "text" && block.text).map((block) => String(block.text)))
    .slice(0, BAR_WORDS_MAX);
}

// The owner's session_bar panels. el: #infoText (where the chips are drawn); session(): the open session's id;
// onChange(): the panels changed (redraw the bar). read(data): GET …/context's answer (its +panels+; none from an
// older chi web). bar(): {participants: null, panels} for the bar model (+participants+ kept for a cached older
// app.js, which spreads bar(chip) into it), whoFrame(): null (the same). A view panel's popover is view_panel.js's,
// given ask, restart and toast (createViewPanel).
export function createPanelChips({ el, session = () => null, onChange = () => {}, ask = null, restart = null, toast = () => {},
                                   doc = document, win = window }) {
  let rows = [];
  let seen = "[]";
  let openId = null;
  const rowOf = (id, view) => rowsOf(rows, "session_bar").find((row) => isView(row) === view && idOf(row) === id) || null;
  const shell = createChipPopover({
    id: "panelPopover", className: "ctx-popover panel-popover", width: 380, el, anchor: ".panel-chip:not([data-view])", sheet: true,
    summary: (anchor) => (session() ? rowOf(anchor ? anchor.dataset.panel : openId, false) : null), session,
    show: (row) => {
      openId = idOf(row);
      shell.pop.setAttribute("aria-label", row.title || row.label || row.name);
      render(panelPopoverTemplate(row), shell.pop);
    },
    onClose: () => { openId = null; },
    onSubmit: () => {},
    doc, win,
  });
  const unasked = () => Promise.reject(new Error("Reload the page to use this panel."));
  const views = createViewPanel({ el, session, rowOf: (id) => rowOf(id, true), ask: ask || unasked, restart: restart || unasked,
                                  toast, doc, win });

  return {
    read(data) {
      rows = Array.isArray(data?.panels) ? data.panels : [];
      const now = JSON.stringify(rows);
      if (now === seen) return;
      seen = now;
      shell.refresh();
      views.read();
      onChange();
    },
    bar: () => ({ participants: null, panels: sessionBarPanels(rows) }),
    whoFrame: () => null,
    close: () => {
      shell.close();
      views.close();
    },
  };
}
