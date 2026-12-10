// The bundles' declared panels on chi web's bars (plugin_panel.js): a session_bar panel is a chip (a text panel's opens
// its own popover, a view panel's the view panel: view_panel.test.js) and a ⋯ row, a participant_bar one is the
// participant bar's words; with none declared (the participants bundle not installed), no chip, no ⋯ row, no words.
import { htmlOf } from "./dom_shim.js";
import test from "node:test";
import assert from "node:assert/strict";
import { render } from "../../../lib/samagotchi/web/public/vendor/lit-html.js";
import {
  BAR_WORDS_MAX, blockTemplate, createPanelChips, panelChipsTemplate, panelPopoverTemplate, panelTarget, participantBarWords,
  sessionBarPanels,
} from "../../../lib/samagotchi/web/public/plugin_panel.js";
import { moreRows, moreSheetTemplate } from "../../../lib/samagotchi/web/public/more_sheet.js";
import { infoBarHtml } from "../../../lib/samagotchi/web/public/info_bar.js";
import { createContextChips } from "../../../lib/samagotchi/web/public/context_chips.js";

const markupOf = (template) => {
  const frag = document.createDocumentFragment();
  render(template, frag);
  return htmlOf(frag);
};
const elOf = (template) => {
  const el = document.createElement("div");
  render(template, el);
  return el;
};

// Web::PluginPanelRows' rows.
const SHARE = { key: "panel:participants/share", bundle: "participants", name: "share", slot: "session_bar",
                label: "2 participants", title: "Participants", view: "/participants", version: "0.3.0",
                tip: "Participants: Alex, Sam (here now: Alex). Open the list.", dot: null, dot_until: null, state: "ok", rev: 3 };
const NOTES = { key: "panel:review/notes", bundle: "review", name: "notes", slot: "session_bar", label: "review rules",
                title: "Review rules", blocks: [{ type: "text", html: "<p>Ask <strong>first</strong>.</p>" }] };
const RULES = { key: "panel:participants/rules", bundle: "participants", name: "rules", slot: "participant_bar",
                label: null, title: null, blocks: [{ type: "text", text: "chi acts under <b>the owner's</b> rules" }] };

test("sessionBarPanels: text and view panels as one kind of chip; other slots drawn nowhere", () => {
  const now = Date.parse("2026-12-08T10:00:00Z");
  assert.deepEqual(sessionBarPanels([SHARE, NOTES, RULES], now), [
    { id: "participants/share", text: "2 participants", title: SHARE.tip, heading: "Participants", bundle: "participants",
      view: "/participants", dot: null, state: null, rev: 3 },
    { id: "review/notes", text: "review rules", title: "Review rules", heading: "Review rules", bundle: "review", view: null, dot: null,
      state: null, rev: 0 },
  ]);
  assert.deepEqual(sessionBarPanels(undefined), []);
  // A view panel with no live worker: the manifest's label, its title the tooltip.
  assert.equal(sessionBarPanels([{ ...SHARE, label: "participants", tip: null }])[0].title, "Participants");
  // The bundle's state: warn and error only.
  assert.equal(sessionBarPanels([{ ...SHARE, state: "warn" }])[0].state, "warn");
  assert.equal(sessionBarPanels([{ ...SHARE, state: "bogus" }])[0].state, null);
});

test("a view panel's dot: on until its dot_until, off after; a plain dot as said; none without", () => {
  const at = (row, iso) => sessionBarPanels([{ ...SHARE, ...row }], Date.parse(iso))[0].dot;
  assert.equal(at({ dot_until: "2026-12-08T10:02:00Z" }, "2026-12-08T10:01:00Z"), "on");
  assert.equal(at({ dot_until: "2026-12-08T10:02:00Z" }, "2026-12-08T10:03:00Z"), "off");
  assert.equal(at({ dot: "off" }, "2026-12-08T10:00:00Z"), "off");
  assert.equal(at({ dot: "on" }, "2026-12-08T10:00:00Z"), "on");
  assert.equal(at({}, "2026-12-08T10:00:00Z"), null);
});

