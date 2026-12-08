// A bundle's view panel (a manifest's panels: entry with view: /command, docs/plugins.md Panels): the popover its
// chip opens shows that private command's answer, a reply drawn by reply_drawer.js. Opening asks the view (held, with
// wake: false: a look never starts a session); a button or a form in it runs its command (held, no wake: false: a
// submit may start the session) and the panel shows that command's reply; an ok answer with no reply asks the view
// again. The participants bundle's /participants is the first (its rows, Cap, Revoke, Invite and the link shown
// once): the page knows nothing of what the rows are.
//
// When the view can't answer, a line says why and offers the one step (the mock-up's section 2): not running or
// stopped (Start: the same ask, waking it), starting (asked again each second, START_TRIES times), archived (no
// button), a session that started before the bundle (Restart: the session's restart, then asked again), any other
// refusal in its own words.
//
// Held asks answer in any order (the worker runs private commands side by side): each ask is numbered and only an
// answer newer than the one drawn is drawn, but for a secret, which is never dropped. A reply that shows a secret is
// replaced only by the owner's own action asked after it showed (Invite another, a row's Cap or Revoke), never by a
// look or by an action pressed before it came. A look the rev asked for (a recheck) that is refused (the worker went
// idle) leaves a drawn reply as it is, with its typed values: the owner's next action starts the session anyway.
// 503 not_live right after a Start or Restart (a slow boot) is "starting" too.
//
// The panel shows the latest reply it got. Its row's rev (ctx.panels.refresh: Web::PluginPanelRows) is remembered as
// each ask begins: a rev other than that one, seen when an answer is drawn or at a read of …/context, asks the view once
// more, unless the reply shows a secret (the bundle's own invite comes back as a refresh: it must not wipe the link
// shown once). A refresh keeps an open form and what is typed in it (the drawer). An answer for a panel since closed,
// or for another session, is dropped; one carrying a secret goes to a toast that stays, with Copy.
//
// A module of its own: the page's modules are cached at unversioned URLs (docs/internals/web-frontend.md).

import { html, nothing, render } from "./vendor/lit-html.js";
import { createChipPopover } from "./chip_popover.js";
import { createReplyDrawer, SHOWN_ONCE } from "./reply_drawer.js";

export const NOT_RUNNING = "This session is not running. Start it to use this panel.";
export const STOPPED = "You stopped this session. Start it to use this panel.";
export const STARTING = "Starting…";
export const ARCHIVED = "This session is archived: unarchive it to use this panel.";
// A session starting: asked again this often, this many times, then the not-running line.
export const START_EVERY_MS = 1000;
export const START_TRIES = 10;

// The line for a session whose worker has no command of the view's name, or only core's fallback of it.
export function olderText(bundle, version) {
  return `This session started before ${bundle}${version ? ` ${version}` : ""} was installed. Restart it to use this panel.`;
}

// The codes of a worker that lacks the command: an older chi's (400, which chi web may answer as 501).
const OLDER = new Set(["unknown_command", "not_supported"]);

// What the panel shows for an ask refused before any answer (+error+: data.js api's Error: .code, .status,
// .body): {line, button: "start" | "restart" | null, busy, retry (starting: ask again)}.
export function refusalView(error, row) {
  const code = error?.code;
  if (code === "not_running") return { line: error.body?.stopped ? STOPPED : NOT_RUNNING, button: "start" };
  if (code === "starting") return { line: STARTING, button: "start", busy: true, retry: true };
  if (code === "session_archived") return { line: ARCHIVED, button: null };
  if (OLDER.has(code)) return { line: olderText(row?.bundle, row?.version), button: "restart" };
  return { line: error?.message || String(error), button: null };
}

// The toast for a secret whose panel closed before its answer came (today's late invite, for any secret).
export function lateSecretText(label, sessionId) {
  return `${label} for ${String(sessionId).slice(0, 8)} is ready (the panel closed before it came); it shows only once.`;
}

// An answer's error words without the command's own name ("/participants: A cap is…"): the panel names it already.
export function errorWords(output, command) {
  const text = String(output || "");
  return command && text.startsWith(`${command}: `) ? text.slice(command.length + 2) : text;
}

const titleOf = (row) => row?.title || row?.label || row?.name || "";

// A line in the panel: the head as a reply's, the words, and its one button.
export function lineTemplate(title, view = {}) {
  const label = view.button === "restart" ? "Restart" : "Start";
  return html`<div class="ctx-pop-head"><strong>${title}</strong><span class="ctx-pop-kind">this session</span
    ><button type="button" class="ctx-pop-close" data-act="close" aria-label="Close">×</button></div>${
    view.line ? html`<p class="pnl-line" role="status">${view.line}</p>` : nothing}${view.button
    ? html`<div class="pnl-foot"><button type="button" class="pnl-btn" data-act=${view.button} ?disabled=${!!view.busy}>${label}</button></div>`
    : nothing}`;
}

