import { routeComposerLine, routeSessionLine } from "./composer.js";
import { chipsAfterSend, restoredChips, turnRefs, turnText, uploadChips } from "./images.js";
import { cantText, firstPreview } from "./format.js";
import { setBubbleDelivery } from "./bubbles.js";
import { composerAfterAck, dropEarlyRestores, restoreOnAck } from "./restore.js";
import { createStatsCommand, getStats, isStatsLine } from "./stats_command.js";

// The composer's send (used by app.js): a line into the open session, or
// on the start page a new session first (an idle one, then the line as for
// any later one, so a failed first turn's prompt comes back into the
// composer too). The route (composer.js), the echo, the images' upload, the
// /turn and its ack, a fast failure's restore (restore.js) and the error's
// words.
//
// Hooks: +session()+ the open session's id or null; +store+ the page's
// session store (session_store.js; store.current: owner, commands,
// firstPreview, written through store.update); +running()+ a turn
// runs; +clientId+; +sentIds+ / +earlyRestores+ (restore.js' bookkeeping);
// +api+: {createIdleSession, uploadImage, sendTurn} (data.js; getStats, a spec's: stats_command.js' own); +dir+: the
// page's scope folder (new sessions start there); +startPage+
// (start_page.js: pendingPick(), chosenModel(), newChoices(),
// clearChoices()); +takeDelivery()+ the delivery line's armed choice;
// +composer+: the drafts by key ("" the start page, else the session's id:
// drafts.js): {text(key), chips(key), setText(key, text), putChips(key,
// list), clear(key), move(from, to), sending(key, line) and settle(key,
// line) (the line in flight, left out of the draft's saved copy until the
// send is over)}, and button (Send/Start), fit(), openForVisit(), focus().
// +historyEl+,
// +turnDom+; +makeUserBubble(prompt, opts)+, +bubbleById(id)+,
// +addCommandBubble(view)+; +addCreatedSession(created)+, +select(id)+,
// +showNotice(text)+,
// +followWokenWorker()+, +refreshHistory()+, +leaveGoneSession(id, why)+,
// +runCommand(command)+ (composer.js send; null: a viewer without session commands, the line goes as a turn), +toast(text, action, options)+;
// +closesOn(error)+: a participant's page takes a refusal that closes its
// composer (participant_main.js; true: taken, the line stays typed); null else;
// +sent(id)+: chi web took a line for session id, whose draft is without it by now (the away list's, away_wiring.js);
// +alert+: the browser's;
// +messageActions+: a bundle's armed button (message_actions.js): what is typed is its command's, never routed as a line.
// The refused Revise sends whose text and chip stay (a failed line says why):
// a worker from before Revise turns, and a participant's of an answer that
// isn't theirs or that someone else's turn came after.
const REVISE_REFUSALS = ["revise_unavailable", "revise_not_own", "revise_overtaken"];

