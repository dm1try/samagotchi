// The bundles' declared panels on chi web's bars (plugin_panel.js): the who-block panel lends core's Participants chip
// and frames its panel, a text-only one is a chip and popover of its own (and a ⋯ row), a participant_bar one is the
// participant bar's words; with none declared (the participants bundle not installed), no chip, no ⋯ row, no words.
import { htmlOf } from "./dom_shim.js";
import test from "node:test";
import assert from "node:assert/strict";
import { render } from "../../../lib/samagotchi/web/public/vendor/lit-html.js";
import {
  BAR_WORDS_MAX, blockTemplate, createPanelChips, panelChipsTemplate, panelPopoverTemplate, panelTarget, participantBarWords,
  participantsChipFor, sessionBarPanels, whoFrame,
} from "../../../lib/samagotchi/web/public/plugin_panel.js";
import { chipModel } from "../../../lib/samagotchi/web/public/participants_panel.js";
import { replyFromGrants } from "../../../lib/samagotchi/web/public/participants_reply.js";
import { replyTemplate } from "../../../lib/samagotchi/web/public/reply_drawer.js";
import { moreRows, moreSheetTemplate } from "../../../lib/samagotchi/web/public/more_sheet.js";
import { infoBarHtml } from "../../../lib/samagotchi/web/public/info_bar.js";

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
const SHARE = { key: "panel:participants/share", bundle: "participants", name: "share", slot: "session_bar", label: null,
                title: "People here", blocks: [{ type: "text", html: "<p>Before.</p>" }, { type: "participants" }, { type: "text", html: "<p>After.</p>" }] };
const NOTES = { key: "panel:review/notes", bundle: "review", name: "notes", slot: "session_bar", label: "review rules",
                title: "Review rules", blocks: [{ type: "text", html: "<p>Ask <strong>first</strong>.</p>" }] };
const RULES = { key: "panel:participants/rules", bundle: "participants", name: "rules", slot: "participant_bar",
                label: null, title: null, blocks: [{ type: "text", text: "chi acts under <b>the owner's</b> rules" }] };
const CHIP = chipModel([], Date.now());

test("the who-block panel lends core's Participants chip; none with no who-block panel declared; none without the list", () => {
  assert.equal(participantsChipFor([SHARE, NOTES], CHIP), CHIP);
  assert.equal(participantsChipFor([], CHIP), null, "no who-block panel (the participants bundle not installed): no chip");
  assert.equal(participantsChipFor([NOTES], CHIP), null, "a text-only panel lends no chip");
  assert.equal(participantsChipFor(undefined, CHIP), null, "…/context not read yet: no chip");
  assert.equal(participantsChipFor([SHARE], null), null, "the list not read (or no participants_admin): no chip");
  const { who, texts } = sessionBarPanels([SHARE, NOTES, RULES]);
  assert.equal(who, SHARE);
  assert.deepEqual(texts, [{ id: "review/notes", text: "review rules", title: "Review rules", bundle: "review" }]);
});

