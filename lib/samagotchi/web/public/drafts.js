// The composer's drafts: one per session window ("" the start page, else
// the session's id), and the one writer of the message box (#prompt) and its
// image chips. Every write of text or chips into the composer comes through
// here, by the key of the draft it is for: a pick, a quote, a failed turn's
// line back, the send's ack, a recalled history entry, a / pick. The ESLint
// block samagotchi/prompt-writes (eslint.config.js) keeps the other modules
// off #prompt's value and the mount's setChips.
//
// The box and the mount's chips are the draft on view (+painted+): the
// truth for it, read and written in place. The other drafts are kept here
// ({text, chips}, per tab). show(key) swaps them (session_view.js
// forgetSession, and app.js at boot): the outgoing draft is taken from the
// box and saved, the next one painted. A draft's text is saved in this
// browser on every write and input (session_prefs.js, COMPOSER_DRAFT:
// <key>:<session>, swept with the view settings; the start page's under
// START_DRAFT, one per browser): a reload or the Home Screen app's
// relaunch finds it. Chips live in memory only (a reload loses them); a
// chip's preview is freed on its ×, at its send, or when its draft is
// dropped, never on a swap.
//
// Sending a line: sending(key, line, what) gives it an id, writes it down
// (unanswered.js) and leaves it out of the draft's saved copy (restore.js
// composerAfterAck) until settle: after a reload or an iOS kill the line is in
// one of the two, never in both. A send the page's end cut leaves it as it is,
// for the next load (resend.js). The id stays with the text of a send that
// failed, saved beside it (DRAFT_ID), until chi web takes it: Enter again, or
// after a reload, is the same send to chi. Any edit, a move to another draft
// and an answered send drop it: the same words are a new line then. A line that
// failed after its draft became another text comes back into it (bringBack).
// A private command's text (/callback CODE: private_line.js) is in the box
// only, never saved: a reload loses it, a switch of sessions doesn't.
//
// deps: +promptEl+ the message box; +view+ the mounted composer
// (composer_mount.js: chips(), setChips(list, {revoke}), resetHistory(), leaveHistory());
// +fit()+ its height; +shownKey()+ the key of the window on view; +reveal+:
// {openForVisit(), focusPrompt()} the composer's (composer_grip.js), for a
// write that must be seen; +revoke(src)+ frees a chip's preview; +leaving+:
// page_leaving.js's; +commands()+ the open session's (a private one's line
// is never stored); +say(text)+: a notice; +who+: unanswered.js's; +rearm({verify, revise})+ arms
// what a line of an earlier page was sent with, as its draft shows.
//
// @return {text(key), chips(key), has(key), setText(key, text, opts),
//   putBack(key, text), clear(key), putChips(key, list), move(from, to),
//   handOver(from, to, opener), follow(from, to), drop(key), show(key),
//   syncFromView(), uploading(key, line, what), sending(key, line, what),
//   settle(key, line, error, {back}), giveBack(key, entry, chips, {renew}), waiting(key),
//   commandsRead(), hidden(line), ownText(key)}
// A module of its own: new exports go in new modules (web-frontend.md).
import { continueTask } from "./continue_line.js";
import { COMPOSER_DRAFT, START_DRAFT } from "./draft_keys.js";
import { NOT_KEPT } from "./failed_send.js";
import { DRAFT_ID } from "./draft_id_key.js";
import { privateLine } from "./private_line.js";
import { forget as forgetPref, read as readPref, write as writePref } from "./session_prefs.js";
import { readStored, removeStored, writeStored } from "./storage.js";
import { composerAfterAck, restoreInto } from "./restore.js";
import { forgetUnanswered, fresh, isUnanswered, keepUnanswered, newSendId, unanswered } from "./unanswered.js";

// What an id stands for, as chi web's digest (KnownInput.digest): the text sent,
// the images' files and the Verify or Revise.
function signature(send, { images = [], verify = null, revises = null } = {}) {
  return JSON.stringify([String(send).trim(), (images ?? []).map((i) => i.file), verify, revises]);
}

