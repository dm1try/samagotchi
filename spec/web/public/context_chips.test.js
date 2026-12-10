import { htmlOf } from "./dom_shim.js";
import test from "node:test";
import assert from "node:assert/strict";
import {
  ageText, chipModel, chipsTemplate, createContextChips, hintUrl, popoverTemplate,
} from "../../../lib/samagotchi/web/public/context_chips.js";
import { createPeers } from "../../../lib/samagotchi/web/public/peer_data.js";
import { render } from "../../../lib/samagotchi/web/public/vendor/lit-html.js";

// A template drawn into a fresh element, and its markup (lit's marker
// comments dropped).
const drawn = (template) => {
  const div = document.createElement("div");
  render(template, div);
  return div;
};
const markupOf = (template) => htmlOf(drawn(template));
// The same node (assert.equal's message would inspect a whole DOM node).
const same = (actual, expected, what) => assert.ok(actual === expected, `${what}: not the same node`);

const NOW = Date.parse("2026-10-05T12:00:00Z");
const ago = (s) => new Date(NOW - s * 1000).toISOString();
const row = (over = {}) => ({ name: "pr-1", scope: "session", kind: "cmd", every_seconds: 300, why: "the PR",
  hint: "https://github.com/x/y/pull/1", summary: "2 new comments", error: null, fetched_at: ago(180),
  has_text: true, unread: false, muted: false, ...over });

test("ageText: now, minutes, hours, days; blank for none", () => {
  assert.equal(ageText(ago(20), NOW), "now");
  assert.equal(ageText(ago(180), NOW), "3m");
  assert.equal(ageText(ago(7300), NOW), "2h");
  assert.equal(ageText(ago(3 * 86400), NOW), "3d");
  assert.equal(ageText(null, NOW), "");
});

test("hintUrl: only http(s) links", () => {
  assert.equal(hintUrl(" https://x/1 "), "https://x/1");
  assert.equal(hintUrl("javascript:alert(1)"), null);
  assert.equal(hintUrl("branch main"), null);
});

test("chipModel: name · age, the state by error, text and unread; muted ones left out", () => {
  const chips = chipModel([row({ unread: true }), row({ name: "ci", error: "exit 1" }), row({ name: "n", has_text: false, fetched_at: null }),
                           row({ name: "q", muted: true }), row({ name: "ok" })], NOW);
  assert.deepEqual(chips.map((c) => [c.label, c.state]), [["pr-1 · 3m", "unread"], ["ci · 3m", "error"], ["n", "empty"], ["ok · 3m", "ok"]]);
  assert.equal(chips[0].title, "2 new comments · changed; the agent hasn't read it yet");
  assert.equal(chips[1].title, "2 new comments · last refresh failed: exit 1");
});

test("chipsTemplate: a dot only for an unread change, names as text", () => {
  const el = drawn(chipsTemplate(chipModel([row({ unread: true }), row({ name: "<x>" })], NOW)));
  const chips = [...el.querySelectorAll(".ctx-chip")];
  assert.deepEqual(chips.map((c) => [c.className, c.dataset.name, c.textContent]),
                   [["ctx-chip unread", "pr-1", "pr-1 · 3m"], ["ctx-chip ok", "<x>", "<x> · 3m"]]);
  assert.equal(chips[0].firstElementChild.className, "ctx-dot");
  assert.equal(el.querySelectorAll(".ctx-dot").length, 1);
  assert.equal(chips[0].getAttribute("aria-haspopup"), "dialog");
  assert.equal(chips[0].title, "2 new comments · changed; the agent hasn't read it yet");
  assert.match(markupOf(chipsTemplate(chipModel([row()], NOW), { open: "pr-1" })), /class="ctx-chip ok open"/);
});

test("popoverTemplate: why, a link for a URL hint, summary, age, error; detach or mute by scope", () => {
  const el = drawn(popoverTemplate(row({ unread: true, error: "exit 1: boom" }), { now: NOW }));
  const text = (sel) => el.querySelector(sel)?.textContent;
  assert.equal(text("strong"), "pr-1");
  assert.equal(text(".ctx-pop-kind"), "session · runs every 300s");
  const link = el.querySelector("a.ctx-pop-hint");
  assert.deepEqual([link.getAttribute("href"), link.target, link.rel, link.textContent],
                   ["https://github.com/x/y/pull/1", "_blank", "noopener noreferrer", "https://github.com/x/y/pull/1"]);
  assert.equal(text(".ctx-pop-why"), "the PR");
  assert.equal(text(".ctx-pop-summary"), "2 new comments");
  assert.equal(text(".ctx-pop-meta"), "fetched 3m ago · the agent hasn't read this change");
  assert.equal(text(".ctx-pop-error"), "last refresh failed: exit 1: boom");
  assert.equal(text('[data-act="view"]'), "view text");
  assert.equal(el.querySelector(".ctx-pop-text").hidden, true);
  assert.equal(text('[data-act="detach"]'), "detach");
  const project = drawn(popoverTemplate(row({ scope: "project", kind: "push", hint: "not a url", has_text: false, fetched_at: null }), { now: NOW }));
  assert.equal(project.querySelector(".ctx-pop-kind").textContent, "project · pushed");
  assert.equal(project.querySelector("div.ctx-pop-hint").textContent, "not a url");
  assert.equal(project.querySelector('[data-act="detach"]').textContent, "mute here");
  assert.ok(project.querySelector('[data-act="view"]') === null);
  // The text read: shown, and no view button.
  const read = drawn(popoverTemplate(row(), { text: "the diff", now: NOW }));
  assert.equal(read.querySelector(".ctx-pop-text").hidden, false);
  assert.equal(read.querySelector(".ctx-pop-text").textContent, "the diff");
  assert.ok(read.querySelector('[data-act="view"]') === null);
});