test("a text-only panel's chip is its label (its title in the tooltip), in the Participants chip's look; its popover the title and its blocks", () => {
  const chips = sessionBarPanels([NOTES]).texts;
  const bar = elOf(panelChipsTemplate(chips));
  const chip = bar.querySelector(".panel-chips > button.model.panel-chip");
  assert.equal(chip.textContent, "review rules");
  assert.equal(chip.title, "Review rules");
  assert.equal(chip.dataset.panel, "review/notes");
  assert.equal(chip.getAttribute("aria-haspopup"), "dialog");
  assert.equal(markupOf(panelChipsTemplate([])), "");
  const pop = elOf(panelPopoverTemplate(NOTES));
  assert.equal(pop.querySelector(".ctx-pop-head strong").textContent, "Review rules");
  assert.equal(pop.querySelector(".ctx-pop-kind").textContent, "review");
  assert.equal(pop.querySelector(".ctx-plugin-body strong").textContent, "first");
  // A label alone names the popover too.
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

test("the who-block panel frames core's panel: its title the head's word, its text blocks before and after, in order", () => {
  assert.equal(whoFrame([NOTES]), null);
  const frame = whoFrame([SHARE]);
  assert.equal(frame.title, "People here");
  const el = elOf(replyTemplate(replyFromGrants([]), frame));
  assert.equal(el.querySelector(".ctx-pop-head strong").textContent, "People here");
  const texts = [...el.children].map((child) => child.textContent.trim()).filter((t) => t === "Before." || t === "After.");
  assert.deepEqual(texts, ["Before.", "After."]);
  assert.ok(el.querySelector(".pp-invite"), "core's Invite stays");
  // No frame: today's head word.
  assert.equal(elOf(replyTemplate(replyFromGrants([]))).querySelector(".ctx-pop-head strong").textContent, "Participants");
});

test("a participant's bar words: participant_bar text only, plain, at most two", () => {
  assert.deepEqual(participantBarWords([SHARE, NOTES, RULES]), ["chi acts under <b>the owner's</b> rules"]);
  const many = [RULES, { ...RULES, key: "k2" }, { ...RULES, key: "k3" }];
  assert.equal(participantBarWords(many).length, BAR_WORDS_MAX);
  assert.deepEqual(participantBarWords(undefined), []);
  assert.deepEqual(participantBarWords([{ ...RULES, blocks: [{ type: "form" }] }]), []);
});

test("the info bar: the text panel's chips after the Participants chip in the relations group; ⋯ a row each that clicks its chip", () => {
  const panels = sessionBarPanels([SHARE, NOTES]).texts;
  const bar = { id: "s1", status: "idle", model: { text: "m", title: "m" }, ctx: { text: "ctx 1%", tip: "" }, chain: {},
                participants: CHIP, panels, dir: "/p", memories: [] };
  const el = elOf(infoBarHtml(bar));
  const relations = el.querySelector(".bar-group.relations");
  assert.deepEqual([...relations.children].map((c) => c.className.split(" ").find((n) => n.endsWith("-chip") || n === "panel-chips")),
                   ["participants-chip", "panel-chips"]);
  // Only a text panel: the relations group shows for it alone.
  assert.ok(elOf(infoBarHtml({ ...bar, participants: null })).querySelector(".bar-group.relations .panel-chip"));
  const rows = moreRows(bar).filter((row) => row.key === "panels");
  assert.deepEqual(rows, [{ key: "panels", label: "Review rules", value: "review rules", go: "panel=review/notes" }]);
  const sheet = elOf(moreSheetTemplate({ bar: { ...bar, panels: [...panels, { ...panels[0], id: "review/two", title: "Two" }] },
                                         buttons: { continue: { shown: false }, archive: { shown: false }, stop: { shown: false }, delete: { shown: false } },
                                         hash: (id) => `#/s/${id}` }));
  assert.deepEqual([...sheet.querySelectorAll('[data-row="panels"]')].map((r) => r.dataset.act), ["go:panel=review/notes", "go:panel=review/two"]);
  assert.equal(panelTarget("panel=review/notes"), '#infoText .panel-chip[data-panel="review/notes"]');
  assert.equal(panelTarget("participants"), null);
});

// The owner's screen without the participants bundle: …/context's panels [] (spec/web/participants_not_installed_spec.rb),
// the participants list read all the same (participants_admin): no chip, no ⋯ row, no relations group for it.
test("without the participants bundle: no Participants chip in the bar, no Participants row in ⋯", () => {
  const chips = createPanelChips({ el: document.createElement("div"), session: () => "s1" });
  chips.read({ panels: [] });
  const bar = { id: "s1", status: "idle", model: { text: "m", title: "m" }, ctx: { text: "ctx 1%", tip: "" }, chain: {},
                dir: "/p", memories: [], ...chips.bar(CHIP) };
  assert.equal(bar.participants, null);
  const el = elOf(infoBarHtml(bar));
  assert.ok(el.querySelector(".participants-chip") === null);
  assert.ok(el.querySelector(".bar-group.relations") === null);
  assert.deepEqual(moreRows(bar).filter((row) => row.key === "participants"), []);
  chips.close();
  document.getElementById("panelPopover")?.remove();
});

test("createPanelChips: a context read's panels redraw the bar once per change; a chip opens its popover; a panel gone closes it", () => {
  const el = document.createElement("div");
  document.body.appendChild(el);
  let changes = 0;
  const chips = createPanelChips({ el, session: () => "s1", onChange: () => { changes += 1; } });
  assert.deepEqual(chips.bar(CHIP), { participants: null, panels: [] }, "…/context not read yet: no chip");
  chips.read({ panels: [SHARE, NOTES] });
  assert.equal(chips.bar(CHIP).participants, CHIP);
  chips.read({ panels: [SHARE, NOTES] });
  assert.equal(changes, 1);
  assert.equal(chips.whoFrame().title, "People here");
  const { panels } = chips.bar(CHIP);
  render(panelChipsTemplate(panels), el);
  el.querySelector(".panel-chip").click();
  const pop = document.getElementById("panelPopover");
  assert.equal(pop.hidden, false);
  assert.equal(pop.getAttribute("aria-label"), "Review rules");
  assert.equal(pop.querySelector(".ctx-pop-head strong").textContent, "Review rules");
  chips.read({ panels: [SHARE] });
  assert.equal(pop.hidden, true, "its panel gone (an uninstall): closed");
  chips.read({});
  assert.equal(chips.whoFrame(), null);
  assert.equal(chips.bar(CHIP).participants, null, "uninstalled: the chip goes");
  assert.equal(changes, 3);
  chips.close();
  el.remove();
  pop.remove();
});
