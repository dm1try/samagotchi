// A bundle's own chip in the session bar (ctx.chips, docs/plugins.md, Chips): GET …/context's `chips`, each a label
// (with an age that ticks when the bundle gave a time), one of core's three looks (ok, warn, error), an optional dot,
// and a small card a tap opens: the chip's name and bundle, the bundle's text (its body_html, rendered and sanitised
// by the server as a card's) and up to four buttons, each a session command or an http(s) link whose host is named
// under them. A chip with no text and no buttons opens nothing. Pure: a chip in, a model or a template out; the kind
// that holds them is plugin_chip_kind.js. docs/internals/web-frontend.md, The plugin chips.
//
// It reuses the chips' ageText: an import cycle, safe since it is called only at call time (as context_groups.js).

import { html, nothing } from "./vendor/lit-html.js";
import { unsafeHTML } from "./vendor/directives/unsafe-html.js";
import { ageText } from "./context_chips.js";
import { cardActions, cardActionUrl } from "./card_actions.js";

const STATES = new Set(["ok", "warn", "error"]);

// Whether a chip opens a card: it has text or a button.
export function pluginChipOpens(chip) {
  return !!chip && (!!String(chip.body_html ?? "").trim() || cardActions(chip).length > 0);
}

// A chip as the strip draws it (chipsTemplate's shape, keyed by its "chip:<bundle>/<name>"): its label, " · 3m"
// after it when it has a time, its look (an unknown one is plain), its dot, and whether it opens.
export function pluginChipModel(chip, now = Date.now()) {
  const age = chip.at ? ageText(chip.at, now) : "";
  const label = age ? `${chip.label} · ${age}` : String(chip.label ?? "");
  return { name: chip.key, label, state: STATES.has(chip.state) ? chip.state : "ok", dot: chip.dot === true,
           title: chip.title || label, opens: pluginChipOpens(chip) };
}

// The card a tap opens: the chip's name, its bundle (and how long ago its time was), × ; its text; its buttons (a
// command one carries its line, data-act "plugin-command"; a url one is a link to a new tab, its host as the
// tooltip), and a line naming each host the links open, so a label can't hide where it leads.
export function pluginPopoverTemplate(chip, now = Date.now()) {
  const age = chip.at ? ageText(chip.at, now) : "";
  const kind = age ? `${chip.bundle} · ${age === "now" ? "just now" : `${age} ago`}` : chip.bundle;
  const hosts = [];
  const button = (action) => {
    if (action.command) {
      return html`<button type="button" class=${action.primary ? "ctx-plugin-btn primary" : "ctx-plugin-btn"}
        data-act="plugin-command" data-command=${action.command} title=${action.command}>${action.label || action.command}</button>`;
    }
    const url = cardActionUrl(action);
    const host = new URL(url).host;
    if (!hosts.includes(host)) hosts.push(host);
    return html`<a class="ctx-plugin-btn" href=${url} target="_blank" rel="noopener noreferrer" title=${host}>${action.label}</a>`;
  };
  const actions = cardActions(chip);
  const body = String(chip.body_html ?? "").trim();
  return html`<div class="ctx-pop-head"><strong>${chip.name}</strong><span class="ctx-pop-kind">${kind}</span
    ><button type="button" class="ctx-pop-close" data-act="close" aria-label="Close">×</button></div
    >${body ? html`<div class="ctx-plugin-body">${unsafeHTML(chip.body_html)}</div>` : nothing
    }${actions.length ? html`<div class="ctx-plugin-actions">${actions.map(button)}</div>` : nothing
    }${hosts.length ? html`<div class="ctx-plugin-opens">opens ${hosts.join(", ")}</div>` : nothing}`;
}
