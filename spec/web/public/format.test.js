import test from "node:test";
import assert from "node:assert/strict";
import { isServedRef } from "../../../lib/samagotchi/web/public/served_ref.js";
import { clip, leadTrimmed, previewOf, relativeTime, escapeHtml, normalize, modelLabel, recapLabel, canStopSession, goneSessionNotice, withLiveStatus, withoutWorker, recapPlace, promptNotesChip, wallClock, fullTime, agoText, gapText, GAP_SECONDS } from "../../../lib/samagotchi/web/public/format.js";

test("escapeHtml escapes HTML metacharacters", () => {
  assert.equal(escapeHtml(`<a href="x">&`), "&lt;a href=&quot;x&quot;&gt;&amp;");
});

test("normalize collapses whitespace", () => {
  assert.equal(normalize("  a\n\t b   "), "a b");
  assert.equal(normalize(undefined), "");
});

test("previewOf falls back to an em dash on empty input", () => {
  assert.equal(previewOf(""), "\u2014");
  assert.equal(previewOf(null), "\u2014");
  assert.equal(previewOf(undefined), "\u2014");
});

test("previewOf normalizes whitespace and trims", () => {
  assert.equal(previewOf("  hello\nworld  "), "hello world");
});

test("clip: whole when it fits, else n characters ending in …, the kept part's trailing spaces dropped", () => {
  assert.equal(clip("abcde", 5), "abcde");
  assert.equal(clip("abcdef", 5), "abcd…");
  assert.equal(clip("ab   cdef", 5), "ab…");
  assert.equal(clip(null, 5), "");
});

test("previewOf truncates at 40 chars with an ellipsis", () => {
  assert.equal(previewOf("a".repeat(41)), "a".repeat(41));
  const result = previewOf("a".repeat(42));
  assert.equal(result.length, 41);
  assert.equal(result.slice(0, 40), "a".repeat(40));
  assert.equal(result.slice(-1), "\u2026");
});

test("previewOf keeps short text unchanged", () => {
  assert.equal(previewOf("short"), "short");
});
import { ownerBadge } from "../../../lib/samagotchi/web/public/format.js";

test("ownerBadge marks live sessions by who holds them", () => {
  assert.deepEqual(ownerBadge("worker", "abc"), {
    kind: "worker", text: "live", title: "A worker runs this session; a terminal joins with: chi --attach abc",
  });
  assert.deepEqual(ownerBadge("tui", "abc"), {
    kind: "tui", text: "terminal", title: "In use by a one-turn chi --non-interactive run or an older chi's terminal",
  });
  assert.equal(ownerBadge(null, "abc"), null);
  assert.equal(ownerBadge(undefined, "abc"), null);
});

test("failedTurnText shows the error's one-line summary, else its message and class", async () => {
  const { failedTurnText } = await import("../../../lib/samagotchi/web/public/format.js");
  assert.equal(
    failedTurnText({ summary: "auth failed for host fw: set FW_KEY", message: "fw: set FW_KEY", error_class: "Samagotchi::LLM::AuthError" }),
    "✕ turn failed: auth failed for host fw: set FW_KEY"
  );
  assert.equal(failedTurnText({ message: "boom", error_class: "RuntimeError" }), "✕ turn failed: boom (RuntimeError)");
  assert.equal(failedTurnText({}), "✕ turn failed: error");
});

test("failedTurnText says a failed turn's work stayed (kept_steps)", async () => {
  const { failedTurnText } = await import("../../../lib/samagotchi/web/public/format.js");
  const kept = "; partial progress kept (!rollback restores the pre-turn state)";
  assert.equal(failedTurnText({ summary: "out of credits on host or", kept_steps: 3 }), `✕ turn failed: out of credits on host or${kept}`);
  assert.equal(failedTurnText({ summary: "server error", kept_steps: 0 }), `✕ turn failed: server error${kept}`);
});

test("modelLabel shows the served model with a marker when the server serves another one", () => {
  assert.deepEqual(
    modelLabel("unsloth/Qwen3.6-35B-A3B-GGUF:Q4_K_M", "ornith-ai/Ornith-1.5-35B-A3B-GGUF:Q4_K_M", "unsloth/Qwen3.6-35B-A3B-GGUF:Q4_K_M"),
    {
      text: "ornith-ai/Ornith-1.5-35B-A3B-GGUF:Q4_K_M ⚠",
      title: "served: ornith-ai/Ornith-1.5-35B-A3B-GGUF:Q4_K_M; asked for unsloth/Qwen3.6-35B-A3B-GGUF:Q4_K_M",
      mismatch: true,
    },
  );
});