// el: #infoText (where the chips are drawn); session(): the open session's id; rowOf(id): the view panel's row
// (Web::PluginPanelRows: {bundle, name, title, label, view, version, rev}) by its "<bundle>/<name>", null when gone;
// ask(id, line, {held, values, wake}) → the held answer (data.js sendCommand); restart(id): the session's restart;
// toast(text, action, {sticky}). setTimer/clearTimer: the starting retries' clock (tests pass their own).
// @return {read, close, isOpen}
export function createViewPanel({ el, session, rowOf, ask, restart, toast = () => {}, setTimer = (fn, ms) => setTimeout(fn, ms),
                                  clearTimer = (t) => clearTimeout(t), doc = document, win = window }) {
  // The open panel's row id, null when closed; a line shown in place of a reply (null: the reply, or nothing yet).
  let openId = null;
  let line = null;
  // Bumped by each close: an answer for a panel since closed is dropped.
  let visit = 0;
  // The row's rev as the last ask began, this visit's asks in flight, and the starting retries; woke: a Start or
  // Restart is under way (not_live then means starting).
  let askedRev = 0;
  let inFlight = 0;
  let timer = null;
  let tries = 0;
  let woke = false;
  // Every ask's number (seq), the newest answer's drawn (drawnSeq), and seq as a reply with a secret was drawn
  // (secretAt; null: none shows).
  let seq = 0;
  let drawnSeq = 0;
  let secretAt = null;

  const row = () => (openId ? rowOf(openId) : null);
  const revOf = (r) => Number(r?.rev) || 0;
  const ticket = () => ({ id: session(), visit });
  const still = (t) => t.id === session() && t.visit === visit && shell.isOpen();
  const stopTimer = () => {
    if (timer !== null) clearTimer(timer);
    timer = null;
  };

  const shell = createChipPopover({
    id: "viewPanelPopover", className: "ctx-popover participants-popover", width: 380, el, anchor: ".panel-chip[data-view]",
    sheet: true, doc, win, session,
    summary: (anchor) => (session() ? rowOf(anchor ? anchor.dataset.panel : openId) : null),
    show: (r, opening) => (opening ? opened(r) : paint()),
    onClose: () => {
      visit += 1;
      openId = null;
      line = null;
      tries = 0;
      inFlight = 0;
      woke = false;
      drawnSeq = seq;
      secretAt = null;
      stopTimer();
      drawer.reset();
    },
    onSubmit: (form) => drawer.submit(form),
    onAct: (name) => {
      if (name === "start") return start();
      if (name === "restart") return restartIt();
      return drawer.act(name);
    },
  });
  const drawer = createReplyDrawer({ shell, onAction: (action, values) => perform(action, values), toast, win });

  function paint() {
    const r = row();
    if (!r) return;
    if (line || !drawer.reply()) {
      render(lineTemplate(titleOf(r), line || {}), shell.pop);
      shell.replace?.();
      return;
    }
    drawer.draw(drawer.reply(), { title: titleOf(r) });
  }

  function opened(r) {
    openId = `${r.bundle}/${r.name}`;
    shell.pop.setAttribute("aria-label", titleOf(r));
    line = null;
    tries = 0;
    drawer.reset();
    paint();
    look();
  }

  // Whether a shown secret may go: only for the owner's own action pressed (+pressed+: its ask's number) after it
  // showed.
  function secretMayGo(pressed) {
    const shownSecret = !line && !!drawer.reply()?.secret;
    return !shownSecret || (pressed !== null && secretAt !== null && pressed > secretAt);
  }

  // Whether ask +n+'s +reply+ may be drawn: newer than the one drawn (a secret always), and never over a shown
  // secret but as secretMayGo.
  function accepts(n, reply, pressed) {
    const secret = !!reply?.secret;
    if (n < drawnSeq && !secret) return false;
    return secret || secretMayGo(pressed);
  }

  function drew(n, reply) {
    drawnSeq = Math.max(drawnSeq, n);
    secretAt = reply?.secret ? seq : null;
  }

  // Ask the view; +wake+: Start's (the session is started for it); +recheck+: the rev asked for it; +pressed+: the
  // number of the owner's action it follows (its answer had no reply), null for none.
  async function look({ wake = false, recheck: fromRev = false, pressed = null } = {}) {
    const r = row();
    if (!r) return;
    const t = ticket();
    const n = ++seq;
    askedRev = revOf(r);
    inFlight += 1;
    let answer = null;
    let failed = null;
    try {
      answer = await ask(t.id, r.view, wake ? { held: true } : { held: true, wake: false });
    } catch (err) {
      failed = err;
    } finally {
      if (t.visit === visit) inFlight -= 1;
    }
    if (!still(t)) return;
    shown(answer, failed, { n, fromRev, pressed });
  }

  function shown(answer, failed, { n, fromRev, pressed }) {
    const r = row();
    if (!r) return;
    if (failed) {
      if (n < drawnSeq || !secretMayGo(pressed)) return;
      // A recheck refused (the worker went idle, or is starting): the drawn reply and its typed values stay.
      if (fromRev && !line && drawer.reply()) return;
      drawnSeq = n;
      line = failed?.code === "not_live" && woke ? { line: STARTING, button: "start", busy: true, retry: true } : refusalView(failed, r);
      if (line.retry) return starting();
      tries = 0;
      woke = false;
      return paint();
    }
    const reply = answer?.reply || null;
    if (!accepts(n, reply, pressed)) return;
    tries = 0;
    woke = false;
    stopTimer();
    drawnSeq = Math.max(drawnSeq, n);
    if (answer?.fallback) {
      line = { line: olderText(r.bundle, r.version), button: "restart" };
      return paint();
    }
    if (answer?.status === "error") {
      line = { line: errorWords(answer.output, r.view), button: null };
      return paint();
    }
    line = null;
    const drawn = reply || { title: titleOf(r), body: answer?.output || "" };
    drew(n, drawn);
    drawer.draw(drawn, { title: titleOf(r) });
    recheck();
  }

  // 409 starting: "Starting…", asked again each second, then the not-running line and Start.
  function starting() {
    if (tries >= START_TRIES) {
      tries = 0;
      woke = false;
      line = { line: NOT_RUNNING, button: "start" };
      return paint();
    }
    tries += 1;
    paint();
    stopTimer();
    timer = setTimer(() => {
      timer = null;
      look();
    }, START_EVERY_MS);
    return undefined;
  }

  function start() {
    stopTimer();
    tries = 0;
    woke = true;
    line = { line: STARTING, button: "start", busy: true };
    paint();
    return look({ wake: true });
  }

  async function restartIt() {
    const t = ticket();
    const pressed = ++seq;
    stopTimer();
    woke = true;
    line = { line: STARTING, button: "restart", busy: true };
    paint();
    try {
      await restart(t.id);
    } catch (err) {
      if (!still(t)) return;
      line = { line: err?.message || String(err), button: "restart" };
      paint();
      return;
    }
    if (!still(t)) return;
    tries = 0;
    look({ pressed });
  }

  // The drawer's action: its command with the form's values, held. → {reply}, {error, field}, or null (the panel
  // shows something else now: a line, the view asked again, or it closed).
  async function perform(action, values) {
    const r = row();
    const t = ticket();
    const n = ++seq;
    askedRev = revOf(r);
    inFlight += 1;
    let answer;
    try {
      answer = await ask(t.id, action.command, { held: true, values });
    } catch (err) {
      if (!still(t)) return null;
      if (err?.code === "session_archived" || OLDER.has(err?.code)) {
        line = refusalView(err, r);
        paint();
        return null;
      }
      return { error: err?.message || String(err) };
    } finally {
      if (t.visit === visit) inFlight -= 1;
    }
    if (!still(t)) {
      late(t, answer);
      return null;
    }
    if (answer?.fallback) {
      line = { line: olderText(r.bundle, r.version), button: "restart" };
      paint();
      return null;
    }
    if (answer?.status === "error") return { error: errorWords(answer.output, action.command), field: answer.field || null };
    if (answer?.reply) {
      // Older than the one drawn, or over a secret it may not replace: the drawer keeps the reply it shows.
      if (!accepts(n, answer.reply, n)) return line ? null : { reply: drawer.reply() };
      drew(n, answer.reply);
      // Drawn by the drawer once this returns; a rev that moved meanwhile asks again after that (never over a secret).
      if (!answer.reply.secret) setTimer(recheck, 0);
      return { reply: answer.reply };
    }
    look({ pressed: n });
    return null;
  }

  // A secret whose panel closed before it came: a toast that stays, with Copy (a failed copy shows it to select).
  function late(t, answer) {
    const secret = answer?.reply?.secret;
    if (!secret?.text) return;
    const label = secret.label || SHOWN_ONCE;
    const copy = async () => {
      try {
        await win.navigator.clipboard.writeText(secret.text);
        toast(`${label} copied`);
      } catch {
        toast(`${label}: ${secret.text}`, null, { sticky: true });
      }
    };
    const copyLabel = /^https?:\/\//i.test(secret.text) ? "Copy link" : "Copy";
    toast(lateSecretText(label, t.id), { label: copyLabel, run: copy }, { sticky: true });
  }

  // The row's rev moved since the last ask began: ask once more, unless an ask is out (its answer checks), a
  // retry is due, or a secret shows.
  function recheck() {
    const r = row();
    if (!r || !shell.isOpen() || inFlight > 0 || timer !== null) return;
    if (!line && drawer.reply()?.secret) return;
    if (revOf(r) !== askedRev) look({ recheck: true });
  }

  return {
    // A read of …/context (the rows may have moved): an open panel redraws its head, or closes when its row is
    // gone, and asks again on a new rev.
    read() {
      if (!shell.isOpen()) return;
      shell.refresh();
      recheck();
    },
    close: () => shell.close(),
    isOpen: () => shell.isOpen(),
  };
}
