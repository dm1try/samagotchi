// The composer's line: where a typed line goes (routeComposerLine, pure),
// and a session command sent from it or from a control such as the llm ctx
// chip (createComposerCommands: no DOM, the page passes its hooks). Split
// out of app.js; plain JS, no markup.

import { answersStepLimit, continueTask, START_PAGE_WORDS, STEP_LIMIT_WORDS } from "./continue_line.js";
import { failedText, notTaken } from "./failed_send.js";
import { knownSend } from "./known_send.js";
import { offeredDraft } from "./start_commands.js";
import { sessionCommandLine, startPageReplyOrHint, steerChoiceRoute, unknownCommandHint, webLocalReply } from "./commands.js";

// Where a composer line goes, in the order the page reads it:
//   1. /cut TEXT, /queue TEXT (steerChoiceRoute): during a turn in a session
//      the text as a cut or queued for after the turn; else the text goes
//      on as the line.
//   2. On the start page (+session+ false): the page's own reply, or a
//      sentence for a lone /word (startPageReplyOrHint), needs no session;
//      anything else makes one.
//   3. In a session (routeSessionLine): a session command, the page's own
//      reply to a terminal's command, a typo hint, else a turn.
// +images+ is the count of image chips: a line with images is a message.
// @return one of
//   {reply, line, keep}      the page answers itself (a bubble in a session,
//                            a notice on the start page); nothing is sent;
//                            +keep+ (start page): what the box then holds
//                            ("/cap ", offeredDraft; a /continue that
//                            didn't), else it empties
//   {continues: true, send}  /continue: continue the session, then route
//                            +send+ (its TASK, "" for none) in the new one
//   {create: true, send, delivery}  start page: make a session, then route
//                            +send+ again in it (routeSessionLine, with its
//                            commands)
//   {command}                POST /command
//   {send, delivery}         POST /turn (+delivery+ "cut", "queue" or null)
export function routeComposerLine(text, { session = true, running = false, commands = [], out = [], images = 0 } = {}) {
  const choice = steerChoiceRoute(text, { running: running && session });
  if (choice?.reply) return { reply: choice.reply, line: text };
  const prompt = choice ? choice.send : text;
  const delivery = choice?.delivery || null;
  if (!session) {
    if (continueTask(prompt) !== null) return { reply: START_PAGE_WORDS, line: prompt, keep: prompt };
    const local = startPageReplyOrHint(prompt, { images });
    const keep = local && offeredDraft(prompt);
    if (local) return { reply: local, line: prompt, ...(keep ? { keep } : {}) };
    return { create: true, send: prompt, delivery };
  }
  return routeSessionLine(prompt, { commands, out, images, delivery });
}

// A line in a session, after its /cut or /queue was read: a session command
// by the session's list (+commands+), or the page's own reply to one of a
// terminal's; an unknown /word is a prompt, as in a terminal, but a typo of
// a command (/modle) gets the hint, not a turn. A typed private command
// (/share) is a command too: the server's refusal shows in its bubble.
// /continue is the page's (continue_line.js), its images the TASK's.
export function routeSessionLine(prompt, { commands = [], out = [], images = 0, delivery = null } = {}) {
  const task = continueTask(prompt);
  if (task !== null) {
    if (answersStepLimit(task)) return { reply: STEP_LIMIT_WORDS, line: prompt, keep: prompt };
    return { continues: true, send: task };
  }
  if (!images && sessionCommandLine(prompt, commands)) {
    const local = webLocalReply(prompt);
    return local ? { reply: local, line: prompt } : { command: prompt };
  }
  if (!images) {
    const typo = unknownCommandHint(prompt, commands, out);
    if (typo) return { reply: typo, line: prompt };
  }
  return { send: prompt, delivery };
}