// The web attaches nothing itself: no "+ URL" chip, whatever the server
// says it could attach (can_add_url), and no chips row without a source.
test("no + URL chip: the row shows the sources only, and is hidden without one even when a provider could attach", async () => {
  const c = chipsControl({ list: async () => ({ sources: [], can_add_url: true }) });
  await c.ctl.load("s1");
  assert.equal(c.el.hidden, true);
  assert.equal(c.el.querySelectorAll(".ctx-chip").length, 0);
  c.done();
  const d = chipsControl({ list: async () => ({ sources: [row()], can_add_url: true }) });
  await d.ctl.load("s1");
  assert.equal(d.el.hidden, false);
  assert.deepEqual([...d.el.querySelectorAll(".ctx-chip")].map((chip) => chip.dataset.name), ["pr-1"]);
  d.done();
});

// The chips on the shim's document: +el+ in the body, a stub api and
// window (no timers: the minute's tick is a spec's own call).
function chipsControl({ list, show = async () => ({ text: "the text" }), size = {}, detach = async () => {}, peers = () => null,
                        peerActions = {}, confirm = () => true, message = async () => ({ text: "the message" }),
                        unpair = async () => ({ unpaired: true }) }) {
  const el = document.createElement("div");
  document.body.append(el);
  const toasts = [];
  const win = { innerWidth: 1000, innerHeight: 800, ...size, addEventListener() {}, setInterval() {}, confirm };
  const ctl = createContextChips({ el, api: { list, show, detach, message, unpair }, toast: (t) => toasts.push(t), peers,
                                   peerActions, win });
  const pop = document.getElementById("contextPopover");
  const settle = () => new Promise((resolve) => setTimeout(resolve, 0));
  return { ctl, el, pop, toasts, settle, done: () => { el.remove(); pop.remove(); } };
}