test("modelLabel keeps the model when the served name is the same or extends it, or is unknown", () => {
  const plain = { text: "openrouter:z-ai/glm-5.2:free", title: "openrouter:z-ai/glm-5.2:free", mismatch: false };
  assert.deepEqual(modelLabel("openrouter:z-ai/glm-5.2:free", "z-ai/glm-5.2", "z-ai/glm-5.2:free"), plain);
  assert.deepEqual(modelLabel("openrouter:z-ai/glm-5.2:free", null, null), plain);
  assert.deepEqual(modelLabel("m", "M-2026-01-01", "m"), { text: "m", title: "m", mismatch: false });
  assert.equal(modelLabel("a".repeat(50), null, null).text, "a".repeat(40));
});

test("modelLabel names a served ref by the id it runs on now; without one (an older worker) the ref", () => {
  assert.deepEqual(modelLabel("main:served", "q8", "q8", null, "q8"),
    { text: "served · q8", title: "main:served → q8 (what the host served at the last turn or listing)", mismatch: false });
  assert.deepEqual(modelLabel("main:served", null, null, null, null), { text: "main:served", title: "main:served", mismatch: false });
  // An alias of main:served (command_ran's model_name is the alias typed): its id says it is served.
  assert.deepEqual(modelLabel("splash", null, null, null, "q4"),
    { text: "served · q4", title: "splash → q4 (what the host served at the last turn or listing)", mismatch: false });
  // The server serving another id than the one asked still marks it.
  assert.equal(modelLabel("main:served", "qwen-x", "q8", null, "q8").mismatch, true);
  // The id without its org, so a long one fits the bar's 40.
  assert.equal(modelLabel("served", null, null, null, "unsloth/Inkling-2-Mini-GGUF:UD-Q8_K_XL").text, "served · Inkling-2-Mini-GGUF:UD-Q8_K_XL");
});

test("isServedRef: served or host:served, any case; not an id that only ends so", () => {
  for (const name of ["served", "main:served", "Main:SERVED", " lab:served "]) assert.equal(isServedRef(name), true, name);
  for (const name of ["", null, "main:q8", "served-x", "a:b:served", "main/served"]) assert.equal(isServedRef(name), false, String(name));
});

test("modelLabel keeps the model asked for, no marker, when the served one is expected (served:)", () => {
  assert.deepEqual(modelLabel("work:rr/x", "fireworks/x", "rr/x", "work"),
    { text: "work:rr/x", title: "work:rr/x; served: fireworks/x (expected: hosts.work.models)", mismatch: false });
  assert.equal(modelLabel("work:rr/x", "fireworks/x", "rr/x", null).mismatch, true);
  // The served model is the one asked for: no served note at all.
  assert.deepEqual(modelLabel("work:rr/x", "rr/x", "rr/x", "work"), { text: "work:rr/x", title: "work:rr/x", mismatch: false });
});

import { cardTitleSource, deleteConfirmText, previewForCard } from "../../../lib/samagotchi/web/public/format.js";

test("previewForCard and deleteConfirmText name a titled session by its title (/title), else as before", () => {
  const titled = { id: "3fa2b1c4-aaaa", short_id: "3fa2b1c4", title: "Coordinator", first_preview: "hey chi", last_prompt: "go" };
  assert.equal(previewForCard(titled), "Coordinator");
  assert.match(deleteConfirmText(titled), /^Delete session 3fa2b1c4 \u2014 "Coordinator"\?/);
  assert.equal(previewForCard({ ...titled, title: null }), "hey chi");
  assert.equal(previewForCard({ title: null, first_preview: "", last_prompt: "" }), "\u2014");
});

