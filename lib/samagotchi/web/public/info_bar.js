// The session bar's info line (#infoText), four groups with hairlines
// between them: the identity (the open session's id, a button that copies
// the full id; status, ctx, speed, the session clock), the setup (the ⚙
// settings chip: thinking, reasoning history, LLM context; the model, the
// 🧰 toolkit chip, model notes, memories or the working set, the ✂ edits), the relations
// (chain links, the parent, delegates, participants) and the trail (folder,
// the worker's version badge). One row at every width: what doesn't fit
// folds into ⋯ (bar_fold.js, by BAR_ITEMS' ranks). A lit-html template over a
// plain model (info_bar_model.js, applied by app.js's updateInfoBar), so the markup lives here and
// runs under node --test (spec/web/public/info_bar.test.js).
//
// It is redrawn every second while a turn runs (the session clock): lit
// writes only what changed, so a shown tooltip stays up, a press on one of
// its buttons isn't lost to a rewrite, and the chips' popovers keep their
// anchor (clicks on it are delegated, app.js and the chip controls).

import { html, nothing, render } from "./vendor/lit-html.js";
import { memChipText, memChipTitle } from "./format.js";
import { ALL_SESSIONS_HASH, sessionHash } from "./route.js";
import { chipTemplate as settingsChip } from "./settings_chip.js";
import { chipTemplate as toolkitChip } from "./toolkit_chip.js";
import { panelChipsTemplate } from "./plugin_panel.js";
import { editsChipTemplate } from "./edits_chip.js";
import { SCHEDULE_ICON } from "./schedule_marks.js";

export const PREV = "←";
// The session clock's placeholder before its first turn: the chip shows
// from the start, so the first turn doesn't add it to the line.
export const CLOCK_NONE = "–";
export const NEXT = "→";

// A chain's ← / → link (chains.js chainNeighbours): its date or time (else
// its short id), its id, full start and preview in the tooltip; classed
// chain-prev or chain-next by its side (info_bar_model.js BAR_ITEMS). +link+:
// {id, date, stamp, preview, archived} (info_bar_model.js chainLinkView).
export function chainLinkTemplate(link, arrow, what) {
  const short = String(link.id).slice(0, 8);
  const title = `${what}: ${short}${link.stamp ? ` · ${link.stamp}` : ""}${link.preview ? ` · ${link.preview}` : ""}${link.archived ? " (archived)" : ""}`;
  const text = arrow === PREV ? `${arrow} ${link.date || short}` : `${link.date || short} ${arrow}`;
  const side = arrow === PREV ? "chain-prev" : "chain-next";
  return html`<a class=${`model chain-link ${side}`} href=${sessionHash(link.id)} title=${title}>${text}</a>`;
}

// `memories: a, b · preloaded: c · muted: d`: the used memories always,
// the session's --memory and --mute lists only when there are any.
export function memoriesTooltip(used, preloaded, muted) {
  const parts = [`memories: ${(used || []).join(", ") || "—"}`];
  if (preloaded && preloaded.length) parts.push(`preloaded: ${preloaded.join(", ")}`);
  if (muted && muted.length) parts.push(`muted: ${muted.join(", ")}`);
  return parts.join(" · ");
}

// The open session's worker runs an older chi than the newest installed
// (update_notice.js workerBadge): its badge, with Restart when it can.
function workerBadgeTemplate(worker) {
  if (!worker?.badge) return nothing;
  const { badge, busy } = worker;
  const button = badge.restart
    ? html`<button type="button" class="worker-restart" ?disabled=${busy}>${busy ? "restarting…" : "Restart"}</button>`
    : nothing;
  return html`<span class="worker-badge" title=${badge.title}>${badge.text}${button}</span>`;
}

function kidsTemplate(kids) {
  if (!kids) return nothing;
  const waiting = kids.waitingText ? html` · <span class="kids-waiting">${kids.waitingText}</span>` : nothing;
  return html`<a class=${`model children-chip${kids.waitingText ? " waiting" : ""}`} href=${ALL_SESSIONS_HASH} title=${`${kids.title} (all sessions)`}>${kids.text}${waiting}</a>`;
}