export function createSendTurn({
  session, store, running, clientId, sentIds, earlyRestores, api, dir, startPage, takeDelivery, composer,
  verify = () => null, clearVerify = () => {}, restoreVerify = () => {},
  revise = () => null, clearRevise = () => {}, restoreRevise = () => {},
  historyEl, turnDom, makeUserBubble, bubbleById, addCommandBubble,
  addCreatedSession, select, showNotice, followWokenWorker, refreshHistory,
  leaveGoneSession, runCommand, toast, closesOn = null, sent = () => {}, alert = (text) => globalThis.alert(text),
  messageActions = null,
}) {
  const actionBtn = composer.button;
  const textOf = (key) => composer.text(key);
  const chipsOf = (key) => composer.chips(key);
  const stats = createStatsCommand({ session, ownedByTui: () => store.current.owner === "tui", composer, addCommandBubble,
                                     read: api.getStats ?? getStats });

  // A create's refusal: a picked kit's in the 🧰 list, else an alert.
  function refused(e) {
    if (e?.code === "toolkit_refused" && startPage.toolkitRefused?.(e.message)) return;
    alert(e.message);
  }

  // The lines being sent ({to, line} each) until they are answered: a second
  // Enter on a slow link (the text still in the box) doesn't send it again.
  const inFlight = new Set();
  // The start page's send whose create hasn't answered (null: none): a second
  // Enter there doesn't make a second session.
  let starting = null;

  const onItsWay = (to, line) => [...inFlight].some((f) => f.to === to && f.line === line);

  // +flight+ is +line+'s to session +to+ from now on; the start page may send again.
  function take(flight, to, line) {
    inFlight.add(Object.assign(flight, { to, line }));
    if (starting === flight) starting = null;
  }

  // +delivery+: the composer's choice for a running turn (Alt+Enter: queue;
  // a delivery-line link: cut or queue); else the armed one; a typed /cut or
  // /queue wins over both.
  async function send({ delivery: chosen = null } = {}) {
    if (store.current.owner === "tui") return;
    // The draft the line is sent from ("" the start page): every read and
    // write below is by this key, never the session open by then (the page
    // may switch while the pick, the create, an upload or the /turn waits).
    const key = session() ?? "";
    // Before the routes: "/model x" typed for a bundle's button is its text.
    if (key && messageActions?.armed()) return messageActions.send();
    if (!key && starting) return;
    const flight = {};
    if (!key) starting = flight;
    try {
      await sendFrom(key, flight, chosen);
    } finally {
      if (starting === flight) starting = null;
      inFlight.delete(flight);
    }
  }

  // The start page's line gets a session first, idle; the page opens it.
  // @return its id; null when it was refused (said, the line kept)
  async function startSession(route, line, flight) {
    actionBtn.disabled = true;
    try {
      const s = await api.createIdleSession({ dir, model: startPage.chosenModel(), preview: route.send,
                                              ...startPage.newChoices() });
      // Before the draft moves and the page opens it: Enter there finds the line in the box.
      take(flight, s.id, line);
      // The choice was for this chat only.
      startPage.clearChoices();
      addCreatedSession(s);
      // The start page's draft is the new session's now, before the page
      // opens it (a failed create moves nothing).
      composer.move("", s.id);
      await select(s.id);
      // What the create says about its model shows in the conversation;
      // this is what couldn't be saved there.
      if (s.model_warning) toast(s.model_warning, null, { sticky: true });
      return s.id;
    } catch (e) {
      refused(e);
      return null;
    } finally {
      actionBtn.disabled = store.current.owner === "tui";
    }
  }

  // send's own work, from the draft +from+; +flight+ is held until it ends.
  async function sendFrom(from, flight, chosen) {
    let key = from;
    // A fresh link's pick first: its /model is queued in the worker once
    // acked, and the worker runs queued commands before a turn's input.
    const pick = startPage.pendingPick();
    if (pick) await pick;
    let prompt = turnText(textOf(key), chipsOf(key));
    if (!prompt || onItsWay(key, prompt)) return;
    if (key) take(flight, key, prompt);
    const armed = takeDelivery();
    // An image-only send's text is its placeholders: not for ↑.
    const typed = textOf(key).trim() !== "";
    // The composer holds the line as typed until the ack (composerAfterAck).
    const line = prompt;
    // Where the line goes (composer.js): the page's own reply, a session to
    // make first (the start page), a command, or a turn.
    let route = routeComposerLine(prompt, {
      session: !!key, running: running(), commands: store.current.commands, out: store.current.outBundles, images: chipsOf(key).length,
    });
    if (route.create) {
      key = await startSession(route, line, flight);
      if (!key) return;
      // In the new session, by its command list (select read it).
      route = routeSessionLine(route.send, { commands: store.current.commands, out: store.current.outBundles, images: chipsOf(key).length, delivery: route.delivery });
    }
    // The owner's /stats is read from chi web; a participant's (no runCommand) and the start page's are the page's words.
    if (route.reply && key && runCommand && isStatsLine(route.line)) return stats.show(key, route.line);
    if (route.reply) {
      // The start page's reply is a notice: no session is made for it (2.29).
      if (key) addCommandBubble({ label: null, line: route.line, text: route.reply });
      else showNotice(route.reply);
      composer.clear(key);
      return;
    }
    if (route.command && runCommand) return runCommand(route.command);
    // A viewer without session commands (viewer.js): the line goes as a turn, and the worker decides.
    prompt = route.command ?? route.send;
    const isRunning = running() && !!session();
    const delivery = route.delivery || (isRunning ? chosen || armed : null);
    const hint = historyEl.querySelector(".hint");
    if (hint) hint.remove();
    // Sending moves a finished turn out of the stage at once (else the echo
    // would land among its rows); into a running one it is a queued row there.
    turnDom.handOff({ immediate: true });
    const sending = chipsOf(key).slice();
    // Into a running turn the echo says what it waits for (its delivery); a
    // line with images, or a Verify or a Revise, always waits for the turn's
    // end (the worker queues it).
    const anchored = !!verify() || !!revise();
    const shownDelivery = isRunning ? (sending.length || anchored ? "queue" : delivery || "next_step") : null;
    const echo = makeUserBubble(prompt, { state: "queued", own: true, images: sending, delivery: shownDelivery });
    if (!turnDom.holds()) historyEl.scrollTop = historyEl.scrollHeight;
    if (!store.current.firstPreview || store.current.firstPreview === "—") {
      store.update({ current: { firstPreview: firstPreview(prompt) } });
    }
    actionBtn.disabled = true;
    // The session the line goes to: the page may switch to another while an
    // image uploads or the turn is sent, and what follows stays with this one.
    const sentTo = key;
    // Until the ack, the draft's saved copy leaves the line out: a reload
    // (or an iOS kill) right after Send doesn't bring it back to send again.
    composer.sending(sentTo, line);
    try {
      await uploadChips(sending, sentTo, { upload: api.uploadImage });
      const verifyAnchor = verify();
      // The armed Revise ({turn_id, label}; null while its gate refuses).
      const reviseAnchor = revise();
      // A Verify turn's prompt: no Revise on its answer (revise_stack.js),
      // as a reload's data-verify says.
      if (verifyAnchor) echo.dataset.verify = "1";
      const ack = await api.sendTurn(sentTo, prompt, {
        clientId, images: turnRefs(sending), history: typed, delivery, ...(verifyAnchor ? { verify: verifyAnchor } : {}),
        ...(reviseAnchor ? { revises: { turn_id: reviseAnchor.turn_id } } : {}),
      });
      if (ack?.command_id) {
        // The worker knew it as a command (its list was newer than ours):
        // its command_ran shows it, not a prompt bubble.
        echo.remove();
        composer.clear(sentTo);
        sent(sentTo);
        if (sentTo === session()) followWokenWorker();
        return;
      }
      if (verifyAnchor) clearVerify(verifyAnchor);
      if (reviseAnchor) clearRevise(reviseAnchor);
      if (ack?.enqueued_id) sentIds.add(ack.enqueued_id);
      // A cut the worker didn't take (no thinking-only step: cut off) goes in
      // at the next step; a queue whose turn ended meanwhile is the next turn.
      if (ack?.cut === "off" || (ack?.delivery === "next_step" && echo.dataset.delivery === "queue")) {
        setBubbleDelivery(echo, ack.cut === "off" ? "next_step" : null);
      }
      refreshHistory();
      // A turn that failed fast was restored before this ack: its prompt
      // (and images) go back into the composer, without replacing text typed
      // since (4.13). The composer still holds the text just sent: it goes.
      const restored = restoreOnAck(ack?.enqueued_id, earlyRestores, { myId: clientId, sentIds });
      // A restored line must be seen: the composer opens for this visit.
      if (restored?.refill && sentTo === session()) composer.openForVisit();
      // Its Verify claim too, so the resend still records a verdict.
      if (restored?.refill && restored.verify && sentTo === session()) restoreVerify(restored.verify);
      // And its Revise draft, so the resend still stacks.
      if (restored?.refill && restored.revises && sentTo === session()) restoreRevise(restored.revises);
      const before = textOf(sentTo);
      const after = composerAfterAck({ sent: line, current: before, refill: restored?.refill || "" });
      composer.setText(sentTo, after);
      composer.fit();
      // Only the sent chips go: images added since stay (they go up at their own send).
      const kept = chipsAfterSend(chipsOf(sentTo), sending);
      composer.putChips(sentTo, restored?.images?.length ? kept.concat(restoredChips(sentTo, restored.images)) : kept);
      sent(sentTo);
      // Its turn_enqueued usually tagged the echo already; the ack covers a
      // worker that wasn't live (no turn_enqueued then).
      if (ack?.enqueued_id && !echo.dataset.enqueuedId && !bubbleById(ack.enqueued_id)) {
        echo.dataset.enqueuedId = ack.enqueued_id;
      }
      // A live stream carries this turn already; restarting it would drop the
      // events in between. Without one, POST /turn just woke a worker: its
      // events start after the seq the session was rendered at (0 for a new
      // worker process). A switch since then opened the other session's own.
      if (sentTo === session()) followWokenWorker();
    } catch (e) {
      // The line is the draft's again, saved as it is (before a gone
      // session's draft moves to the start page's).
      composer.settle(sentTo, line);
      echo.remove();
      // The turn never reached the worker's queue: an early restore waiting
      // for its ack is never taken back (4.13), so drop it here. The prompt
      // is still in the composer, as the echo was removed.
      dropEarlyRestores(earlyRestores);
      // The chips stay (uploaded ones keep their ref, to sentTo) for another try: an
      // image refused (bad_image, too_large, bad_images) says why below.
      if (e.code === "owned_by_tui") {
        if (sentTo !== session()) return toast(cantText(`send to ${sentTo.slice(0, 8)}`, e), null, { sticky: true });
        // The composer and the bar (its continue and stop, the title's ✎) follow.
        store.update({ current: { owner: "tui" } });
        return;
      }
      // A stale tab sent into a session deleted meanwhile: if this session
      // is open, leave it as before; elsewhere, preserve the line in the
      // start-page draft and say where it went.
      if (e.code === "not_found") {
        if (sentTo !== session()) {
          composer.move(sentTo, "");
          toast(`Session ${sentTo.slice(0, 8)} is gone; your message is in the new-session draft`, null, { sticky: true });
          return;
        }
        return leaveGoneSession(sentTo, "not_found");
      }
      if (sentTo === session() && closesOn?.(e)) return;
      // A /queue to a worker that can't queue (it would steer): its words, the text kept.
      if (e.code === "delivery_unavailable" && sentTo === session()) return addCommandBubble({ label: null, line, text: e.body?.detail || e.message, failed: true });
      // A Revise to a worker from before Revise turns (the page's gate saw
      // none yet), or a participant's of an answer not theirs or overtaken
      // since the tap: the server's words, the text and the chip kept.
      if (REVISE_REFUSALS.includes(e.code) && sentTo === session()) return addCommandBubble({ label: null, line, text: e.body?.detail || e.message, failed: true });
      toast(cantText("send", e), null, { sticky: true });
    } finally {
      composer.settle(sentTo, line);
      actionBtn.disabled = store.current.owner === "tui";
      composer.focus();
    }
  }

  return { send };
}