test("previewForCard, cardTitleSource and deleteConfirmText: title, auto title, recap, first message, last prompt", () => {
  const s = { id: "3fa2b1c4-aaaa", short_id: "3fa2b1c4", title: "Coordinator", auto_title: "Heartbeat loop",
    recap: "Ran the coordinator heartbeat.", first_preview: "Start the coordinator heartbeat", last_prompt: "go" };
  const without = (...keys) => Object.fromEntries(Object.entries(s).filter(([k]) => !keys.includes(k)));
  assert.deepEqual([previewForCard(s), cardTitleSource(s)], ["Coordinator", "title"]);
  assert.deepEqual([previewForCard(without("title")), cardTitleSource(without("title"))], ["Heartbeat loop", "auto"]);
  const recapped = without("title", "auto_title");
  assert.deepEqual([previewForCard(recapped), cardTitleSource(recapped)], ["Ran the coordinator heartbeat.", "recap"]);
  assert.match(deleteConfirmText(recapped), /^Delete session 3fa2b1c4 \u2014 "Ran the coordinator heartbeat\."\?/);
  const plain = without("title", "auto_title", "recap");
  assert.deepEqual([previewForCard(plain), cardTitleSource(plain)], ["Start the coordinator heartbeat", "preview"]);
  assert.equal(cardTitleSource({}), "preview");
  assert.equal(previewForCard({ recap: "" , last_prompt: "go" }), "go");
});

test("deleteConfirmText names the session and says it can't be undone", () => {
  assert.equal(
    deleteConfirmText({ id: "3fa2b1c4-aaaa", short_id: "3fa2b1c4", first_preview: "fix the bug in the parser" }),
    "Delete session 3fa2b1c4 — \"fix the bug in the parser\"?\nIts history, notes and images are removed; this can't be undone.",
  );
});

test("deleteConfirmText cuts a long preview and says a live worker, if still running, is stopped first", () => {
  const text = deleteConfirmText({
    id: "3fa2b1c4-aaaa", short_id: "3fa2b1c4", first_preview: "x".repeat(80), owner: "worker",
  });
  assert.ok(text.startsWith(`Delete session 3fa2b1c4 — "${"x".repeat(40)}…"?`));
  assert.ok(text.endsWith("\nIf its worker is still running, it is stopped first."));
});

test("deleteConfirmText says nothing about a worker the list doesn't show", () => {
  assert.ok(!/worker/.test(deleteConfirmText({ id: "3fa2b1c4-aaaa", first_preview: "hi" })));
});

test("deleteConfirmText leaves out an empty preview", () => {
  assert.ok(deleteConfirmText({ id: "3fa2b1c4-aaaa", first_preview: "" }).startsWith("Delete session 3fa2b1c4?\n"));
});

test("relativeTime: coarse time since an ISO timestamp, \"\" for garbage", () => {
  const now = Date.parse("2026-09-24T20:00:00.000+02:00");
  const ago = (s) => new Date(now - s * 1000).toISOString();
  assert.equal(relativeTime(ago(20), now), "just now");
  assert.equal(relativeTime(ago(-30), now), "just now"); // a clock a bit ahead
  assert.equal(relativeTime(ago(5 * 60 + 10), now), "5 min ago");
  assert.equal(relativeTime(ago(2 * 3600 + 100), now), "2 h ago");
  assert.equal(relativeTime(ago(30 * 3600), now), "yesterday");
  assert.equal(relativeTime(ago(3 * 86400 + 60), now), "3 d ago");
  assert.equal(relativeTime("2026-09-12T09:15:00.123+02:00", now), "12 Sep");
  assert.equal(relativeTime("2025-09-12T09:15:00+02:00", now), "12 Sep 2025");
  assert.equal(relativeTime("2026-09-24T19:58:00.000+02:00", now), "2 min ago"); // the server's format
  assert.equal(relativeTime("garbage", now), "");
  assert.equal(relativeTime("", now), "");
  assert.equal(relativeTime(undefined, now), "");
});

test("recapLabel: how old the recap is, in turns", () => {
  assert.equal(recapLabel(0), "recap");
  assert.equal(recapLabel(undefined), "recap");
  assert.equal(recapLabel(1), "recap · before the last turn");
  assert.equal(recapLabel(3), "recap · before the last 3 turns");
  assert.equal(recapLabel(null, true), "recap · earlier");
});

test("canStopSession: only when a worker runs the session", () => {
  assert.equal(canStopSession({ owner: "worker", streaming: false }), true);
  // A send woke a worker the page hasn't re-read yet: its stream is open.
  assert.equal(canStopSession({ owner: null, streaming: true }), true);
  // Stopped or idle-exited: nothing to stop.
  assert.equal(canStopSession({ owner: null, streaming: false }), false);
  // A one-turn chi run owns it: the server refuses (owned_by_tui).
  assert.equal(canStopSession({ owner: "tui", streaming: true }), false);
});

