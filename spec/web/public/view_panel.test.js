// A bundle's view panel (view_panel.js): its chip opens a popover that asks the session's private command (held, a
// look: wake false) and draws its reply; an action asks its command (held, may wake); the lines and the one button
// when the view can't answer; the starting retries; a rev that moved asks once more, but never over a secret; an
// answer for a panel since closed is dropped, a secret in it goes to a sticky toast.
import "./dom_shim.js";
import test from "node:test";
import assert from "node:assert/strict";
import { render } from "../../../lib/samagotchi/web/public/vendor/lit-html.js";
import { panelChipsTemplate, sessionBarPanels } from "../../../lib/samagotchi/web/public/plugin_panel.js";
import {
  ARCHIVED, createViewPanel, errorWords, lateSecretText, NOT_RUNNING, olderText, refusalView, START_TRIES, STARTING, STOPPED,
} from "../../../lib/samagotchi/web/public/view_panel.js";

const tick = () => new Promise((resolve) => setTimeout(resolve, 0));
const ROW = { key: "panel:participants/share", bundle: "participants", name: "share", slot: "session_bar", label: "participants · invite",
              title: "Participants", view: "/participants", version: "0.3.0", tip: "Invite someone", dot: null, dot_until: null,
              state: "ok", rev: 1 };
const INVITE = { label: "Invite", command: "/share", open: true, ask: [{ name: "name", placeholder: "Who (Alex)", required: true }] };
const LIST = { title: "Participants", body: "Nobody yet.", rows: [], actions: [INVITE] };
const LINK = { title: "Participants", secret: { text: "http://x/p/abc", label: "Alex's link" }, rows: [], actions: [] };
const refused = (code, body = {}) => Object.assign(new Error(body.detail || code), { code, body: { error: code, ...body } });

// A panel on session s1 over +row+, its asks answered by +answer(line, opts)+ (a value, a promise, or a throw).
function panelOn({ answer = () => ({ status: "ok", reply: LIST }), row = { ...ROW }, restart = async () => ({}) } = {}) {
  const el = document.createElement("div");
  document.body.appendChild(el);
  const asks = [];
  const toasts = [];
  const timers = [];
  let sid = "s1";
  const page = { row, asks, toasts, timers, restarts: [] };
  const panel = createViewPanel({
    el, session: () => sid, rowOf: (id) => (id === "participants/share" ? page.row : null),
    ask: async (id, line, opts) => { asks.push([id, line, opts]); return answer(line, opts); },
    restart: async (id) => { page.restarts.push(id); return restart(id); },
    toast: (text, action, options) => toasts.push({ text, action, options }),
    setTimer: (fn, ms) => { timers.push({ fn, ms }); return timers.length; }, clearTimer: () => {},
  });
  render(panelChipsTemplate(sessionBarPanels([row])), el);
  // This panel's own (a test may hold two panels at once: the newest is this one's).
  const pop = [...document.querySelectorAll("#viewPanelPopover")].at(-1);
  const open = async () => { el.querySelector(".panel-chip[data-view]").click(); await tick(); };
  const runTimers = async () => { const due = timers.splice(0); due.forEach((t) => t.fn()); await tick(); };
  const done = () => { panel.close(); el.remove(); pop.remove(); };
  return { ...page, page, panel, pop, el, open, runTimers, done, switchTo: (id) => { sid = id; } };
}