test("the chips: one look for every panel, a view panel's marked data-view, its dot and state drawn", () => {
  const now = Date.parse("2026-12-08T10:00:00Z");
  const chips = sessionBarPanels([{ ...SHARE, dot_until: "2026-12-08T10:02:00Z" }, NOTES], now);
  const bar = elOf(panelChipsTemplate(chips));
  const [view, text] = bar.querySelectorAll(".panel-chips > button.model.panel-chip");
  assert.equal(view.dataset.view, "/participants");
  assert.equal(view.dataset.panel, "participants/share");
  assert.ok(view.classList.contains("present"));
  assert.ok(view.querySelector(".pc-dot"));
  assert.equal(view.textContent, "2 participants");
  assert.equal(view.title, SHARE.tip);
  assert.equal(text.textContent, "review rules");
  assert.equal(text.title, "Review rules");
  assert.ok(!("view" in text.dataset));
  assert.ok(text.querySelector(".pc-dot") === null);
  assert.equal(text.getAttribute("aria-haspopup"), "dialog");
  // Off: the grey dot, no "present"; a warn state: its class.
  const off = elOf(panelChipsTemplate(sessionBarPanels([{ ...SHARE, dot: "off", state: "warn" }]))).querySelector(".panel-chip");
  assert.ok(off.querySelector(".pc-dot"));
  assert.ok(!off.classList.contains("present"));
  assert.ok(off.classList.contains("warn"));
  assert.equal(markupOf(panelChipsTemplate([])), "");
});

test("a text panel's popover: the title and its blocks", () => {
  const pop = elOf(panelPopoverTemplate(NOTES));
  assert.equal(pop.querySelector(".ctx-pop-head strong").textContent, "Review rules");
  assert.equal(pop.querySelector(".ctx-pop-kind").textContent, "review");
  assert.equal(pop.querySelector(".ctx-plugin-body strong").textContent, "first");
  assert.equal(elOf(panelPopoverTemplate({ ...NOTES, title: null })).querySelector("strong").textContent, "review rules");
});