test("goneSessionNotice: the short id and why the page left it", () => {
  assert.equal(goneSessionNotice("0123456789abcdef", "not_found"), "Session 01234567 was not found.");
  assert.equal(goneSessionNotice("0123456789abcdef", "deleted"), "Session 01234567 was deleted.");
  assert.equal(goneSessionNotice("<b>", "not_found"), "Session <b> was not found.");
});

test("withLiveStatus: a live status change is activity now (the card's time)", () => {
  const now = Date.parse("2026-09-25T12:00:00Z");
  const sess = { id: "a", status: "idle", updated_at: "2026-09-25T11:54:00Z", owner: "worker" };
  const next = withLiveStatus(sess, "running", now);
  assert.deepEqual(next, { id: "a", status: "running", updated_at: "2026-09-25T12:00:00.000Z", owner: "worker" });
  assert.equal(relativeTime(next.updated_at, now), "just now");
  assert.equal(sess.status, "idle"); // the input is left alone
  // A send woke a worker the list didn't know about.
  assert.equal(withLiveStatus({ id: "b", status: "stopped", owner: null }, "running", now).owner, "worker");
});

test("withoutWorker: the card of a session whose worker went away (killed, idle exit) loses live", () => {
  const sess = { id: "a", status: "running", owner: "worker" };
  assert.deepEqual(withoutWorker(sess), { id: "a", status: "idle", owner: null });
  assert.equal(sess.owner, "worker"); // the input is left alone
  assert.deepEqual(withoutWorker({ id: "b", status: "idle", owner: "worker" }), { id: "b", status: "idle", owner: null });
  // A terminal chi's session isn't the worker's to lose.
  const tui = { id: "c", status: "running", owner: "tui" };
  assert.equal(withoutWorker(tui), tui);
});

test("recapPlace: a stale recap goes before the first turn it doesn't cover", () => {
  const users = ["u1", "u2", "u3", "u4", "u5"];
  assert.equal(recapPlace(users, 3), "u3");
  assert.equal(recapPlace(users, 1), "u5");
  // Current (nothing since), or more turns than the page shows: at the end.
  assert.equal(recapPlace(users, 0), null);
  assert.equal(recapPlace(users, 9), null);
});

test("leadTrimmed drops leading whitespace only while the body is empty", () => {
  assert.equal(leadTrimmed("", "\n"), "");
  assert.equal(leadTrimmed("", "\n  Hmm, so"), "Hmm, so");
  assert.equal(leadTrimmed("Hmm", "\n\nnext"), "\n\nnext");
  assert.equal(leadTrimmed("", undefined), "");
});

import { delegatedBy } from "../../../lib/samagotchi/web/public/format.js";

test("delegatedBy names the parent by its short id, with its preview when the parent is listed", () => {
  assert.equal(delegatedBy(null), null);
  assert.equal(delegatedBy(""), null);
  assert.deepEqual(delegatedBy("3f2a1c9e-0000-4000-8000-000000000000"), {
    text: "\u21B3 3f2a1c9e", title: "delegated by session 3f2a1c9e",
  });
  assert.deepEqual(delegatedBy("3f2a1c9e-0000-4000-8000-000000000000", { last_prompt: "plan the  release" }), {
    text: "\u21B3 3f2a1c9e", title: "delegated by session 3f2a1c9e: plan the release",
  });
});

import { memChipText, memChipTitle } from "../../../lib/samagotchi/web/public/format.js";

test("memChipText / memChipTitle: the phone's memory chip counts them, the tooltip names them", () => {
  assert.equal(memChipText(["a", "b"]), "mem 2");
  assert.equal(memChipText(undefined), "mem 0");
  assert.equal(memChipTitle(["a", "b"]), "memories: a, b");
  assert.equal(memChipTitle([]), "no memories in this session");
});

import { childrenSummary, delegatesSummary } from "../../../lib/samagotchi/web/public/format.js";