// Whether +text+ still has +line+ as the person sent it: it begins with it (they
// typed on), or has it on lines of its own. "yes" in "say yes to it" is another text's.
function holds(text, line) {
  const typed = text.trim();
  if (typed.startsWith(line) && !/^[\p{L}\p{N}\p{M}]/u.test(typed.slice(line.length))) return true;
  for (let at = typed.indexOf(line); at >= 0; at = typed.indexOf(line, at + 1)) {
    if (/(^|\n)[ \t]*$/.test(typed.slice(0, at)) && /^[ \t]*(\n|$)/.test(typed.slice(at + line.length))) return true;
  }
  return false;
}

export function createDrafts({
  promptEl, view, fit = () => {}, shownKey = () => "", reveal = {},
  revoke = (src) => URL.revokeObjectURL(src), leaving = { soon: () => false },
  commands = () => [], who = "owner", rearm = () => {}, say = () => {},
}) {
  // The drafts not on view, by key: {text, chips, sent, base} (+sent+: the
  // line in flight, left out of the saved copy; +base+: the text this tab
  // last read, painted or saved for the key, so a switch saves only what this
  // tab changed: another tab may have saved a newer text since; +mark+: the id
  // its text was sent with, null: none: {id, text, sig, armed}; +secret+: it
  // is never saved, as its line may be a private command's).
  const kept = new Map();
  // The draft the box and the chips show; null until the first show (boot).
  let painted = null;

  function stored(key) {
    return (key ? readPref(COMPOSER_DRAFT, key, "") : readStored(START_DRAFT, "")) ?? "";
  }

  function forgetStored(key) {
    if (key) forgetPref(COMPOSER_DRAFT, key);
    else removeStored(START_DRAFT);
  }

  // Whether +line+ is a private command's: by every private name this tab has
  // seen in any session's commands (the draft may be another session's than
  // the open one, whose commands commands() has), and chi's own.
  const privates = new Map();
  function hidden(line) {
    for (const c of commands() ?? []) if (c?.private) privates.set(c.name, c);
    return privateLine(line, [...privates.values()]);
  }

  // The id saved beside +key+'s text, when it is that text's.
  function storedMark(key, text) {
    if (!key) return null;
    try {
      const mark = JSON.parse(readPref(DRAFT_ID, key) ?? "null");
      return typeof mark?.id === "string" && mark.text === text.trim() ? mark : null;
    } catch (_) {
      return null;
    }
  }

  // +key+'s entry, its text read from storage the first time this tab sees it.
  function entry(key) {
    let e = kept.get(key);
    if (!e) {
      e = { text: stored(key), chips: [], sent: null, mark: null };
      e.base = e.text;
      // An older page saved it.
      if (hidden(e.text)) forgetStored(key);
      e.mark = storedMark(key, e.text);
      // Of an earlier page: what was armed with it isn't on this one yet.
      e.rearm = e.mark?.armed ?? null;
      kept.set(key, e);
    }
    return e;
  }

  function paint(key) {
    const e = entry(key);
    promptEl.value = e.text;
    e.base = e.text;
    view.setChips(e.chips.slice(), { revoke: false });
    fit();
    view.resetHistory?.();
    if (e.rearm) rearm(e.rearm);
    e.rearm = null;
  }

  // The box's draft back into its entry (a copy: the mount changes its list in place).
  function flush() {
    const e = entry(painted);
    e.text = promptEl.value;
    e.chips = view.chips().slice();
  }

  // +key+'s text as saved: empty (white space only) is no key at all. Its id
  // goes once it isn't the text it was sent with. A private text is saved as none.
  function save(key) {
    const e = entry(key);
    const current = key === painted ? promptEl.value : e.text;
    e.base = current;
    if (e.mark && e.mark.text !== current.trim()) dropMark(key, e);
    const secret = hidden(current);
    if (key) {
      if (e.mark && !e.mark.secret && !secret && !e.sent) writePref(DRAFT_ID, key, JSON.stringify(e.mark));
      else forgetPref(DRAFT_ID, key);
    }
    const text = e.sent ? composerAfterAck({ sent: e.sent, current }) : current;
    if (!text.trim() || secret) forgetStored(key);
    else if (key) writePref(COMPOSER_DRAFT, key, text);
    else writeStored(START_DRAFT, text);
  }

  // The draft's text isn't what it was sent as any more: its id goes, and with
  // it a cut send's entry on a page that stayed.
  function dropMark(key, e) {
    if (e.mark && !inFlight(key)) forgetUnanswered(e.mark.id);
    e.mark = null;
  }

  function caretToEnd() {
    const end = promptEl.value.length;
    promptEl.setSelectionRange?.(end, end);
    promptEl.scrollTop = promptEl.scrollHeight;
  }

  function freePreviews(list, keep = []) {
    for (const c of list) if (c.file && c.src && !keep.includes(c)) revoke(c.src);
  }

  function text(key = shownKey()) {
    return key === painted ? promptEl.value : entry(key).text;
  }

  function chips(key = shownKey()) {
    return key === painted ? view.chips() : entry(key).chips;
  }

  // Whether +key+'s draft holds anything: text or a chip.
  function has(key = shownKey()) {
    return !!(text(key).trim() || chips(key).length);
  }

  // +key+'s text becomes +value+, saved. On view only: +reveal+ opens the
  // composer for this visit first, +focus+ gives the box the focus,
  // +caretEnd+ puts the caret at the end.
  function setText(key, value, { reveal: open = false, focus = false, caretEnd = false } = {}) {
    const next = String(value ?? "");
    if (key === painted) {
      if (open) reveal.openForVisit?.();
      promptEl.value = next;
      fit();
      if (focus) reveal.focusPrompt?.();
      if (caretEnd) caretToEnd();
    } else {
      entry(key).text = next;
    }
    save(key);
  }

  // +text+ into +key+'s draft when it is empty, never over one: "shown" (on
  // view: the composer opens, the box takes the focus), "stored", or false.
  function putBack(key, text) {
    if (has(key)) return false;
    const shown = key === painted;
    setText(key, text, { reveal: shown, focus: shown });
    return shown ? "shown" : "stored";
  }

  // +key+'s text emptied; its chips stay.
  function clear(key) {
    setText(key, "");
  }

  // +key+'s chips become +list+ (a chip left out frees its preview).
  function putChips(key, list) {
    if (key === painted) {
      view.setChips(list);
      return;
    }
    const e = entry(key);
    freePreviews(e.chips, list);
    e.chips = list.slice();
  }

  // An older prompt on view (↑) isn't the draft: the person's own text back in
  // the box, before a write that isn't theirs. +unlessBlank+: with none of their
  // own, the prompt they picked is it.
  function ownText(key, { unlessBlank = false } = {}) {
    if (key !== painted) return;
    const shown = promptEl.value;
    const own = view.leaveHistory?.() ?? shown;
    if (own === shown || (unlessBlank && !own.trim())) return;
    setText(key, own, { caretEnd: true });
  }

  // +line+ under what +key+'s draft holds, or alone in an empty one. On view the
  // caret stays where the person types, on an empty last line too.
  function putUnder(key, line) {
    const typed = text(key);
    if (key !== painted || !typed.trim() || !line) return setText(key, restoreInto(line, typed));
    const { selectionStart, selectionEnd, selectionDirection, scrollTop } = promptEl;
    const next = `${typed}\n${line}`;
    insertAtEnd(`\n${line}`);
    if (promptEl.value !== next) promptEl.value = next;
    promptEl.setSelectionRange?.(selectionStart, selectionEnd, selectionDirection);
    promptEl.scrollTop = scrollTop;
    fit();
    save(key);
  }

  // As typed into the focused box, so that Cmd+Z still works (a set value ends
  // its undo). Its input event isn't the person's: no listener gets it.
  function insertAtEnd(words) {
    const doc = promptEl.ownerDocument;
    if (doc.activeElement !== promptEl || !doc.execCommand) return;
    const hush = (e) => e.stopImmediatePropagation();
    doc.addEventListener("input", hush, true);
    promptEl.setSelectionRange(promptEl.value.length, promptEl.value.length);
    doc.execCommand("insertText", false, words);
    doc.removeEventListener("input", hush, true);
  }

  // Empties +key+'s draft in place (its previews kept: they moved to +to+). A line
  // on its way that it holds went along; another one goes there if it fails.
  function empty(key, to) {
    const e = entry(key);
    for (const flight of flights.values()) {
      if (flight.home !== key) continue;
      flight.home = to;
      if (flight.text && holds(text(key), flight.text)) flight.carried = true;
    }
    e.sent = null;
    dropMark(key, e);
    if (key === painted) {
      promptEl.value = "";
      view.setChips([], { revoke: false });
      fit();
    } else {
      e.text = "";
      e.chips = [];
    }
    save(key);
  }

  // +from+'s draft goes to +to+: into an empty one as it is, else its text
  // under +to+'s and its chips after them. +from+ is emptied, its saved copy
  // gone. A private text never goes under another, where it would be saved: it
  // is dropped, with a notice.
  // @return "lost" when it was dropped, else null
  function move(from, to) {
    if (from === to) return null;
    ownText(from, { unlessBlank: true });
    ownText(to, { unlessBlank: true });
    const movedText = text(from);
    const movedChips = chips(from).slice();
    empty(from, to);
    const outcome = moveText(movedText, movedChips, to);
    // The failed ones that waited there go under it.
    for (const flight of late) {
      if (flight.home !== from) continue;
      late.delete(flight);
      flight.home = to;
      if (bringBack(flight) === "lost") say(NOT_KEPT);
    }
    return outcome;
  }

  function moveText(movedText, movedChips, to) {
    const lost = hidden(movedText) && !!text(to).trim();
    if (lost) say(NOT_KEPT);
    const line = lost ? "" : movedText;
    const outcome = lost ? "lost" : null;
    if (!line.trim() && !movedChips.length) return outcome;
    const had = has(to);
    const nextChips = had ? chips(to).concat(movedChips) : movedChips;
    entry(to).mark = null;
    if (to === painted) view.setChips(nextChips, { revoke: false });
    else entry(to).chips = nextChips;
    putUnder(to, line);
    return outcome;
  }

  // Continue →: +from+'s draft goes to the next link +to+ (text or chips:
  // the whole draft, from emptied); an empty one leaves +to+ the +opener+
  // (none: nothing). A link with a draft of its own (one continued already)
  // keeps it; one that holds +from+'s very text (another tab's follow moved
  // it first: images stay in the tab that added them) takes +from+'s chips
  // too, and +from+ empties. A /continue in it was this very continue (or is
  // one it no longer needs): its TASK goes alone, or it would continue the
  // new link at the next Enter.
  function handOver(from, to, opener = null) {
    ownText(from, { unlessBlank: true });
    const task = continueTask(text(from));
    if (task !== null) setText(from, task);
    ownText(to, { unlessBlank: true });
    if (has(to)) {
      const moved = text(from).trim();
      if (moved && text(to).trim() === moved) {
        if (chips(from).length) putChips(to, chips(to).concat(chips(from)));
        empty(from, to);
      }
      return;
    }
    if (has(from)) move(from, to);
    else if (opener) setText(to, opener);
  }

  // A continue made elsewhere (draft_follow.js): +from+'s draft to +to+ as
  // handOver, no opener, +from+'s text first read again from storage when
  // this tab hasn't changed it since it last read it: another tab may have
  // typed on (or moved it: then nothing moves from here). A line on its way
  // from it stays until its answer; the next follow finds what is left.
  function follow(from, to) {
    const e = kept.get(from);
    if (inFlight(from)) return;
    if (from !== painted && e && e.text === e.base && !hidden(e.text)) {
      e.text = stored(from);
      e.base = e.text;
    }
    handOver(from, to, null);
  }

  // +key+'s draft forgotten, here and in storage (its session was deleted):
  // its previews freed, and its lines on their way never come back.
  function drop(key) {
    for (const [name, flight] of [...flights, ...late.entries()]) {
      if (flight.key !== key) continue;
      flights.delete(name);
      late.delete(flight);
      if (flight.id) forgetUnanswered(flight.id);
    }
    freePreviews(chips(key));
    if (key === painted) {
      promptEl.value = "";
      view.setChips([], { revoke: false });
      fit();
    }
    kept.delete(key);
    forgetStored(key);
    if (key) forgetPref(DRAFT_ID, key);
  }

  // The window +key+ on view: the box and the chips swap to its draft. The
  // same key again changes nothing.
  function show(key) {
    if (key === painted) return;
    if (painted !== null) {
      ownText(painted, { unlessBlank: true });
      flush();
      // A pure switch writes nothing: only text this tab changed is saved.
      if (entry(painted).text !== entry(painted).base) save(painted);
    }
    painted = key;
    paint(key);
  }

  // A session's commands came (its read, a /reload): a private one's text saved
  // before its name was known goes, from each draft this tab has read. A draft
  // it never opened stays till its session is opened or its settings are swept.
  function commandsRead() {
    for (const key of kept.keys()) {
      if (!hidden(stored(key))) continue;
      forgetStored(key);
      if (key) forgetPref(DRAFT_ID, key);
    }
  }

  // The box's input: saved as the draft on view.
  function syncFromView() {
    if (painted !== null) save(painted);
  }

  // The sends without an answer, by draft and line: {key, id (null: its images
  // still go up), text (the draft's, "" for images alone), mark (the draft's once
  // it is that line again), secret, unsure (sending's), written (unanswered.js has it), carried
  // (it moved to another draft with the text), home (the draft it comes back to:
  // +key+, or the one that took +key+'s text), sig, renew (chi is done with its id)}.
  const flights = new Map();
  // The failed ones whose draft is another line on its way now (settle).
  const late = new Set();
  const flightId = (key, line) => `${key} ${line}`;
  const inFlight = (key) => [...flights.values()].some((flight) => flight.key === key);

  // +line+'s images go up first: from here on a failure brings the line back.
  function uploading(key, line, { typed = true } = {}) {
    const draft = typed ? line : "";
    const mark = text(key).trim() === draft ? entry(key).mark : null;
    flights.set(flightId(key, line), { key, home: key, id: null, text: draft, mark, secret: hidden(line) });
  }

  // +line+ (+key+'s draft as it was at Enter) goes to chi web now as +send+,
  // a "turn" or a "command" (+kind+), with +request+'s other fields; +typed+
  // false: the placeholders of images alone, no text of the box; +revise+: the
  // armed chip ({turn_id, label}) of +request+'s revises.
  // @return its send_id: the last one's when the draft's text and what goes
  //   with it are what that send had
  function sending(key, line, { kind = "turn", send = line, request = {}, typed = true, revise = null } = {}) {
    const e = entry(key);
    const sig = signature(send, request);
    const draft = typed ? line : "";
    const named = [line, send];
    const secret = named.some(hidden);
    // A session whose commands this page hasn't read: a bundle's private one can't be told.
    const unsure = !secret && named.some((words) => String(words).trim().startsWith("/")) && (key !== painted || !commands()?.length);
    const own = text(key).trim() === draft; // else typed on while a session was made
    // A failed one that still waits (settle), typed and sent again: that send.
    const again = [...late].find((flight) => flight.home === key && flight.text === draft && (!flight.id || flight.mark.sig === sig));
    if (again) {
      late.delete(again);
      if (again.renew) forgetUnanswered(again.id);
    }
    const id = again && !again.renew && again.mark?.sig === sig ? again.mark.id : own && e.mark?.sig === sig ? e.mark.id : newSendId();
    const armed = request.verify || revise ? { verify: request.verify ?? null, revise } : null;
    const mark = { id, text: draft, sig, armed, ...(secret || unsure ? { secret: true } : {}) };
    if (own) e.mark = mark;
    // One that couldn't be written down stays in the saved copy; a private one is in neither.
    const written = !secret && !unsure &&
      keepUnanswered({ id, session: key, who, kind, send, request: { ...request, ...(revise ? { revise } : {}) }, line: draft, at: Date.now() });
    const { carried = false, home = key } = flights.get(flightId(key, line)) ?? {};
    flights.set(flightId(key, line), { key, home, id, text: draft, mark, secret, unsure, written, carried });
    e.sent = secret || written ? line : null;
    save(key);
    return id;
  }

  // The send of +line+ is over: answered (no +error+; its id is done), or
  // failed: the line is the draft's again, with its id. +back+: answered that it
  // didn't get through (known_send.js), so it comes back for a new id. One cut by
  // the page's end stays as it is, written down and out of the saved copy: chi web
  // may go on with it, and the next load asks (Safari cuts the request before
  // pagehide, Chromium after it: page_leaving.js).
  // A failed one whose draft is another line on its way waits for that one's
  // end: under it, it would keep the ack from emptying the box. Its entry
  // stays till then, so a reload has it.
  // @return for a failed one what bringBack did, or "later"; "gone" for one
  //   that isn't on its way (its draft was dropped, or a second call); else null
  function settle(key, line, error = null, { back = false } = {}) {
    const flight = flights.get(flightId(key, line));
    if (!flight) return "gone";
    flights.delete(flightId(key, line));
    if (error && !error.status && leaving.soon()) return null;
    const e = entry(key);
    if (e.sent === line) e.sent = null;
    // Refused as another line's: a new one, or Enter would never send it.
    flight.renew = back || error?.code === "enqueued_id_conflict";
    const failed = !!error || back;
    if (!failed) {
      forgetUnanswered(flight.id);
      if (e.mark?.id === flight.id) e.mark = null;
    }
    if (failed || [...late].some((one) => one.key === key)) ownText(flight.home);
    const now = text(key).trim();
    const busy = now !== "" && [...flights.values()].some((other) => other.key === key && other.text === now);
    let outcome = null;
    if (!busy) {
      for (const one of late) {
        if (one.key !== key) continue;
        late.delete(one);
        bringBack(one);
      }
    }
    if (failed && busy && !mayBePrivate(flight) && now !== flight.text) {
      late.add(flight);
      outcome = "later";
    } else if (failed) outcome = bringBack(flight);
    save(key);
    return outcome;
  }

  // An unsure line is told once its session is on view with its commands read.
  function mayBePrivate({ home: key, text: line, secret, unsure }) {
    return secret || hidden(line) || (!!unsure && (key !== painted || !commands()?.length));
  }

  // A failed line's draft has it again: nothing to do when it still holds it, else
  // it goes under what was typed meanwhile, as a new line for chi, or into the
  // empty box as it was sent.
  // @return "alone" (the draft is that line; Enter is the same send), "under"
  //   (with other text), "held" (the draft had it still, typed on), "carried" (it
  //   is in the draft that took this one's text),
  //   "taken" (another tab dealt with it), "lost" (a private one never goes
  //   under other text, where it would be saved)
  function bringBack(flight) {
    const { home: key, id, text: line, written, carried } = flight;
    const moved = key !== flight.key;
    // Another session's draft: the id is this one's, and so is what was armed.
    const renew = flight.renew || moved;
    const mark = moved ? null : flight.mark;
    const taken = written && !isUnanswered(id);
    if (id) forgetUnanswered(id);
    const e = entry(key);
    if (renew && e.mark?.id === id) e.mark = null;
    if (carried) return "carried";
    const now = text(key).trim();
    if (moved && now === line) return "carried";
    if (now !== line) {
      if (!line || holds(now, line)) return moved ? "carried" : "held";
      if (taken) return "taken";
      if (now && mayBePrivate(flight)) return "lost";
      putUnder(key, line);
      if (now || moved) return moved ? "carried" : "under";
      if (mark?.armed && key === painted) rearm(mark.armed);
    }
    e.mark = renew ? null : mark;
    if (key !== painted) e.rearm = e.mark?.armed ?? null;
    return "alone";
  }

  // An unanswered line of an earlier page (+entry+, unanswered.js) back into
  // +key+'s draft, with its images (+list+): under what is typed there, or
  // alone with its id and what was armed. +renew+: chi is done with that id,
  // so the line gets a new one at its send.
  // @return whether the draft is that line alone, so its next send has the same id
  function giveBack(key, { id, session, send, line, request }, list = [], { renew = false } = {}) {
    forgetUnanswered(id);
    const e = entry(key);
    ownText(key);
    const alone = !has(key) && key === session;
    putUnder(key, line);
    if (list.length) putChips(key, chips(key).concat(list));
    if (!alone) return false;
    const { verify = null, revise = null } = request ?? {};
    e.mark = { id: renew ? newSendId() : id, text: line.trim(), sig: signature(send, request), armed: verify || revise ? { verify, revise } : null };
    if (key !== painted) e.rearm = e.mark.armed;
    else if (e.mark.armed) rearm(e.mark.armed);
    save(key);
    return !renew;
  }

  // Whether a line of session +key+ is on its way, from this tab or another
  // one. A cut one's answer never comes: it counts while it is fresh.
  function waiting(key) {
    return inFlight(key) || [...late].some((flight) => flight.key === key) || unanswered().some((entry) => entry.session === key && fresh(entry));
  }

  return { text, chips, has, setText, putBack, clear, putChips, move, handOver, follow, drop, show, syncFromView, uploading, sending, settle, giveBack, waiting, commandsRead, hidden, ownText };
}