test("the words: each refusal its line and button; an older worker's codes the restart line", () => {
  assert.deepEqual(refusalView(refused("not_running"), ROW), { line: NOT_RUNNING, button: "start" });
  assert.deepEqual(refusalView(refused("not_running", { stopped: true }), ROW), { line: STOPPED, button: "start" });
  assert.deepEqual(refusalView(refused("starting"), ROW), { line: STARTING, button: "start", busy: true, retry: true });
  assert.deepEqual(refusalView(refused("session_archived"), ROW), { line: ARCHIVED, button: null });
  const older = "This session started before participants 0.3.0 was installed. Restart it to use this panel.";
  assert.equal(olderText("participants", "0.3.0"), older);
  assert.deepEqual(refusalView(refused("unknown_command"), ROW), { line: older, button: "restart" });
  assert.deepEqual(refusalView(refused("not_supported"), ROW), { line: older, button: "restart" });
  assert.deepEqual(refusalView(refused("owned_by_tui", { detail: "A terminal owns this session." }), ROW),
                   { line: "A terminal owns this session.", button: null });
  assert.equal(errorWords("/participants: A cap is dollars.", "/participants"), "A cap is dollars.");
  assert.equal(errorWords("Nope.", "/participants"), "Nope.");
  assert.match(lateSecretText("Alex's link", "0123456789"), /^Alex's link for 01234567 is ready/);
});

test("opening asks the view held with wake false, and draws its reply under the panel's title", async () => {
  const p = panelOn();
  await p.open();
  assert.deepEqual(p.asks, [["s1", "/participants", { held: true, wake: false }]]);
  assert.equal(p.pop.hidden, false);
  assert.equal(p.pop.getAttribute("aria-label"), "Participants");
  assert.equal(p.pop.querySelector(".ctx-pop-head strong").textContent, "Participants");
  assert.ok(p.pop.querySelector('form.pp-invite [placeholder="Who (Alex)"]'));
  p.done();
});

test("not running: the line and Start; Start asks without wake false and draws the reply", async () => {
  let live = false;
  const p = panelOn({ answer: (line, opts) => {
    if (!live && opts.wake === false) throw refused("not_running", { stopped: true });
    live = true;
    return { status: "ok", reply: LIST };
  } });
  await p.open();
  assert.equal(p.pop.querySelector(".pnl-line").textContent, STOPPED);
  const start = p.pop.querySelector(".pnl-foot .pnl-btn");
  assert.equal(start.textContent, "Start");
  start.click();
  assert.equal(p.pop.querySelector(".pnl-line").textContent, STARTING, "Starting… until it answers");
  assert.ok(p.pop.querySelector(".pnl-btn").disabled);
  await tick();
  assert.deepEqual(p.asks.at(-1), ["s1", "/participants", { held: true }]);
  assert.ok(p.pop.querySelector("form.pp-invite"));
  assert.ok(p.pop.querySelector(".pnl-line") === null);
  p.done();
});

test("starting: asked again each second, START_TRIES times, then the not-running line and Start", async () => {
  const p = panelOn({ answer: () => { throw refused("starting"); } });
  await p.open();
  assert.equal(p.pop.querySelector(".pnl-line").textContent, STARTING);
  assert.equal(p.timers[0].ms, 1000);
  for (let i = 0; i < START_TRIES; i += 1) await p.runTimers();
  assert.equal(p.asks.length, START_TRIES + 1);
  assert.equal(p.timers.length, 0);
  assert.equal(p.pop.querySelector(".pnl-line").textContent, NOT_RUNNING);
  assert.equal(p.pop.querySelector(".pnl-btn").textContent, "Start");
  p.done();
});

test("archived: its line, no button; an older worker (core's fallback answered): the restart line, Restart, then asked again", async () => {
  const archived = panelOn({ answer: () => { throw refused("session_archived"); } });
  await archived.open();
  assert.equal(archived.pop.querySelector(".pnl-line").textContent, ARCHIVED);
  assert.ok(archived.pop.querySelector(".pnl-btn") === null);
  archived.done();

  let restarted = false;
  const older = panelOn({ answer: () => (restarted ? { status: "ok", reply: LIST } : { status: "error", output: "install it", fallback: true }),
                          restart: async () => { restarted = true; } });
  await older.open();
  assert.equal(older.pop.querySelector(".pnl-line").textContent, olderText("participants", "0.3.0"));
  older.pop.querySelector(".pnl-btn").click();
  await tick();
  await tick();
  assert.deepEqual(older.restarts, ["s1"]);
  assert.ok(older.pop.querySelector("form.pp-invite"));
  older.done();
});

test("an action asks its command held (no wake false); its error outlines the field and keeps the form; an ok with no reply asks the view again", async () => {
  let shareAnswer = { status: "error", output: "/share: A name is needed.", field: "name" };
  const p = panelOn({ answer: (line) => (line === "/share" ? shareAnswer : { status: "ok", reply: LIST }) });
  await p.open();
  const form = p.pop.querySelector("form.pp-invite");
  form.querySelector("input").value = "Al";
  form.dispatchEvent(new window.Event("submit", { bubbles: true, cancelable: true }));
  await tick();
  await tick();
  assert.deepEqual(p.asks.at(-1), ["s1", "/share", { held: true, values: { name: "Al" } }]);
  assert.equal(p.pop.querySelector(".ctx-pop-error").textContent, "A name is needed.");
  assert.equal(p.pop.querySelector("form.pp-invite input").getAttribute("aria-invalid"), "true");
  assert.equal(p.pop.querySelector("form.pp-invite input").value, "Al", "the typed value stays");

  shareAnswer = { status: "ok", output: "" };
  p.pop.querySelector("form.pp-invite").dispatchEvent(new window.Event("submit", { bubbles: true, cancelable: true }));
  await tick();
  await tick();
  assert.deepEqual(p.asks.slice(-2).map((a) => a[1]), ["/share", "/participants"]);
  p.done();
});

test("a rev that moved since the ask began asks once more; never while a secret shows", async () => {
  const p = panelOn({ answer: (line) => (line === "/share" ? { status: "ok", reply: LINK } : { status: "ok", reply: LIST }) });
  await p.open();
  assert.equal(p.asks.length, 1);
  p.panel.read();
  assert.equal(p.asks.length, 1, "the same rev: no ask");
  p.page.row = { ...ROW, rev: 2 };
  p.panel.read();
  await tick();
  assert.equal(p.asks.length, 2, "a new rev: one more look");
  p.panel.read();
  assert.equal(p.asks.length, 2, "seen: no more");

  const form = p.pop.querySelector("form.pp-invite");
  form.querySelector("input").value = "Alex";
  form.dispatchEvent(new window.Event("submit", { bubbles: true, cancelable: true }));
  await tick();
  await tick();
  assert.equal(p.pop.querySelector(".pp-link input").value, "http://x/p/abc");
  // The bundle's own invite refreshes its panel: the link shown once stays.
  p.page.row = { ...ROW, rev: 3 };
  p.panel.read();
  await p.runTimers();
  assert.equal(p.asks.at(-1)[1], "/share");
  assert.equal(p.pop.querySelector(".pp-link input").value, "http://x/p/abc");
  p.done();
});

test("an answer for a panel since closed is dropped; a secret in it goes to a sticky toast with Copy", async () => {
  let release;
  const p = panelOn({ answer: (line) => (line === "/share" ? new Promise((resolve) => { release = resolve; }) : { status: "ok", reply: LIST }) });
  await p.open();
  const form = p.pop.querySelector("form.pp-invite");
  form.querySelector("input").value = "Alex";
  form.dispatchEvent(new window.Event("submit", { bubbles: true, cancelable: true }));
  await tick();
  p.panel.close();
  release({ status: "ok", reply: LINK });
  await tick();
  await tick();
  assert.equal(p.pop.hidden, true);
  assert.doesNotMatch(p.pop.innerHTML, /http/, "nothing of the link in the closed panel");
  assert.equal(p.toasts.length, 1);
  assert.match(p.toasts[0].text, /^Alex's link for s1 is ready/);
  assert.equal(p.toasts[0].action.label, "Copy link");
  assert.deepEqual(p.toasts[0].options, { sticky: true });
  assert.doesNotMatch(p.toasts[0].text, /http/, "the link itself is not in the toast's words");

  // A look answered after the panel closed (or another session opened): nothing drawn.
  let look;
  const q = panelOn({ answer: () => new Promise((resolve) => { look = resolve; }) });
  await q.open();
  q.switchTo("s2");
  look({ status: "ok", reply: LIST });
  await tick();
  assert.ok(q.pop.querySelector("form.pp-invite") === null);
  q.done();
  p.done();
});

// Held asks answer in any order. Each answer is drawn only when newer than the one drawn; a secret is never
// dropped, and only the owner's own action asked after it showed replaces it.
const deferred = () => {
  let resolve;
  const promise = new Promise((r) => { resolve = r; });
  return { promise, resolve };
};
const WITH_ROW = { title: "Participants", rows: [{ title: "Bo" }],
                   actions: [INVITE, { label: "Revoke", command: "/participants", values: { action: "revoke", who: "p_b" }, row: 0 }] };
const submitInvite = async (p, name = "Alex") => {
  const form = p.pop.querySelector("form.pp-invite");
  form.querySelector("input").value = name;
  form.dispatchEvent(new window.Event("submit", { bubbles: true, cancelable: true }));
  await tick();
};
const linkShown = (p) => p.pop.querySelector(".pp-link input")?.value ?? null;

test("a rev look out while the owner invites: the look's older answer never paints over the link", async () => {
  const pending = [];
  let first = true;
  const p = panelOn({ answer: (line) => {
    if (first) { first = false; return { status: "ok", reply: WITH_ROW }; }
    const d = deferred();
    pending.push({ line, d });
    return d.promise;
  } });
  await p.open();
  p.page.row = { ...ROW, rev: 2 };
  p.panel.read(); // the rev look goes out (a participant's turn ended)
  await submitInvite(p); // and the owner presses Invite meanwhile
  assert.deepEqual(pending.map((x) => x.line), ["/participants", "/share"]);
  pending[1].d.resolve({ status: "ok", reply: LINK }); // /share answers first
  await tick();
  await tick();
  assert.equal(linkShown(p), "http://x/p/abc");
  pending[0].d.resolve({ status: "ok", reply: WITH_ROW }); // then the older look
  await tick();
  await tick();
  assert.equal(linkShown(p), "http://x/p/abc", "the link shown once stays");
  p.done();
});

test("a row's Revoke pressed while Invite runs: in either order the link stays; a later action of the owner's replaces it", async () => {
  for (const order of [["/share", "revoke"], ["revoke", "/share"]]) {
    const pending = {};
    let first = true;
    const p = panelOn({ answer: (line, opts) => {
      if (first) { first = false; return { status: "ok", reply: WITH_ROW }; }
      const d = deferred();
      pending[opts.values?.action === "revoke" ? "revoke" : line] = d;
      return d.promise;
    } });
    await p.open();
    await submitInvite(p);
    p.pop.querySelector('[data-act="a1"]').click(); // Revoke Bo while Invite is out
    await tick();
    for (const key of order) {
      pending[key].resolve({ status: "ok", reply: key === "/share" ? LINK : { ...WITH_ROW, rows: [] } });
      await tick();
      await tick();
    }
    assert.equal(linkShown(p), "http://x/p/abc", `order ${order.join(" then ")}`);
    p.done();
  }
  // Revoke answers with no reply (only output) after the link showed: the look that follows it was pressed before
  // the link came, so it doesn't replace it either, nor does its refusal.
  for (const follow of [() => ({ status: "ok", reply: { ...WITH_ROW, rows: [] } }), () => { throw refused("not_running"); }]) {
    const pending = {};
    let calls = 0;
    const p = panelOn({ answer: (line, opts) => {
      calls += 1;
      if (calls === 1) return { status: "ok", reply: WITH_ROW };
      if (line === "/share" || opts.values?.action === "revoke") {
        const d = deferred();
        pending[line === "/share" ? "/share" : "revoke"] = d;
        return d.promise;
      }
      return follow();
    } });
    await p.open();
    await submitInvite(p);
    p.pop.querySelector('[data-act="a1"]').click();
    await tick();
    pending["/share"].resolve({ status: "ok", reply: LINK });
    await tick();
    await tick();
    pending.revoke.resolve({ status: "ok", output: "Revoked." });
    await tick();
    await tick();
    assert.equal(calls, 4, "the look after Revoke went out");
    assert.equal(linkShown(p), "http://x/p/abc", "a look after an action pressed before the link came");
    p.done();
  }
  // Asked after the link showed (Invite another): the owner's own newer action replaces it.
  let n = 0;
  const p = panelOn({ answer: (line) => {
    n += 1;
    if (n === 1) return { status: "ok", reply: LIST };
    if (line === "/share") return { status: "ok", reply: { ...LINK, actions: [{ label: "Invite another", command: "/participants" }] } };
    return { status: "ok", reply: LIST };
  } });
  await p.open();
  await submitInvite(p);
  await tick();
  assert.equal(linkShown(p), "http://x/p/abc");
  [...p.pop.querySelectorAll("button")].find((b) => b.textContent === "Invite another").click();
  await tick();
  await tick();
  assert.equal(linkShown(p), null);
  assert.ok(p.pop.querySelector("form.pp-invite"));
  p.done();
});

test("an ask left out by a closed visit doesn't hold back the next visit's rev look", async () => {
  let hold = null;
  let calls = 0;
  const p = panelOn({ answer: () => {
    calls += 1;
    if (calls === 1) { hold = deferred(); return hold.promise; }
    return { status: "ok", reply: LIST };
  } });
  await p.open(); // its look stays out
  p.panel.close();
  await p.open(); // a new visit: its look answers
  assert.ok(p.pop.querySelector("form.pp-invite"));
  p.page.row = { ...ROW, rev: 5 };
  p.panel.read();
  await tick();
  assert.equal(calls, 3, "the rev look went out though the first visit's ask is still out");
  hold.resolve({ status: "ok", reply: LINK });
  await tick();
  assert.equal(linkShown(p), null, "the closed visit's answer is dropped");
  p.done();
});

test("503 not_live right after Start is starting: asked again each second", async () => {
  let n = 0;
  const p = panelOn({ answer: (line, opts) => {
    n += 1;
    if (n === 1) throw refused("not_running");
    if (opts.wake !== false) throw refused("not_live");
    if (n === 3) throw refused("not_live");
    return { status: "ok", reply: LIST };
  } });
  await p.open();
  p.pop.querySelector(".pnl-btn").click();
  await tick();
  assert.equal(p.pop.querySelector(".pnl-line").textContent, STARTING);
  assert.equal(p.timers.at(-1).ms, 1000);
  await p.runTimers();
  assert.equal(p.pop.querySelector(".pnl-line").textContent, STARTING, "not_live again while it starts");
  await p.runTimers();
  assert.ok(p.pop.querySelector("form.pp-invite"));
  // Not after a Start: not_live is its own words.
  const q = panelOn({ answer: () => { throw refused("not_live", { detail: "The session is not live." }); } });
  await q.open();
  assert.equal(q.pop.querySelector(".pnl-line").textContent, "The session is not live.");
  q.done();
  p.done();
});

test("the worker went idle with a form half typed: the rev look's refusal leaves the reply and the typed value", async () => {
  let live = true;
  const p = panelOn({ answer: () => {
    if (!live) throw refused("not_running");
    return { status: "ok", reply: LIST };
  } });
  await p.open();
  p.pop.querySelector("form.pp-invite input").value = "Al";
  live = false;
  p.page.row = { ...ROW, rev: 0, label: "participants" }; // no worker: the row drops to rev 0
  p.panel.read();
  await tick();
  assert.equal(p.asks.length, 2);
  assert.ok(p.pop.querySelector(".pnl-line") === null);
  assert.equal(p.pop.querySelector("form.pp-invite input").value, "Al");
  p.done();
});