test("childrenSummary: no delegates (none at all, only a fork, only archived, no parent) is null", () => {
  const parent = { id: "p1" };
  assert.equal(childrenSummary(parent, []), null);
  assert.equal(childrenSummary(parent, [{ id: "f1", parent_id: "p1", delegate: false, status: "running" }]), null);
  assert.equal(childrenSummary(parent, [{ id: "c1", parent_id: "p1", delegate: true, archived: true, status: "running" }]), null);
  assert.equal(childrenSummary(parent, [{ id: "c1", parent_id: "p2", delegate: true, status: "running" }]), null);
  assert.equal(childrenSummary(null, [{ id: "c1", parent_id: "p1", delegate: true }]), null);
});

test("childrenSummary: mixed delegates count by state; forks and other parents' children are left out", () => {
  const parent = { id: "p1" };
  const sessions = [
    parent,
    { id: "c1", parent_id: "p1", delegate: true, status: "running" },
    { id: "c2", parent_id: "p1", delegate: true, status: "running" },
    { id: "c3", parent_id: "p1", delegate: true, status: "idle", last_turn: { outcome: "completed" } },
    { id: "c4", parent_id: "p1", delegate: true, status: "idle", last_turn: { outcome: "failed" } },
    { id: "c5", parent_id: "p1", delegate: true, status: "error" },
    { id: "c6", parent_id: "p1", delegate: true, status: "stopped" },
    { id: "c7", parent_id: "p1", delegate: true, status: "idle", last_turn: { outcome: "canceled" } },
    { id: "f1", parent_id: "p1", delegate: false, status: "running" },
    { id: "x1", parent_id: "p9", delegate: true, status: "running" },
  ];
  assert.deepEqual(childrenSummary(parent, sessions), {
    total: 7,
    counts: { running: 2, waiting: 0, done: 1, failed: 2, stopped: 1, idle: 1 },
    live: 0,
    text: "⑂ 7",
    waitingText: null,
    title: "7 delegates: 2 running · 1 done · 2 failed · 1 stopped · 1 idle",
  });
});

test("childrenSummary: waiting is decided first: a running child with an open question or card waits, not runs", () => {
  const parent = { id: "p1" };
  const sessions = [
    { id: "c1", parent_id: "p1", delegate: true, status: "running", pending_question: { id: "q1", kind: "approval" } },
    { id: "c2", parent_id: "p1", delegate: true, status: "running" },
    { id: "c3", parent_id: "p1", delegate: true, status: "running", pending_card: { id: "k1" } },
  ];
  const sum = childrenSummary(parent, sessions);
  assert.deepEqual(sum.counts, { running: 1, waiting: 2, done: 0, failed: 0, stopped: 0, idle: 0 });
  assert.equal(sum.text, "⑂ 3");
  assert.equal(sum.waitingText, "2 waiting");
  assert.equal(sum.title, "3 delegates: 1 running · 2 waiting");
  assert.equal(childrenSummary(parent, sessions.slice(1, 2)).title, "1 delegate: 1 running");
});

test("delegatesSummary: the counter childrenSummary and the family chip share; live counts the worker-owned ones", () => {
  assert.equal(delegatesSummary([]), null);
  assert.equal(delegatesSummary(null), null);
  const sum = delegatesSummary([
    { id: "c1", status: "running", owner: "worker" },
    { id: "c2", status: "idle", owner: "worker", pending_question: { id: "q", kind: "question" } },
    { id: "c3", status: "idle", last_turn: { outcome: "completed" } },
  ]);
  assert.equal(sum.total, 3);
  assert.equal(sum.live, 2);
  assert.equal(sum.waitingText, "1 waiting");
  assert.equal(sum.title, "3 delegates: 1 running · 1 waiting · 1 done");
});

test("promptNotesChip: the names without model_notes_, the full line its tooltip; null without notes", () => {
  const notes = [
    { name: "model_notes_deepseek", scope: "system", chars: 612, digest: "0123456789ab" },
    { name: "model_notes_tidy", scope: "project", chars: 80, digest: "ba9876543210" },
  ];
  assert.deepEqual(promptNotesChip(notes), {
    text: "notes: deepseek, tidy",
    title: "model notes in this session's prompt: model_notes_deepseek (system, 612 chars), model_notes_tidy (project, 80 chars)",
  });
  assert.equal(promptNotesChip([]), null);
  assert.equal(promptNotesChip(undefined), null);
  assert.equal(promptNotesChip([{ scope: "system" }]), null);
});

