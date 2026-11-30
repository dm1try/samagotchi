// The context chips' groups (context_chips.js, the source kind): two or more sources of one bundle that names a label
// (its manifest's context_group:, GET …/context's row `group`, beside `provider`) fold into one chip, "PRs 3 · 2m", at
// the place of the group's first source; its popover lists them, and a row opens that source's own popover.
// A lone source of such a bundle, and a source with no bundle or no label, keep their own chip. Pure: rows in,
// entries and templates out. docs/internals/web-frontend.md, The context chips' groups.
//
// It reuses the chips' ageText and chipModel: an import cycle, safe since both sides call each other's functions
// only at call time (never while loading).

import { html, nothing } from "./vendor/lit-html.js";
import { ageText, chipModel } from "./context_chips.js";

// A group chip's key: "group:<provider>" (a source's name never holds ":").
const KEY_PREFIX = "group:";

// GET …/context's rows as the strip's entries, in row order, the muted ones left out: each a lone row, or a group
// {key: "group:<provider>", label, provider, rows} at its first source's place, for a bundle with a label and two or
// more of its sources.
export function groupRows(rows) {
  const shown = (rows || []).filter((row) => row && !row.muted);
  const counts = new Map();
  shown.forEach((row) => { if (row.provider && row.group) counts.set(row.provider, (counts.get(row.provider) || 0) + 1); });
  const groups = new Map();
  const entries = [];
  shown.forEach((row) => {
    if (!row.group || !(counts.get(row.provider) >= 2)) {
      entries.push(row);
      return;
    }
    let group = groups.get(row.provider);
    if (!group) {
      group = { key: `${KEY_PREFIX}${row.provider}`, label: row.group, provider: row.provider, rows: [] };
      groups.set(row.provider, group);
      entries.push(group);
    }
    group.rows.push(row);
  });
  return entries;
}

// Whether an entry of groupRows is a group (a row is not).
export const isGroup = (entry) => Array.isArray(entry?.rows);

// The group's chip (chipsTemplate's shape): "PRs 3 · 2m", the count in its own span. Its age is the newest fetch's,
// its state the worst of its sources' (error, then unread, then ok; empty only when all are), its dot when any has a
// change the agent hasn't read.
export function groupChipModel(group, now = Date.now()) {
  const states = chipModel(group.rows, now).map((chip) => chip.state);
  const state = ["error", "unread"].find((worst) => states.includes(worst))
    || (states.every((each) => each === "empty") ? "empty" : "ok");
  const age = ageText(newest(group.rows), now);
  const count = group.rows.length;
  const failed = states.filter((each) => each === "error").length;
  const why = failed ? `${failed} of them failed their last refresh`
    : group.rows.some((row) => row.unread) ? "a change the agent hasn't read" : "";
  return {
    name: group.key, state, dot: group.rows.some((row) => row.unread && row.has_text),
    label: html`${group.label} <span class="ctx-count">${count}</span>${age ? ` · ${age}` : nothing}`,
    title: [`${count} sources · ${group.provider}`, why].filter(Boolean).join(" · "),
  };
}

// The group's popover: its label, how many and whose, and one row per source (a button: its name, its one-line
// summary or why its refresh failed, its age and dot). The group has no action of its own.
export function groupListTemplate(group, now = Date.now()) {
  const chips = chipModel(group.rows, now);
  return html`<div class="ctx-pop-head"><strong>${group.label}</strong
    ><span class="ctx-pop-kind">${group.rows.length} sources · ${group.provider}</span
    ><button type="button" class="ctx-pop-close" data-act="close" aria-label="Close">×</button></div
    ><div class="ctx-group-rows">${group.rows.map((row, i) => {
      const state = chips[i].state;
      const summary = row.error ? `last refresh failed: ${row.error}` : (row.summary || (row.has_text ? "" : "no text yet"));
      return html`<button type="button" class=${`ctx-group-row ${state}`} data-act="member" data-member=${row.name}
        title=${chips[i].title}><span class="ctx-group-name">${row.name}</span><span class="ctx-group-sum">${summary}</span
        ><span class="ctx-group-age">${state === "unread" ? html`<span class="ctx-dot" aria-hidden="true"></span>` : nothing
        }${ageText(row.fetched_at, now)}</span></button>`;
    })}</div>`;
}

// The newest fetched_at of +rows+ (ISO), or null.
function newest(rows) {
  const times = rows.map((row) => Date.parse(row.fetched_at || "")).filter((at) => !Number.isNaN(at));
  return times.length ? new Date(Math.max(...times)).toISOString() : null;
}