test("a refresh redraws the chips in place: a focused chip keeps its node and focus, the open one stays marked", async () => {
  let sources = [row(), row({ name: "ci" })];
  const c = chipsControl({ list: async () => ({ sources, can_add_url: false }) });
  await c.ctl.load("s1");
  const chip = c.el.querySelector('[data-name="ci"]');
  chip.click();
  chip.focus();
  const meta = c.pop.querySelector(".ctx-pop-meta");
  sources = [row(), row({ name: "ci", unread: true })];
  await c.ctl.refresh();
  same(c.el.querySelector('[data-name="ci"]'), chip, "chip");
  same(document.activeElement, chip, "focus");
  assert.equal(chip.className, "ctx-chip unread open");
  // The open popover follows its row in the same nodes.
  same(c.pop.querySelector(".ctx-pop-meta"), meta, "meta line");
  assert.match(meta.textContent, /the agent hasn't read this change/);
  // A chip that went closes its popover.
  sources = [row()];
  await c.ctl.refresh();
  assert.equal(c.pop.hidden, true);
  assert.ok(c.el.querySelector(".open") === null);
  c.done();
});

test("view text shows the row's text in the popover; a refresh keeps it", async () => {
  const c = chipsControl({ list: async () => ({ sources: [row()] }) });
  await c.ctl.load("s1");
  c.el.querySelector('[data-name="pr-1"]').click();
  c.pop.querySelector('[data-act="view"]').click();
  await c.settle();
  const pre = c.pop.querySelector(".ctx-pop-text");
  assert.equal(pre.hidden, false);
  assert.equal(pre.textContent, "the text");
  assert.ok(c.pop.querySelector('[data-act="view"]') === null);
  await c.ctl.refresh();
  same(c.pop.querySelector(".ctx-pop-text"), pre, "text");
  assert.equal(pre.textContent, "the text");
  // Reopened, it starts without the text.
  c.ctl.close();
  c.el.querySelector('[data-name="pr-1"]').click();
  assert.equal(c.pop.querySelector(".ctx-pop-text").hidden, true);
  assert.ok(c.pop.querySelector('[data-act="view"]'));
  c.done();
});

test("showMessage: a mailbox note's 'Read the full answer' opens its peer chip's popover on that message's text, after the click", async () => {
  const reads = [];
  const p = stubPeers([], [msg(3), msg(2)]);
  const c = chipsControl({ list: async () => ({ sources: [row(), row({ name: "claude-outbox", kind: "push" })] }), peers: () => p.model,
                           message: async (_id, name, serial) => { reads.push([name, serial]); return { text: `message ${serial}` }; } });
  await c.ctl.load("s1");
  c.ctl.showMessage("claude", "2");
  // Not in the asking click's task: the document's outside-click close would take it.
  assert.equal(c.pop.hidden, true);
  await c.settle();
  await c.settle();
  assert.equal(c.pop.hidden, false);
  assert.equal(c.el.querySelector(".ctx-chip.open").dataset.name, "peer:claude");
  assert.deepEqual(reads, [["claude", "2"]]);
  assert.equal(c.pop.querySelector(".ctx-pop-text").textContent, "message 2");
  // A source named like an older bundle's outbox is an ordinary chip: an older answer's text opens it.
  c.ctl.close();
  c.ctl.showText("claude-outbox");
  await c.settle();
  await c.settle();
  assert.equal(c.el.querySelector(".ctx-chip.open").dataset.name, "claude-outbox");
  c.ctl.close();
  // An ordinary source's text opens its own chip.
  c.ctl.close();
  c.ctl.showText("pr-1");
  await c.settle();
  await c.settle();
  assert.equal(c.el.querySelector(".ctx-chip.open").dataset.name, "pr-1");
  // A source the session doesn't have: nothing opens.
  c.ctl.close();
  c.ctl.showText("codex-outbox");
  await c.settle();
  assert.equal(c.pop.hidden, true);
  c.done();
});

test("a source inserted before the focused chip: the focus stays on the same source's chip", async () => {
  let sources = [row({ name: "b" })];
  const c = chipsControl({ list: async () => ({ sources, can_add_url: true }) });
  await c.ctl.load("s1");
  c.el.querySelector('[data-name="b"]').focus();
  sources = [row({ name: "a" }), row({ name: "b" })];
  await c.ctl.refresh();
  assert.equal(document.activeElement?.dataset?.name, "b");
  // Its source gone: no other chip takes the focus.
  sources = [row({ name: "a" })];
  await c.ctl.refresh();
  assert.notEqual(document.activeElement?.dataset?.name, "a");
  c.done();
});

test("the context popover and a session-bar chip's popover close each other", async () => {
  const { createChipPopover } = await import("../../../lib/samagotchi/web/public/chip_popover.js");
  const c = chipsControl({ list: async () => ({ sources: [row()], can_add_url: true }) });
  await c.ctl.load("s1");
  const bar = document.createElement("div");
  bar.innerHTML = '<button class="level-chip">thinking</button>';
  document.body.append(bar);
  const level = createChipPopover({
    id: "levelPop", className: "ctx-popover", width: 300, el: bar, anchor: ".level-chip",
    summary: () => ({}), win: { innerWidth: 1000, innerHeight: 800 }, show: () => {}, onSubmit: () => {},
  });
  c.el.querySelector('[data-name="pr-1"]').click();
  assert.equal(c.pop.hidden, false);
  bar.querySelector(".level-chip").click();
  assert.equal(level.isOpen(), true);
  assert.equal(c.pop.hidden, true);
  c.el.querySelector('[data-name="pr-1"]').click();
  assert.equal(c.pop.hidden, false);
  assert.equal(level.isOpen(), false);
  bar.remove();
  level.pop.remove();
  c.done();
});

// The popover is placed as the session bar's chips place theirs
// (chip_popover.js popoverPlace): a chip near the window's top opens it
// below, and one with little room either side caps its height (it scrolls)
// instead of running past the window's edge. The text "view text" shows
// places it again.
test("the popover flips below a chip near the top and caps its height to the room", async () => {
  let height = 300;
  const c = chipsControl({ list: async () => ({ sources: [row()], can_add_url: false }), show: async () => ({ text: "long" }),
                           size: { innerWidth: 390, innerHeight: 700 } });
  Object.defineProperty(c.pop, "offsetHeight", { configurable: true, get: () => height });
  await c.ctl.load("s1");
  const chip = c.el.querySelector('[data-name="pr-1"]');
  chip.getBoundingClientRect = () => ({ left: 40, top: 100, bottom: 124, right: 120, width: 80, height: 24 });
  chip.click();
  assert.equal(c.pop.style.top, "132px");
  assert.equal(c.pop.style.bottom, "");
  assert.equal(c.pop.style.left, "16px");
  assert.equal(c.pop.style.width, "358px");
  assert.equal(c.pop.style.maxHeight, "");
  height = 900;
  c.pop.querySelector('[data-act="view"]').click();
  await c.settle();
  assert.equal(c.pop.querySelector(".ctx-pop-text").textContent, "long");
  assert.equal(c.pop.style.top, "132px");
  assert.equal(c.pop.style.maxHeight, "552px");
  c.ctl.close();
  // Low on the window: above it, capped to the room above.
  chip.getBoundingClientRect = () => ({ left: 40, top: 600, bottom: 624, right: 120, width: 80, height: 24 });
  chip.click();
  assert.equal(c.pop.style.top, "");
  assert.equal(c.pop.style.bottom, "108px");
  assert.equal(c.pop.style.maxHeight, "576px");
  c.done();
});

test("a failed view text or detach says what failed and why in a toast", async () => {
  const c = chipsControl({ list: async () => ({ sources: [row()], can_add_url: false }),
                           show: async () => { throw new Error("no source pr-1"); } });
  await c.ctl.load("s1");
  c.el.querySelector('[data-name="pr-1"]').click();
  c.pop.querySelector('[data-act="view"]').click();
  await c.settle();
  assert.deepEqual(c.toasts, ["Can't read pr-1: no source pr-1"]);
  c.done();
});

test("the popover behaves as every popover: a modal dialog named for its chip, the chip's aria-expanded, Tab goes in, Esc and × give the chip its focus back", async () => {
  const c = chipsControl({ list: async () => ({ sources: [row(), row({ name: "ci" })], can_add_url: true }) });
  await c.ctl.load("s1");
  const tab = () => {
    const e = new window.KeyboardEvent("keydown", { key: "Tab", bubbles: true, cancelable: true });
    document.activeElement.dispatchEvent(e);
    return e.defaultPrevented;
  };
  const chip = c.el.querySelector('[data-name="ci"]');
  assert.equal(chip.getAttribute("aria-expanded"), "false");
  chip.focus();
  chip.click();
  assert.deepEqual([c.pop.getAttribute("role"), c.pop.getAttribute("aria-modal"), c.pop.getAttribute("aria-label")], ["dialog", "true", "ci"]);
  assert.equal(chip.getAttribute("aria-expanded"), "true");
  assert.equal(tab(), true); // from the chip into the popover
  assert.ok(c.pop.contains(document.activeElement));
  document.dispatchEvent(new window.KeyboardEvent("keydown", { key: "Escape" }));
  assert.equal(c.pop.hidden, true);
  assert.equal(chip.getAttribute("aria-expanded"), "false");
  same(document.activeElement, chip, "focus back");
  // Its ×, with the focus in the popover, gives the focus back to its chip.
  const other = c.el.querySelector('[data-name="pr-1"]');
  other.click();
  assert.equal(other.getAttribute("aria-expanded"), "true");
  assert.equal(c.pop.getAttribute("aria-label"), "pr-1");
  c.pop.querySelector('[data-act="close"]').focus();
  c.pop.querySelector('[data-act="close"]').click();
  same(document.activeElement, other, "focus back to pr-1");
  assert.equal(tab(), false); // closed: the page's own Tab
  c.done();
});

// A paired peer (peer_chip.js): one chip, first, fed by the peers model alone.
const NOW_MS = Date.now();
const msg = (serial, over = {}) => ({ serial, summary: `answer ${serial}`, at: new Date(NOW_MS - 60_000).toISOString(),
  receipt: { state: "read" }, words: "read", ...over });
const peerRow = (exchanges = [], messages = [], over = {}) => ({ name: "claude", label: "Claude",
  paired_at: new Date(NOW_MS - 600_000).toISOString(), address: "/tmp/c.sock", can_send: true, messages, exchanges, ...over });
const stubPeers = (exchanges = [], messages = [], over = {}) => {
  const calls = { refresh: 0 };
  const state = { rows: [peerRow(exchanges, messages, over)] };
  return { calls, state, model: { refresh: async () => { calls.refresh += 1; }, peers: () => state.rows,
                                  peer: (name) => state.rows.find((r) => r.name === name) || null } };
};

test("chips load reuses the conversation's in-flight peers read", async () => {
  let finish;
  const response = new Promise((resolve) => { finish = resolve; });
  let fetches = 0;
  const model = createPeers({ sessionId: () => "s1", hasPeer: () => true, win: { addEventListener() {} },
                              list: () => { fetches += 1; return response; } });
  const conversationRead = model.refresh();
  const c = chipsControl({ list: async () => ({ sources: [row()] }), peers: () => model });

  try {
    await c.ctl.load("s1");
    assert.equal(fetches, 1);
    finish({ peers: [peerRow()] });
    await conversationRead;
    await model.refresh({ reuse: true });
    assert.equal(model.loaded(), true);
    assert.equal(fetches, 1);
  } finally {
    c.done();
  }
});

test("a paired peer draws one chip, before the ordinary ones, which stay as they were (claude-outbox among them)", async () => {
  const p = stubPeers([{ id: "s1", kind: "validate", title: "plan", at: new Date(NOW_MS - 120_000).toISOString(), state: "waiting" }]);
  const c = chipsControl({ list: async () => ({ sources: [row(), row({ name: "claude-outbox", kind: "push" })] }), peers: () => p.model });
  await c.ctl.load("s1");
  const chips = [...c.el.querySelectorAll(".ctx-chip")];
  assert.deepEqual(chips.map((chip) => [chip.dataset.name, chip.className, chip.textContent.split(" · ")[0]]),
                   [["peer:claude", "ctx-chip peer waiting", "Claude"], ["pr-1", "ctx-chip ok", "pr-1"],
                    ["claude-outbox", "ctx-chip ok", "claude-outbox"]]);
  assert.equal(chips[0].textContent, "Claude · waiting 2m");
  // The chips' load reads the peers model; a focus refresh doesn't (its own focus listener does).
  assert.equal(p.calls.refresh, 1);
  await c.ctl.refresh();
  assert.equal(p.calls.refresh, 1);
  c.done();
});

test("an unpaired peer (its messages kept) has no chip", async () => {
  const p = stubPeers([], [msg(1)], { paired_at: null });
  const c = chipsControl({ list: async () => ({ sources: [row()] }), peers: () => p.model });
  await c.ctl.load("s1");
  assert.deepEqual([...c.el.querySelectorAll(".ctx-chip")].map((chip) => chip.dataset.name), ["pr-1"]);
  c.done();
});

test("a peer chip's popover stays open across a refresh and follows the peers model; it opens as a sheet on a phone", async () => {
  const p = stubPeers();
  const c = chipsControl({ list: async () => ({ sources: [] }), peers: () => p.model, size: { innerWidth: 390, innerHeight: 800 } });
  await c.ctl.load("s1");
  c.el.querySelector('[data-name="peer:claude"]').click();
  assert.equal(c.pop.hidden, false);
  assert.equal(c.pop.getAttribute("aria-label"), "Claude");
  assert.deepEqual([c.pop.classList.contains("sheet"), c.pop.classList.contains("peer-pop"), c.pop.style.width], [true, true, "374px"]);
  assert.ok(c.pop.querySelector(".peer-pop-list") === null);
  await c.ctl.refresh();
  assert.equal(c.pop.hidden, false);
  p.state.rows = [peerRow([{ id: "s1", kind: "validate", title: "plan", at: new Date(NOW_MS - 60_000).toISOString(), state: "failed" }])];
  c.ctl.peersChanged();
  assert.equal(c.el.querySelector(".ctx-chip").textContent, "Claude · can't send");
  assert.equal(c.pop.querySelector(".pp-x-state").textContent, "not sent");
  c.ctl.close();
  assert.equal(c.pop.classList.contains("sheet"), false);
  c.done();
});

test("View latest answer reads the peer's newest message", async () => {
  const reads = [];
  const p = stubPeers([], [msg(3), msg(2)]);
  const c = chipsControl({ list: async () => ({ sources: [] }), peers: () => p.model,
                           message: async (_id, name, serial) => { reads.push([name, serial]); return { text: "newest" }; } });
  await c.ctl.load("s1");
  c.el.querySelector('[data-name="peer:claude"]').click();
  c.pop.querySelector('[data-act="view"]').click();
  await c.settle();
  assert.deepEqual(reads, [["claude", 3]]);
  assert.equal(c.pop.querySelector(".ctx-pop-text").textContent, "newest");
  c.done();
});

test("Unpair: one confirm, then the pairing ends (its messages stay) and the chip goes; the composer gets the focus", async () => {
  const unpaired = [];
  const asks = [];
  const p = stubPeers();
  const prompt = document.createElement("textarea");
  prompt.id = "prompt";
  document.body.append(prompt);
  const c = chipsControl({ list: async () => ({ sources: [] }), peers: () => p.model, confirm: (q) => { asks.push(q); return true; },
                           unpair: async (id, name) => { unpaired.push([id, name]); p.state.rows = [peerRow([], [], { paired_at: null })]; } });
  await c.ctl.load("s1");
  const chip = c.el.querySelector('[data-name="peer:claude"]');
  chip.focus();
  chip.click();
  c.pop.querySelector('[data-act="unpair"]').focus();
  c.pop.querySelector('[data-act="unpair"]').click();
  await c.settle();
  await c.settle();
  assert.deepEqual(asks, ["Unpair Claude? chi stops sending to it; its messages stay."]);
  assert.deepEqual(unpaired, [["s1", "claude"]]);
  assert.deepEqual(c.toasts, []);
  assert.equal(c.pop.hidden, true);
  assert.equal(c.el.hidden, true);
  assert.ok(document.activeElement === prompt, "focus on the composer");
  prompt.remove();
  c.done();
});

test("a waited-for peer draws the waiting chip; its Cancel ends the wait with no confirm, and the chip goes", async () => {
  const unpaired = [];
  const asks = [];
  const until = new Date(NOW_MS + 8 * 60_000 - 1000).toISOString();
  const p = stubPeers([], [], { paired_at: null, can_send: false, address: null, waiting: { until }, app: "Claude Code" });
  const c = chipsControl({ list: async () => ({ sources: [] }), peers: () => p.model, confirm: (q) => { asks.push(q); return true; },
                           unpair: async (id, name) => { unpaired.push([id, name]); p.state.rows = []; } });
  await c.ctl.load("s1");
  const chip = c.el.querySelector('[data-name="peer:claude"]');
  assert.equal(chip.className, "ctx-chip peer awaiting");
  assert.equal(chip.textContent.trim(), "Claude · waiting 8 min");
  chip.click();
  assert.equal(c.pop.querySelector(".peer-wait-main").textContent, "Waiting for a Claude Code session");
  c.pop.querySelector('[data-act="cancel"]').click();
  await c.settle();
  await c.settle();
  assert.deepEqual(asks, []);
  assert.deepEqual(unpaired, [["s1", "claude"]]);
  assert.equal(c.el.hidden, true);
  c.done();
});

test("Unpair that fails says so in a toast; the chip stays", async () => {
  const p = stubPeers();
  const c = chipsControl({ list: async () => ({ sources: [row()] }), peers: () => p.model,
                           unpair: async () => { throw new Error("gone"); } });
  await c.ctl.load("s1");
  c.el.querySelector('[data-name="peer:claude"]').click();
  c.pop.querySelector('[data-act="unpair"]').click();
  await c.settle();
  await c.settle();
  assert.deepEqual(c.toasts, ["Can't unpair Claude: gone"]);
  assert.equal(c.el.querySelector(".ctx-chip").textContent, "Claude · paired");
  c.done();
});

test("a detach that takes the focused chip gives the focus to the strip's next chip, or to focusAway when none is left", async () => {
  let sources = [row({ name: "ci" }), row()];
  const away = [];
  const el = document.createElement("div");
  document.body.append(el);
  const win = { innerWidth: 1000, innerHeight: 800, addEventListener() {}, setInterval() {}, confirm: () => true };
  const ctl = createContextChips({ el, api: { list: async () => ({ sources }), show: async () => ({}), detach: async () => {} },
                                   focusAway: () => away.push("composer"), win });
  const pop = document.getElementById("contextPopover");
  const settle = () => new Promise((resolve) => setTimeout(resolve, 0));
  await ctl.load("s1");
  el.querySelector('[data-name="ci"]').click();
  sources = [row()];
  pop.querySelector('[data-act="detach"]').click();
  await settle();
  await settle();
  assert.equal(document.activeElement?.dataset?.name, "pr-1");
  el.querySelector('[data-name="pr-1"]').click();
  sources = [];
  pop.querySelector('[data-act="detach"]').click();
  await settle();
  await settle();
  assert.deepEqual(away, ["composer"]);
  el.remove();
  pop.remove();
});

test("a peer popover's exchange row jumps to its send and Status card runs the peer's command, each closing it first", async () => {
  const done = [];
  const p = stubPeers([{ id: "s1", kind: "validate", title: "plan", at: new Date(NOW_MS - 60_000).toISOString(), state: "waiting" }]);
  const c = chipsControl({ list: async () => ({ sources: [] }), peers: () => p.model,
                           peerActions: { status: () => "/claude", run: (line) => done.push(["run", line]), drawn: () => true,
                                          jump: (id) => done.push(["jump", id]) } });
  await c.ctl.load("s1");
  c.el.querySelector('[data-name="peer:claude"]').click();
  c.pop.querySelector('[data-act="jump"]').click();
  assert.equal(c.pop.hidden, true);
  c.el.querySelector('[data-name="peer:claude"]').click();
  c.pop.querySelector('[data-act="status"]').click();
  assert.equal(c.pop.hidden, true);
  assert.deepEqual(done, [["jump", "s1"], ["run", "/claude"]]);
  c.done();
});

// Sources of one bundle with a label (context_groups.js): one chip at the first one's place; its list, a member's
// popover with a way back, and the member's own view text and detach.
// Their ages against the real clock (the controller's).
const fresh = () => new Date(Date.now() - 180_000).toISOString();
const prOf = (n, over = {}) => row({ name: `pr-${n}`, summary: `PR ${n}`, provider: "github-pr", group: "PRs", fetched_at: fresh(), ...over });

test("a group chip lists its sources; a row opens that source's popover, back returns to the list, view text reads the member", async () => {
  const shows = [];
  const c = chipsControl({ list: async () => ({ sources: [prOf(1, { unread: true }), row({ name: "ci", fetched_at: fresh() }), prOf(2), prOf(3)] }),
                           show: async (_id, name) => { shows.push(name); return { text: `text of ${name}` }; } });
  await c.ctl.load("s1");
  assert.deepEqual([...c.el.querySelectorAll(".ctx-chip")].map((chip) => [chip.dataset.name, chip.textContent]),
                   [["group:github-pr", "PRs 3 · 3m"], ["ci", "ci · 3m"]]);
  const chip = c.el.querySelector('[data-name="group:github-pr"]');
  chip.click();
  assert.equal(c.pop.getAttribute("aria-label"), "PRs");
  assert.deepEqual([...c.pop.querySelectorAll(".ctx-group-row")].map((r) => r.dataset.member), ["pr-1", "pr-2", "pr-3"]);
  assert.ok(c.pop.querySelector('[data-act="detach"]') === null, "no group action");
  c.pop.querySelector('[data-member="pr-2"]').click();
  assert.equal(c.pop.querySelector("strong").textContent, "pr-2");
  assert.equal(c.pop.getAttribute("aria-label"), "pr-2");
  same(document.activeElement, c.pop.querySelector('[data-act="back"]'), "focus on back");
  assert.equal(c.pop.querySelector('[data-act="back"]').textContent, "‹ PRs");
  assert.equal(chip.className, "ctx-chip unread open");
  c.pop.querySelector('[data-act="view"]').click();
  await c.settle();
  assert.deepEqual(shows, ["pr-2"]);
  assert.equal(c.pop.querySelector(".ctx-pop-text").textContent, "text of pr-2");
  // A refresh keeps the member and its text.
  await c.ctl.refresh();
  assert.equal(c.pop.querySelector(".ctx-pop-text").textContent, "text of pr-2");
  c.pop.querySelector('[data-act="back"]').click();
  assert.equal(c.pop.querySelectorAll(".ctx-group-row").length, 3);
  assert.equal(c.pop.getAttribute("aria-label"), "PRs");
  same(document.activeElement, c.pop.querySelector('[data-member="pr-2"]'), "focus on the member's row");
  // Esc closes everything, from the member's view too, and the group chip gets the focus.
  c.pop.querySelector('[data-member="pr-1"]').click();
  document.dispatchEvent(new window.KeyboardEvent("keydown", { key: "Escape" }));
  assert.equal(c.pop.hidden, true);
  same(document.activeElement, chip, "focus back to the group chip");
  // Reopened, it starts on the list.
  chip.click();
  assert.equal(c.pop.querySelectorAll(".ctx-group-row").length, 3);
  c.done();
});

test("detach in a member's view detaches the member and closes; two left stay a group, one left is its own chip", async () => {
  let sources = [prOf(1), prOf(2), prOf(3)];
  const detached = [];
  const asks = [];
  const c = chipsControl({ list: async () => ({ sources }), confirm: (q) => { asks.push(q); return true; },
                           detach: async (_id, name) => { detached.push(name); sources = sources.filter((s) => s.name !== name); } });
  await c.ctl.load("s1");
  const chip = () => c.el.querySelector(".ctx-chip");
  chip().click();
  c.pop.querySelector('[data-member="pr-3"]').click();
  c.pop.querySelector('[data-act="detach"]').click();
  await c.settle();
  await c.settle();
  assert.deepEqual([detached, asks], [["pr-3"], ["Detach pr-3 from this session?"]]);
  assert.equal(c.pop.hidden, true);
  assert.equal(chip().textContent, "PRs 2 · 3m");
  same(document.activeElement, chip(), "focus on the group chip");
  chip().click();
  c.pop.querySelector('[data-member="pr-1"]').click();
  c.pop.querySelector('[data-act="detach"]').click();
  await c.settle();
  await c.settle();
  assert.deepEqual(detached, ["pr-3", "pr-1"]);
  assert.deepEqual([...c.el.querySelectorAll(".ctx-chip")].map((each) => each.textContent), ["pr-2 · 3m"]);
  same(document.activeElement, chip(), "focus on the source left");
  c.done();
});

test("an open member that left its group falls back to the list; a group that fell under two closes", async () => {
  let sources = [prOf(1), prOf(2), prOf(3)];
  const c = chipsControl({ list: async () => ({ sources }) });
  await c.ctl.load("s1");
  c.el.querySelector(".ctx-chip").click();
  c.pop.querySelector('[data-member="pr-3"]').click();
  sources = [prOf(1), prOf(2), prOf(3, { muted: true })];
  await c.ctl.refresh();
  assert.deepEqual([...c.pop.querySelectorAll(".ctx-group-row")].map((r) => r.dataset.member), ["pr-1", "pr-2"]);
  sources = [prOf(1)];
  await c.ctl.refresh();
  assert.equal(c.pop.hidden, true);
  assert.equal(c.el.querySelector(".ctx-chip").dataset.name, "pr-1");
  c.done();
});

test("showText of a source in a group opens the group on that source's text", async () => {
  const c = chipsControl({ list: async () => ({ sources: [prOf(1), prOf(2)] }), show: async (_id, name) => ({ text: `text of ${name}` }) });
  await c.ctl.load("s1");
  c.ctl.showText("pr-2");
  await c.settle();
  await c.settle();
  assert.equal(c.el.querySelector(".ctx-chip.open").dataset.name, "group:github-pr");
  assert.equal(c.pop.querySelector("strong").textContent, "pr-2");
  assert.equal(c.pop.querySelector(".ctx-pop-text").textContent, "text of pr-2");
  c.done();
});

test("a second source joining the focused lone source's chip into a group moves the focus to the group chip", async () => {
  let sources = [prOf(1), row({ name: "ci" })];
  const c = chipsControl({ list: async () => ({ sources }) });
  await c.ctl.load("s1");
  c.el.querySelector('[data-name="pr-1"]').focus();
  sources = [prOf(1), row({ name: "ci" }), prOf(2)];
  await c.ctl.refresh();
  assert.equal(document.activeElement?.dataset?.name, "group:github-pr");
  c.done();
});

test("the minute's tick redraws any kind's moving chips: a group's age, and a waiting peer's countdown with no source", async () => {
  const ticks = [];
  const make = (list, peers = () => null) => {
    const el = document.createElement("div");
    document.body.append(el);
    const win = { innerWidth: 1000, innerHeight: 800, addEventListener() {}, setInterval: (fn) => ticks.push(fn), confirm: () => true };
    const ctl = createContextChips({ el, api: { list, show: async () => ({}), detach: async () => {} }, peers, win });
    return { el, ctl, done: () => { el.remove(); document.getElementById("contextPopover").remove(); } };
  };
  const real = Date.now;
  try {
    let now = real();
    Date.now = () => now;
    const at = new Date(now - 120_000).toISOString();
    const groups = make(async () => ({ sources: [prOf(1, { fetched_at: at }), prOf(2, { fetched_at: at })] }));
    await groups.ctl.load("s1");
    assert.equal(groups.el.querySelector(".ctx-chip").textContent, "PRs 2 · 2m");
    now += 60_000;
    ticks.at(-1)();
    assert.equal(groups.el.querySelector(".ctx-chip").textContent, "PRs 2 · 3m");
    groups.done();
    const until = new Date(now + 8 * 60_000 - 1000).toISOString();
    const p = stubPeers([], [], { paired_at: null, can_send: false, address: null, waiting: { until } });
    const waiting = make(async () => ({ sources: [] }), () => p.model);
    await waiting.ctl.load("s1");
    assert.equal(waiting.el.querySelector(".ctx-chip").textContent.trim(), "Claude · waiting 8 min");
    now += 60_000;
    ticks.at(-1)();
    assert.equal(waiting.el.querySelector(".ctx-chip").textContent.trim(), "Claude · waiting 7 min");
    waiting.done();
  } finally {
    Date.now = real;
  }
});

// A bundle's own chip (ctx.chips, plugin_chip_kind.js): GET …/context's `chips`.
const pluginChip = (over = {}) => ({ key: "chip:cost-cap/cap", bundle: "cost-cap", name: "cap", label: "cap · $4.10 of $5.00",
  state: "warn", dot: false, title: "82%", at: null, body_html: "<p>Used <strong>$4.10</strong>.</p>",
  actions: [{ label: "Raise to $10", command: "/cap 10", primary: true }, { label: "Turn the cap off", command: "/cap off" }],
  ...over });

function pluginChipsControl({ list, command = async () => ({}) }) {
  const el = document.createElement("div");
  document.body.append(el);
  const toasts = [];
  const ticks = [];
  const sent = [];
  const win = { innerWidth: 1000, innerHeight: 800, addEventListener() {}, setInterval: (fn) => ticks.push(fn), confirm: () => true };
  const ctl = createContextChips({ el, api: { list, show: async () => ({}), detach: async () => {},
                                              command: (id, line) => { sent.push([id, line]); return command(id, line); } },
                                   toast: (t) => toasts.push(t), win });
  const pop = document.getElementById("contextPopover");
  const settle = () => new Promise((resolve) => setTimeout(resolve, 0));
  return { ctl, el, pop, toasts, ticks, sent, settle, done: () => { el.remove(); pop.remove(); } };
}

test("a bundle's chip comes after the sources, in its look; a tap opens its card", async () => {
  const c = pluginChipsControl({ list: async () => ({ sources: [row()], chips: [pluginChip()] }) });
  await c.ctl.load("s1");
  const chips = [...c.el.querySelectorAll(".ctx-chip")];
  assert.deepEqual(chips.map((chip) => [chip.dataset.name, chip.className]),
                   [["pr-1", "ctx-chip ok"], ["chip:cost-cap/cap", "ctx-chip warn"]]);
  assert.equal(chips[1].textContent, "cap · $4.10 of $5.00");
  assert.equal(chips[1].getAttribute("aria-haspopup"), "dialog");
  chips[1].click();
  assert.equal(c.pop.hidden, false);
  assert.equal(chips[1].className, "ctx-chip warn open");
  assert.equal(chips[1].getAttribute("aria-expanded"), "true");
  assert.equal(c.pop.getAttribute("aria-label"), "cap");
  assert.equal(c.pop.querySelector(".ctx-plugin-body strong").textContent, "$4.10");
  assert.equal(c.pop.querySelectorAll(".ctx-plugin-btn").length, 2);
  c.done();
});

test("a bundle chip's button sends its line once and closes the card; a failure says so in a toast", async () => {
  let fail = false;
  const c = pluginChipsControl({ list: async () => ({ sources: [], chips: [pluginChip()] }),
                                 command: async () => { if (fail) throw new Error("worker gone"); } });
  await c.ctl.load("s1");
  c.el.querySelector(".ctx-chip").click();
  c.pop.querySelector('[data-command="/cap 10"]').click();
  await c.settle();
  assert.deepEqual(c.sent, [["s1", "/cap 10"]]);
  assert.equal(c.pop.hidden, true);
  assert.deepEqual(c.toasts, []);
  fail = true;
  c.el.querySelector(".ctx-chip").click();
  c.pop.querySelector('[data-command="/cap off"]').click();
  await c.settle();
  assert.deepEqual(c.sent, [["s1", "/cap 10"], ["s1", "/cap off"]]);
  assert.deepEqual(c.toasts, ["Can't run /cap off: worker gone"]);
  c.done();
});

test("a label-only bundle chip opens nothing and announces no popup", async () => {
  const c = pluginChipsControl({ list: async () => ({ sources: [], chips: [pluginChip({ body_html: "", actions: [], state: "ok" })] }) });
  await c.ctl.load("s1");
  const chip = c.el.querySelector(".ctx-chip");
  assert.equal(chip.hasAttribute("aria-haspopup"), false);
  assert.equal(chip.hasAttribute("aria-expanded"), false);
  chip.click();
  assert.equal(c.pop.hidden, true);
  c.done();
});

test("a chips change (chips_updated → refresh) is one read; the chip and its open card follow it, a gone chip closes it", async () => {
  let chips = [pluginChip()];
  let reads = 0;
  const c = pluginChipsControl({ list: async () => { reads += 1; return { sources: [], chips }; } });
  await c.ctl.load("s1");
  c.el.querySelector(".ctx-chip").click();
  chips = [pluginChip({ label: "cap · $1.00 of $10.00", state: "ok", body_html: "<p>Used <strong>$1.00</strong>.</p>" })];
  await c.ctl.refresh();
  assert.equal(reads, 2);
  assert.equal(c.el.querySelector(".ctx-chip").textContent, "cap · $1.00 of $10.00");
  assert.equal(c.el.querySelector(".ctx-chip").className, "ctx-chip ok open");
  assert.equal(c.pop.querySelector(".ctx-plugin-body strong").textContent, "$1.00");
  chips = [];
  await c.ctl.refresh();
  assert.equal(c.pop.hidden, true);
  assert.equal(c.el.hidden, true);
  c.done();
});

test("bundle chips: none from an older chi web, gone on a failed read and with another session", async () => {
  let answer = { sources: [] };
  let fail = false;
  const c = pluginChipsControl({ list: async () => { if (fail) throw new Error("gone"); return answer; } });
  await c.ctl.load("s1");
  assert.equal(c.el.querySelectorAll(".ctx-chip").length, 0);
  answer = { sources: [], chips: [pluginChip()] };
  await c.ctl.refresh();
  assert.equal(c.el.querySelectorAll(".ctx-chip").length, 1);
  fail = true;
  await c.ctl.refresh();
  assert.equal(c.el.querySelectorAll(".ctx-chip").length, 0);
  fail = false;
  await c.ctl.refresh();
  c.ctl.clear();
  await c.settle();
  assert.equal(c.ctl.rows.length, 0);
  c.done();
});

test("the minute's tick moves a bundle chip's age when it has a time, and doesn't tick for one without", async () => {
  const real = Date.now;
  try {
    let now = real();
    Date.now = () => now;
    let chips = [pluginChip({ at: new Date(now - 120_000).toISOString() })];
    const c = pluginChipsControl({ list: async () => ({ sources: [], chips }) });
    await c.ctl.load("s1");
    assert.equal(c.el.querySelector(".ctx-chip").textContent, "cap · $4.10 of $5.00 · 2m");
    now += 60_000;
    c.ticks.at(-1)();
    assert.equal(c.el.querySelector(".ctx-chip").textContent, "cap · $4.10 of $5.00 · 3m");
    chips = [pluginChip()];
    await c.ctl.refresh();
    const chip = c.el.querySelector(".ctx-chip");
    c.ticks.at(-1)();
    same(c.el.querySelector(".ctx-chip"), chip, "chip");
    c.done();
  } finally {
    Date.now = real;
  }
});

test("the minute's tick updates an open group's row ages without moving focus or scroll", async (t) => {
  t.mock.timers.enable({ apis: ["Date", "setInterval"] });
  const at = new Date(Date.now() - 180_000).toISOString();
  const el = document.createElement("div");
  document.body.append(el);
  const win = { innerWidth: 1000, innerHeight: 800, addEventListener() {},
                setInterval: (fn, delay) => globalThis.setInterval(fn, delay), confirm: () => true };
  const ctl = createContextChips({
    el, api: { list: async () => ({ sources: [prOf(1, { fetched_at: at }), prOf(2, { fetched_at: at })] }),
               show: async (_id, name) => ({ text: `text of ${name}` }), detach: async () => {} }, win,
  });
  const pop = document.getElementById("contextPopover");
  try {
    await ctl.load("s1");
    el.querySelector(".ctx-chip").click();
    const member = pop.querySelector('[data-member="pr-2"]');
    member.focus();
    pop.scrollTop = 42;
    assert.equal(member.querySelector(".ctx-group-age").textContent, "3m");

    t.mock.timers.tick(60_000);

    assert.equal(member.querySelector(".ctx-group-age").textContent, "4m");
    same(pop.querySelector('[data-member="pr-2"]'), member, "group row");
    same(document.activeElement, member, "focus");
    assert.equal(pop.scrollTop, 42);

    member.click();
    const back = pop.querySelector('[data-act="back"]');
    pop.scrollTop = 24;
    t.mock.timers.tick(60_000);
    assert.match(pop.querySelector(".ctx-pop-meta").textContent, /fetched 5m ago/);
    same(document.activeElement, back, "member focus");
    assert.equal(pop.scrollTop, 24);
  } finally {
    ctl.clear();
    el.remove();
    pop.remove();
  }
});

test("showText keeps the caller's focus for both a lone source and a grouped source", async () => {
  const c = chipsControl({ list: async () => ({ sources: [row({ name: "plain" }), prOf(1), prOf(2)] }) });
  const caller = document.createElement("button");
  document.body.append(caller);
  caller.focus();
  try {
    await c.ctl.load("s1");
    c.ctl.showText("plain");
    await c.settle();
    await c.settle();
    same(document.activeElement, caller, "lone source showText focus");

    c.ctl.close();
    caller.focus();
    c.ctl.showText("pr-2");
    await c.settle();
    await c.settle();
    same(document.activeElement, caller, "grouped source showText focus");
  } finally {
    caller.remove();
    c.done();
  }
});

test("onRead: each read's answer whole (its panels, plugin_panel.js), and {} when a session opens or closes", async () => {
  const el = document.createElement("div");
  document.body.append(el);
  const reads = [];
  const win = { innerWidth: 1000, innerHeight: 800, addEventListener() {}, setInterval() {}, confirm: () => true };
  const panels = [{ key: "panel:b/notes", slot: "session_bar", blocks: [] }];
  const ctl = createContextChips({ el, api: { list: async () => ({ sources: [], panels }), show: async () => ({}), detach: async () => {} },
                                   onRead: (data) => reads.push(data.panels ?? null), win });
  await ctl.load("s1");
  await ctl.load("s2");
  await ctl.load("s2");
  ctl.clear();
  assert.deepEqual(reads, [null, panels, null, panels, panels, null], "a switch to s2 reads {} before s2's answer; s2 again doesn't");
  el.remove();
  document.getElementById("contextPopover")?.remove();
});