// The working set's chip (web.working_set), in the mem chip's place: a dot
// (the accent when the set changed since its list was last opened) and
// "set N". It shows from the session's start, "set 0" muted while the set
// is empty, so the turn's first read doesn't widen the line (a wider line
// can wrap the folder onto the next row and move the stage).
// +chip+: {n, changed}.
export function workingSetChipTemplate(chip) {
  if (!chip) return nothing;
  const what = chip.n ? `${chip.n} item${chip.n === 1 ? "" : "s"} this session brought into context` : "nothing this session brought into context yet";
  const title = `Working set: ${what} (files, memories, URLs)${chip.changed ? ", changed since you last looked" : ""}. Open the list.`;
  const cls = `model ws-chip${chip.changed ? " changed" : ""}${chip.n ? "" : " empty"}`;
  return html`<button type="button" class=${cls} title=${title} aria-label=${title} aria-haspopup="dialog" aria-expanded="false"><span class="ws-dot" aria-hidden="true"></span>set ${chip.n}</button>`;
}

// The info line for +bar+, nothing without a session (the start page hides
// the bar). +bar+:
//   id, status (the chip's class; statusText its word when another,
//   statusTip, runningNow: it is a button), model ({text, title,
//   mismatch}: format.js modelLabel), chain ({prev, next}: chainLinkTemplate's
//   links or null), parent ({id, title} or null), kids (format.js
//   childrenSummary), settings ({thinking, reasoningHistory, llmContext}:
//   the ⚙ chip's summaries, settings_chip.js; reasoningHistory null on a
//   native host: no row), toolkit ({summary, defaultKit}: the 🧰
//   chip's, toolkit_chip.js; null: none), notes
//   ({text, title} or null), memories (the used names), workingSet
//   (web.working_set on: {chip}, the working set's chip in place of the
//   mem chip; null: off), edits (the ✂ chip, edits_chip.js; null: none), dir, ctx ({text,
//   tip}), speed ({text, tip, empty}: empty, a muted placeholder before the
//   first generation; null: no chip), clock (the session time's text, "" for
//   none: the muted CLOCK_NONE), worker ({badge, busy} or null), panels (the
//   bundles' panels' chips: plugin_panel.js sessionBarPanels).
// Four span.bar-group, left to right: identity (the id, status, ctx, speed,
// the session clock), setup (⚙, the model, 🧰, model notes, memories or the
// working set), relations (the pruned note, chain links, the parent,
// delegates, the bundles' panels (the participants bundle's among them); drawn only when it has a part) and trail (the
// folder, the worker's badge). A span.bar-sep before each group but the
// first, classed by the group it precedes (sep-setup…): the fold
// (bar_fold.js) names a group left with nothing on the row in #infoBar's
// data-empty-groups, and index.html's CSS hides it and its hairline.
export function infoBarHtml(bar) {
  if (!bar) return nothing;
  const memories = bar.memories || [];
  const sep = (group) => html`<span class=${`bar-sep sep-${group}`} aria-hidden="true"></span>`;
  const identity = html`<button type="button" class="id" title=${`Session id ${bar.id}: click to copy it`}>${String(bar.id).slice(0, 8)}</button>${statusTemplate(bar)}<span class="model ctx" title=${bar.ctx.tip}>${bar.ctx.text}</span>${bar.speed ? html`<span class=${`model speed${bar.speed.empty ? " empty" : ""}`} title=${bar.speed.tip}>${bar.speed.text}</span>` : nothing}<span class=${`model session-time${bar.clock ? "" : " empty"}`} title=${bar.clock ? "This session's time: its turns, and the running one" : "This session's time: no turn yet"}>${bar.clock || CLOCK_NONE}</span>`;
  const setup = html`${settingsChip(bar.settings)}${modelTemplate(bar.model)}${toolkitChip(bar.toolkit)}${bar.notes ? html`<span class="model notes-chip" title=${bar.notes.title}>${bar.notes.text}</span>` : nothing}${bar.workingSet ? workingSetChipTemplate(bar.workingSet.chip) : memories.length ? html`<span class="model mem-chip" title=${memChipTitle(memories)}>${memChipText(memories)}</span>` : nothing}${editsChipTemplate(bar.edits)}`;
  const pruned = !!bar.chain?.pruned && !bar.chain?.prev;
  const related = !!(bar.chain?.prev || bar.chain?.next || pruned || bar.parent || bar.kids || bar.panels?.length);
  // A chain whose earlier link was deleted (by hand, or a schedule's prune:
  // one word for both, the logs say who): the link before this one
  // is gone, so there is nothing to link to — the bar says so instead.
  const relations = related
    ? html`${sep("relations")}<span class="bar-group relations">${pruned ? html`<span class="model chain-pruned" title="The links before this one were deleted">↩ earlier links deleted</span>` : nothing}${bar.chain?.prev ? chainLinkTemplate(bar.chain.prev, PREV, "The previous link of this chain") : nothing}${bar.chain?.next ? chainLinkTemplate(bar.chain.next, NEXT, "The next link of this chain") : nothing}${bar.parent ? html`<a class="model parent" href=${sessionHash(bar.parent.id)} title=${bar.parent.title}>↑ ${String(bar.parent.id).slice(0, 8)}</a>` : nothing}${kidsTemplate(bar.kids)}${panelChipsTemplate(bar.panels)}</span>`
    : nothing;
  const trail = html`<span class="dir" title=${bar.dir || ""}><bdi>${bar.dir || ""}</bdi></span>${workerBadgeTemplate(bar.worker)}`;
  return html`<div class="meta"><span class="bar-group identity">${identity}</span>${sep("setup")}<span class="bar-group setup">${setup}</span>${relations}${sep("trail")}<span class="bar-group trail">${trail}</span></div>`;
}