test("an unknown block is one muted line, never a blank or a throw; a plain text block stays text", () => {
  const unknown = elOf(blockTemplate({ type: "form" }));
  assert.equal(unknown.querySelector(".ctx-pop-meta").textContent, "A form block this chi web doesn't draw.");
  assert.match(elOf(blockTemplate(null)).textContent, /block this chi web doesn't draw/);
  const plain = elOf(blockTemplate({ type: "text", text: "<b>x</b>" }));
  assert.ok(plain.querySelector("b") === null);
  assert.equal(plain.textContent, "<b>x</b>");
});

test("a participant's bar words: participant_bar text only, plain, at most two", () => {
  assert.deepEqual(participantBarWords([SHARE, NOTES, RULES]), ["chi acts under <b>the owner's</b> rules"]);
  const many = [RULES, { ...RULES, key: "k2" }, { ...RULES, key: "k3" }];
  assert.equal(participantBarWords(many).length, BAR_WORDS_MAX);
  assert.deepEqual(participantBarWords(undefined), []);
  assert.deepEqual(participantBarWords([{ ...RULES, blocks: [{ type: "form" }] }]), []);
});

test("the info bar: the panels' chips in the relations group; ⋯ a row each that clicks its chip", () => {
  const panels = sessionBarPanels([SHARE, NOTES]);
  const bar = { id: "s1", status: "idle", model: { text: "m", title: "m" }, ctx: { text: "ctx 1%", tip: "" }, chain: {},
                panels, dir: "/p", memories: [] };
  const el = elOf(infoBarHtml(bar));
  const relations = el.querySelector(".bar-group.relations");
  assert.deepEqual([...relations.querySelectorAll(".panel-chip")].map((c) => c.dataset.panel), ["participants/share", "review/notes"]);
  const rows = moreRows(bar).filter((row) => row.key === "panels");
  assert.deepEqual(rows, [
    { key: "panels", label: "Participants", value: "2 participants", go: "panel=participants/share", attention: null },
    // Its label repeats its title: no words (more_sheet.js panelRow).
    { key: "panels", label: "Review rules", value: "", go: "panel=review/notes", attention: null },
  ]);
  const sheet = elOf(moreSheetTemplate({ bar, hash: (id) => `#/s/${id}`,
                                         buttons: { continue: { shown: false }, archive: { shown: false }, stop: { shown: false }, delete: { shown: false } } }));
  assert.deepEqual([...sheet.querySelectorAll('[data-row="panels"]')].map((r) => r.dataset.act),
                   ["go:panel=participants/share", "go:panel=review/notes"]);
  assert.equal(panelTarget("panel=review/notes"), '#infoText .panel-chip[data-panel="review/notes"]');
  assert.equal(panelTarget("participants"), null);
});

// The owner's screen without the participants bundle: …/context's panels [] (spec/web/participants_not_installed_spec.rb):
// no chip, no ⋯ row, no relations group for it.
test("without the participants bundle: no Participants chip in the bar, no Participants row in ⋯", () => {
  const chips = createPanelChips({ el: document.createElement("div"), session: () => "s1" });
  chips.read({ panels: [] });
  const bar = { id: "s1", status: "idle", model: { text: "m", title: "m" }, ctx: { text: "ctx 1%", tip: "" }, chain: {},
                dir: "/p", memories: [], ...chips.bar() };
  const el = elOf(infoBarHtml(bar));
  assert.ok(el.querySelector(".panel-chip") === null);
  assert.ok(el.querySelector(".bar-group.relations") === null);
  assert.deepEqual(moreRows(bar).filter((row) => row.key === "panels"), []);
  chips.close();
  document.getElementById("panelPopover")?.remove();
  document.getElementById("viewPanelPopover")?.remove();
});

test("createPanelChips: a context read's panels redraw the bar once per change; a text chip opens its popover; a panel gone closes it", () => {
  const el = document.createElement("div");
  document.body.appendChild(el);
  let changes = 0;
  const chips = createPanelChips({ el, session: () => "s1", onChange: () => { changes += 1; } });
  assert.deepEqual(chips.bar(), { panels: [] }, "…/context not read yet: no chip");
  chips.read({ panels: [SHARE, NOTES] });
  chips.read({ panels: [SHARE, NOTES] });
  assert.equal(changes, 1);
  render(panelChipsTemplate(chips.bar().panels), el);
  el.querySelector(".panel-chip:not([data-view])").click();
  const pop = document.getElementById("panelPopover");
  assert.equal(pop.hidden, false);
  assert.equal(pop.getAttribute("aria-label"), "Review rules");
  assert.equal(pop.querySelector(".ctx-pop-head strong").textContent, "Review rules");
  chips.read({ panels: [SHARE] });
  assert.equal(pop.hidden, true, "its panel gone (an uninstall): closed");
  chips.read({});
  assert.deepEqual(chips.bar().panels, [], "uninstalled: the chip goes");
  assert.equal(changes, 3);
  chips.close();
  el.remove();
  pop.remove();
  document.getElementById("viewPanelPopover")?.remove();
});

test("a session switch closes an open panel, text or view, even when the new session's panels are the same rows", async () => {
  const tick = () => new Promise((resolve) => setTimeout(resolve, 0));
  const el = document.createElement("div");
  const ctxEl = document.createElement("div");
  document.body.append(el, ctxEl);
  let sid = "s1";
  const asks = [];
  const win = { innerWidth: 1000, innerHeight: 800, addEventListener() {}, setInterval() {}, confirm: () => true };
  const chips = createPanelChips({ el, session: () => sid, onChange: () => render(panelChipsTemplate(chips.bar().panels), el),
                                   ask: async (id, line) => { asks.push([id, line]); return { status: "ok", reply: { title: "Participants", body: "Nobody yet.", rows: [], actions: [{ label: "Invite", command: "/share" }] } }; } });
  const ctx = createContextChips({ el: ctxEl, win, onRead: (data) => chips.read(data),
                                   api: { list: async () => ({ sources: [], panels: [SHARE, NOTES] }), show: async () => ({}), detach: async () => {} } });
  const textPop = document.getElementById("panelPopover");
  const viewPop = [...document.querySelectorAll("#viewPanelPopover")].at(-1);
  try {
    for (const [selector, pop] of [[".panel-chip:not([data-view])", textPop], [".panel-chip[data-view]", viewPop]]) {
      sid = "s1";
      await ctx.load("s1");
      el.querySelector(selector).click();
      await tick();
      assert.equal(pop.hidden, false, `${selector}: open on s1`);
      sid = "s2";
      const loading = ctx.load("s2");
      assert.equal(pop.hidden, true, `${selector}: closed as the switch starts, before s2's read comes`);
      await loading;
      assert.equal(pop.hidden, true, `${selector}: s2's same rows don't bring it back`);
      assert.ok(pop.querySelector("button[data-act]:not([data-act=close])") === null, `${selector}: no button left to act on s2`);
    }
    assert.deepEqual(asks, [["s1", "/participants"]], "the view panel asked only for s1");
  } finally {
    chips.close();
    el.remove();
    ctxEl.remove();
    textPop?.remove();
    viewPop?.remove();
    document.getElementById("contextPopover")?.remove();
  }
});
