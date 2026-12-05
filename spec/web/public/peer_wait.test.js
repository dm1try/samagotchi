// A session that waits for a peer (/claude pair's mark): the waiting chip and its popover, scene 4 of the
// peer-handshake mock-up ("Claude · waiting 8 min"; "Waiting for a Claude Code session", Cancel).
import { markupOf } from "./dom_shim.js";
import test from "node:test";
import assert from "node:assert/strict";
import { waitingChipModel, waitingPopoverTemplate, waitMinutesLeft } from "../../../lib/samagotchi/web/public/peer_wait.js";
import { peerGroups } from "../../../lib/samagotchi/web/public/peer_chip.js";

const NOW = Date.parse("2026-11-29T12:00:00Z");
const row = (over = {}) => ({ name: "claude", label: "Claude", paired_at: null, can_send: false, messages: [], exchanges: [],
  waiting: { until: "2026-11-29T12:08:00Z" }, ...over });

test("peerGroups admits a peer the session waits for, as one paired is; one neither paired nor waiting has none", () => {
  assert.deepEqual(peerGroups([row(), row({ name: "codex", label: "Codex", waiting: null })]).map((g) => g.key), ["peer:claude"]);
});

test("the minutes left, rounded up, at least 1; none past the end", () => {
  assert.equal(waitMinutesLeft("2026-11-29T12:08:00Z", NOW), 8);
  assert.equal(waitMinutesLeft("2026-11-29T12:07:10Z", NOW), 8);
  assert.equal(waitMinutesLeft("2026-11-29T12:00:20Z", NOW), 1);
  assert.equal(waitMinutesLeft("2026-11-29T11:59:00Z", NOW), 0);
  assert.equal(waitMinutesLeft("soon", NOW), 0);
});

test("the waiting chip: 'Claude · waiting 8 min', its own state (not an exchange's waiting)", () => {
  const [group] = peerGroups([row({ app: "Claude Code" })]);
  assert.deepEqual(waitingChipModel(group, NOW), {
    key: "peer:claude", name: "peer:claude", state: "awaiting", label: "Claude · waiting 8 min",
    title: "waiting for a Claude Code session: one that starts in this project pairs on its own", dot: false, peer: true,
  });
});

test("its popover: the wait, the minutes left and Cancel (scene 4)", () => {
  const [group] = peerGroups([row({ name: "codex", label: "Codex" })]);
  assert.equal(markupOf(waitingPopoverTemplate(group, NOW)),
    '<div class="ctx-pop-head"><strong>Codex</strong><span class="ctx-pop-kind">waiting</span>' +
    '<button type="button" class="ctx-pop-close" data-act="close" aria-label="Close">×</button></div>' +
    '<div class="peer-wait"><div class="peer-wait-txt"><div class="peer-wait-main">Waiting for a Codex session</div>' +
    '<div class="peer-wait-sub">Start one in this project and it pairs on its own · 8 min left</div></div>' +
    '<button type="button" class="ghost" data-act="cancel">Cancel</button></div>');
});

test("the app named: the waiting row's own (the wait mark's), else the label", () => {
  const [named] = peerGroups([row({ name: "codex", label: "Codex", app: "Codex CLI" })]);
  assert.match(waitingChipModel(named, NOW).title, /^waiting for a Codex CLI session/);
  assert.match(markupOf(waitingPopoverTemplate(named, NOW)), /Waiting for a Codex CLI session/);
  // A row whose mark names no app: the label (an older worker's wait said the
  // label too; the APPS fallback for claude is gone).
  const [claude] = peerGroups([row()]);
  assert.match(waitingChipModel(claude, NOW).title, /^waiting for a Claude session/);
  const [codex] = peerGroups([row({ name: "codex", label: "Codex" })]);
  assert.match(waitingChipModel(codex, NOW).title, /^waiting for a Codex session/);
});