// The status chip: a button that opens Running now (running_now.js) where the
// session has it (+runningNow+: info_bar_model.js), else plain text.
function statusTemplate(bar) {
  const cls = bar.status ? `status ${bar.status}` : "status";
  const word = bar.statusText || bar.status || "";
  if (!bar.runningNow) return html`<span class=${cls} title=${bar.statusTip || nothing}><span>${word}</span></span>`;
  return html`<button type="button" class=${cls} title=${bar.statusTip || nothing} aria-haspopup="dialog" aria-expanded="false" aria-label=${`${word}: running now`}><span>${word}</span></button>`;
}

// The model's name: a button that opens the session's model list when the
// session may switch (+switchable+: model_switch.js modelSwitchable, with its
// words in +switchTitle+ / +switchLabel+), else plain text (while a turn runs
// its tooltip says so: +runningTitle+, the bar's only, so ⋯'s row stays plain).
function modelTemplate(model) {
  const cls = `model model-name${model.mismatch ? " served-mismatch" : ""}`;
  if (!model.switchable) return html`<span class=${cls} title=${model.runningTitle || model.title}>${model.text}</span>`;
  return html`<button type="button" class=${`${cls} switch`} data-model-switch title=${model.switchTitle || model.title}
    aria-label=${model.switchLabel || nothing} aria-haspopup="listbox" aria-expanded="false"><span class="mn-text">${model.text}</span><svg class="mn-chev" viewBox="0 0 8 8" aria-hidden="true"><path d="M1.5 3l2.5 2.5L6.5 3"></path></svg></button>`;
}

// The schedules waiting on the open session (+notice+: {lines, busy},
// info_bar_model.js; the lines schedule_marks.js scheduleLines'): one line
// each, ⏸ and its sentence, Start on a stopped session's first line
// (version_notices.js wires it). Not a BAR_ITEMS chip: #infoBar is one row.
function scheduleNoticeTemplate(notice) {
  if (!notice?.lines?.length) return nothing;
  const start = (line) => (line.start
    ? html`<button type="button" class="ghost sched-start" ?disabled=${notice.busy} title="Start this session: its schedules run again">${notice.busy ? "starting…" : "Start"}</button>`
    : nothing);
  return html`${notice.lines.map((line) => html`<div class="sched-line" data-schedule=${line.id}><span class="sched-icon" aria-hidden="true">${SCHEDULE_ICON}</span><span class="sched-text">${line.text}${line.after ? html`<span class="sched-after">${line.after}</span>` : nothing}</span>${start(line)}</div>`)}`;
}

// Draws +bar+ into +el+ (#infoText), with the memories in its tooltip
// (with the working set on, its list says them instead), and its schedule
// notice into +noticeEl+ (#scheduleNotice, under #infoBar; hidden with no
// line or no session).
export function renderInfoBar(el, bar, noticeEl = null) {
  render(infoBarHtml(bar), el);
  el.title = bar && !bar.workingSet ? memoriesTooltip(bar.memories, bar.preloaded, bar.muted) : "";
  if (!noticeEl) return;
  render(scheduleNoticeTemplate(bar?.notice), noticeEl);
  noticeEl.hidden = !bar?.notice?.lines?.length;
}