import { firstPreview } from "../../../lib/samagotchi/web/public/format.js";

test("firstPreview: the first message, whitespace collapsed, cut at 80 with an ellipsis", () => {
  assert.equal(firstPreview("  fix\n the   bug "), "fix the bug");
  assert.equal(firstPreview("x".repeat(80)), "x".repeat(80));
  assert.equal(firstPreview("x".repeat(81)), "x".repeat(81));
  assert.equal(firstPreview("x".repeat(82)), `${"x".repeat(80)}…`);
  assert.equal(firstPreview(""), "");
  assert.equal(firstPreview(null), "");
});

import { cantText } from "../../../lib/samagotchi/web/public/format.js";

test("cantText: what failed and why", () => {
  assert.equal(cantText("stop", new Error("owned_by_tui")), "Can't stop: owned_by_tui");
  assert.equal(cantText("restart", new Error("Failed to fetch")), "Can't restart: Failed to fetch");
  assert.equal(cantText("detach notes", { message: "gone" }), "Can't detach notes: gone");
  // A server that sent no words: its status is all there is (api()'s message keeps it).
  assert.equal(cantText("stop 1234abcd", new Error("Bad Gateway (502)")), "Can't stop 1234abcd: Bad Gateway (502)");
});

// Wall times: built from local Date parts, so the expectations hold in any
// time zone (package.json sets none; CI is UTC, the Mac isn't).
const localIso = (h, m, { day = 24, s = 0 } = {}) => new Date(2026, 9, day, h, m, s).toISOString();
const localMs = (h, m, opts) => Date.parse(localIso(h, m, opts));

test("wallClock: local HH:MM; the day form on another day than now; '' for none", () => {
  assert.equal(wallClock(localIso(14, 32)), "14:32");
  assert.equal(wallClock(localMs(9, 5)), "09:05");
  assert.equal(wallClock(localIso(14, 32), localMs(23, 0)), "14:32");
  assert.equal(wallClock(localIso(9, 10), localMs(8, 0, { day: 25 })), "Sat 24 Oct 09:10");
  assert.equal(wallClock(null), "");
  assert.equal(wallClock("garbage"), "");
});

test("fullTime: the bubbles' hover, local date and time with seconds", () => {
  assert.equal(fullTime(localIso(14, 32, { s: 5 })), "Sat 24 Oct 2026 14:32:05");
  assert.equal(fullTime(undefined), "");
});

test("agoText: MessageTime.ago's scale, whole units rounded down", () => {
  assert.equal(agoText(600), "10 min");
  assert.equal(agoText(47 * 60 + 59), "47 min");
  assert.equal(agoText(3 * 3600 + 59 * 60), "3 h");
  assert.equal(agoText(2 * 86400 + 5), "2 d");
});

test("gapText: none below 10 minutes or without both times; the time and how long, the date across a day", () => {
  const now = localMs(23, 0);
  assert.equal(GAP_SECONDS, 600);
  assert.equal(gapText(localIso(13, 45), localIso(13, 54, { s: 59 }), now), null);
  assert.equal(gapText(localIso(13, 45), localIso(14, 32), now), "── 14:32 · 47 min later ──");
  assert.equal(gapText(localMs(13, 45), localMs(13, 55), now), "── 13:55 · 10 min later ──");
  assert.equal(gapText(localIso(20, 10, { day: 23 }), localIso(9, 10), now), "── Sat 24 Oct 09:10 · 13 h later ──");
  // Read on a later day: the date too, so an old history's times aren't today's.
  assert.equal(gapText(localIso(13, 45), localIso(14, 32), localMs(8, 0, { day: 26 })), "── Sat 24 Oct 14:32 · 47 min later ──");
  assert.equal(gapText(null, localIso(14, 32), now), null);
  assert.equal(gapText(localIso(14, 32), "bad", now), null);
});

test("recapLabel: the recap's time when it has one, before its turns", () => {
  const now = localMs(23, 0);
  assert.equal(recapLabel(0, false, localIso(14, 32), now), "recap · 14:32");
  assert.equal(recapLabel(2, false, localIso(14, 32), now), "recap · 14:32 · before the last 2 turns");
  assert.equal(recapLabel(0, true, localIso(14, 32), now), "recap · 14:32 · earlier");
  assert.equal(recapLabel(1, false, null, now), "recap · before the last turn");
});