// /model, !ls, /more no … run in the session's worker; every client
// shows the command_ran, this one too.
// deps:
//   session()            the open session's id, or null
//   clientId             this tab's id (the command_ran's origin)
//   sendCommand(id, line, {clientId})   POST /command (data.js)
//   followWokenWorker()  the command woke the worker: follow its stream
//   refreshHistory()
//   failed(line, text)   a failed command's bubble
//   failedElsewhere(line, text, id)   a command to session id, no longer open, failed
//   note(line, text)     a command's bubble with the page's own words (it already ran)
//   resync()             the session on view read again (a !cmd that ran before)
//   sent(id)             a typed command was taken (the away list's, away_wiring.js)
//   ownedByTui()         a plain terminal holds the session
//   composer: {busy(), text(id), clear(id), sending(id, line, what),
//              settle(id, line, error, {back}), done(here)}   the composer's send
//                        button and the drafts (drafts.js) by the session's id
//                        (text(id): what that draft holds now; +here+: the
//                        command's session is on view, else the focus stays);
//                        sending and settle: the line in flight and its id,
//                        as a message's
export function createComposerCommands(deps) {
  const { session, clientId, sendCommand, followWokenWorker, refreshHistory, failed, failedElsewhere, ownedByTui,
          note = () => {}, resync = async () => {}, sent: taken = () => {}, composer } = deps;
  // The typed lines on their way ("<id> <line>"), each until its answer: a
  // second Enter while the worker starts (the line still in the box) doesn't
  // run it twice, as send_turn.js's inFlight for a turn.
  const inFlight = new Set();

  // The page may open another session while a command is in flight: what
  // follows is about the session it went to (+id+), so the open one's
  // worker, owner and history are left alone then. The same when it was
  // left before the command went (+id+: the session it was typed in).
  // +typed+: the draft's text +line+ came from (/queue !ls: a part of it), as
  // it was at Enter: a new session's create may have taken seconds since.
  async function send(line, id = session(), typed = composer.text(id)) {
    const flight = `${id} ${line}`;
    if (inFlight.has(flight)) return;
    inFlight.add(flight);
    // The draft it went from: cleared when the answer comes, unless
    // something was typed into it since; a draft of a session opened
    // meanwhile is never touched.
    const sent = typed.trim();
    let error = null;
    if (session() === id) composer.busy();
    const sendId = composer.sending(id, sent, { kind: "command", send: line });
    try {
      const known = knownSend(await sendCommand(id, line, { clientId, sendId }));
      if (known?.back) {
        const words = failedText(composer.settle(id, sent, null, { back: true }), known.text, { bare: known.why, sure: true });
        return session() === id ? failed(line, words) : failedElsewhere(line, words, id);
      }
      if (composer.text(id).trim() === sent) composer.clear(id);
      taken(id);
      refreshHistory();
      if (session() !== id) return;
      if (known) await resync();
      else followWokenWorker();
      if (known?.text && !line.startsWith("!") && session() === id) note(line, known.text);
    } catch (e) {
      error = e;
      const outcome = composer.settle(id, sent, error);
      const words = failedText(outcome, e.message, { sure: notTaken(e) });
      if (session() !== id) return failedElsewhere(line, words, id);
      if (e.code === "owned_by_tui") {
        ownedByTui();
        if (outcome !== "lost") return;
      }
      failed(line, words);
    } finally {
      inFlight.delete(flight);
      composer.settle(id, sent, error);
      composer.done(session() === id);
    }
  }

  // A session command from a control (the llm ctx chip), not the composer:
  // its command_ran shows its line and reply, as a typed one's would.
  // Resolves true once the worker took it, false when it wasn't sent (no
  // session, a refusal or a network error: the failed bubble says why).
  async function run(line) {
    const id = session();
    if (!id) return false;
    try {
      await sendCommand(id, line, { clientId });
      if (session() === id) followWokenWorker();
      return true;
    } catch (e) {
      if (session() === id) failed(line, e.message);
      else failedElsewhere(line, e.message, id);
      return false;
    }
  }

  return { send, run };
}
