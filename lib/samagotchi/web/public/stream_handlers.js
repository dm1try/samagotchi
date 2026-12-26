// The open session's stream event handlers (GET /stream's typed events, by
// type); renderSessionView replays a snapshot through them too. Split out
// of app.js; no markup of its own: the page passes its views and hooks.
//
// Everything that changes while the page runs is read through deps at the
// event, never captured at creation: the open session (selected()), its
// fields (store.current: session_view.js forgetSession replaces the object), the page's
// capabilities, the composer's text. A session switch mid-stream is handled
// as before: the handlers act on whatever is open when the event comes.
//
// deps:
//   selected()            the open session's id, or null
//   store                 the page's session store (session_store.js): the
//                         open session's fields are read as store.current
//                         and written with store.update, one patch per handler
//                         (or one batch); a write redraws what reads it (the
//                         bar, a chip's popover), so no handler calls a redraw
//   clientId              this tab's id (own prompts and commands)
//   capabilities()        the page's capabilities (card.js shownElsewhere)
//   historyEl             the history element (keepFollowing, the failed-turn redraw)
//   liveTurn, turnDom, shownTexts, questionCards, contextChips  the page's views
//                         (contextChips null for a viewer without them, viewer.js)
//   workingSet            the stage view's working set (web.working_set),
//                         null when off
//   peers                 the open session's peers (peer_data.js createPeers),
//                         read again on a peer's note, send or command; null: none
//   participantsControl   the owner's participants feed (participants_feed.js: names, claim links),
//                         null for none
//   sentIds, earlyRestores                  restore.js's bookkeeping
//   stream: {takeGuess(), restart()}        the stream was opened from a
//                         guess (takeGuess: whether, and forget it); restart:
//                         close the stream and resync
//   composer: {empty(), refill(text), setChips(chips)}
//   restoreVerify(anchor) a restored Verify turn's claim, armed again for its resend
//   restoreRevise(anchor) a restored Revise turn's draft ({turn_id}), its chip back
//   getSession(id, opts)  data.js
//   resync(), applyPromptOps(data), showSteers(steers),
//   markRecapStale(), setTurnRunning(running), setLiveStatus(status),
//   endTurnView(kind, endText, opts), appendChunk(text), readTurnEnd(),
//   applyFinalMarkdown(messages), refreshTimingFromSession(),
//   makeUserBubble(prompt, opts), addEndBubble(text), commandBubble(id),
//   addCommandBubble(view), addNoteBubble(note), findInTurnRoots(selector),
//   setUsedMemories(names), showRecap(text), showGuardrailWarning(text, label),
//   showHookNotice(data), onInitEvent(type, data), upsertCard(card),
//   refreshCardBodies(), syncModelPick()   the page's hooks
//   gapClock              the page's last activity (time_gaps.js
//                         createGapClock; renderHistory seeds it)
//   addTimeGap(text, {before})              a gap's divider (bubbles.js)
//   blockFix(data)        a block fix's word (block_fix.js onEvent); absent: none

import { routeChunk } from "./chunk_router.js";
import { extractCtxPct, generationTokens } from "./ctx.js";
import { ctxTokensOf } from "./ctx_tokens.js";
import { failedTurnText, fullTime } from "./format.js";
import { isServedRef } from "./served_ref.js";
import { cancelLineText } from "./timing.js";
import { keepFollowing } from "./scroll.js";
import { shownElsewhere } from "./card.js";
import { restoredChips } from "./images.js";
import {
  clientLabel, displayWait, emptyRetryLine, initWaitLine, isOwn, llmContextNotice, reminderText, replaysDrawnTurn,
  retryStatusLine, steerCutLine, turnOutput,
} from "./turn_events.js";
import { commandView, drawCommandBubble } from "./commands.js";
import { isShellCommandLine } from "./kept_commands.js";
import { isModelMark } from "./model_mark.js";
import { dropAnsweredBlock, pickReply, workerMarks } from "./model_switch.js";
import { keepEarlyRestore, restoreAction } from "./restore.js";
import { setBadgeMode } from "./participant_names.js";
import { isParticipantAuthor } from "./participant_model.js";
import { stillOn } from "./latest.js";
import { showTyped } from "./typed_answer.js";
import { peerRef } from "./peer_exchange.js";

// A card or a line of a peer's bundle may change the peers model: the worker marks it (peers: true, EventRoutes#route).
// A worker of chi 0.224 or older sends no mark, so its peer bundles go by name (a card's source; a line's hook,
// "plugin.rb (bundle claude-peer)"). OLD_PEER_BUNDLES goes one release after the first release with the mark.
const OLD_PEER_BUNDLES = ["claude-peer", "codex-peer", "vibe-peer"];
const ofPeer = (data) => {
  const by = String(data.source || data.hook || "");
  return data.peers === true || OLD_PEER_BUNDLES.some((name) => by === name || by.endsWith(`(bundle ${name})`));
};

export function createStreamHandlers(deps) {
  const {
    selected, store, clientId, capabilities, historyEl,
    liveTurn, turnDom, shownTexts, questionCards, contextChips,
    workingSet = null, participantsControl = null, peers = null, sentIds, earlyRestores, stream, composer, getSession,
    resync, applyPromptOps, showSteers, markRecapStale, setTurnRunning, setLiveStatus, endTurnView,
    appendChunk, readTurnEnd, applyFinalMarkdown, refreshTimingFromSession, makeUserBubble, addEndBubble,
    commandBubble, addCommandBubble, addNoteBubble, findInTurnRoots, setUsedMemories, showRecap,
    showGuardrailWarning, showHookNotice, onInitEvent, upsertCard, refreshCardBodies, syncModelPick,
    gapClock = null, addTimeGap = () => null, blockFix = null,
  } = deps;
  // Activity starts (a turn, a reminder, a note) at +time+ (the event's;
  // none: now): a gap's divider above +before+ (else at the end) when a
  // quiet stretch passed since the last activity.
  function gapBefore(time, before = null) {
    const text = gapClock?.start(time);
    if (text) addTimeGap(text, { before });
  }
  // Activity ended (a turn's end): the next gap counts from now.
  const activityEnded = () => gapClock?.end(null);
  // A drawn command bubble's new words, in place.
  const fillCommand = (bubble, view) => showTyped(historyEl, bubble, view, () => drawCommandBubble(bubble, view));

  return {
    generation_chunk: (data) => {
      // Route the chunk's bytes to the text bubble and the thinking block (see
      // chunk_router.js).
      const { text, thinking } = routeChunk(data);
      liveTurn.timing.setNote("");
      turnDom.chunk({ text, thinking, iteration: data.iteration ?? null, now: data.replayed ? null : Date.now() });
      const current = store.current;
      const pct = extractCtxPct(data, current.ctxWindow, current.llmContext?.budget_tokens);
      // A chunk with the same % redraws nothing (the store compares); its
      // tokens go with it (the working set's head line).
      if (pct !== null && !Number.isNaN(pct)) store.update({ current: { ctxPct: pct, ctxTokens: ctxTokensOf(data) ?? current.ctxTokens } });
    },
    generation_started: (data) => {
      // The request after a /model's unresolved window started: whatever it
      // brings, the ctx tooltip no longer waits for it (ctxBarTip).
      // A changed value redraws the bar (the store), an unchanged one not.
      const patch = { ctxUnknownAfterSwitch: false };
      if (data?.context_window_tokens) {
        patch.ctxWindow = data.context_window_tokens;
        patch.ctxWindowSource = data.context_window_source || null;
      }
      store.update({ current: patch });
      liveTurn.timing.setNote("");
      // The step's clock (the composer's delivery line): the page's own at a
      // live start; a replay's comes from the snapshot's generation age,
      // which a live start makes stale.
      if (!data?.replayed) liveTurn.serverGen = null;
      turnDom.generationStarted(data || {}, data?.replayed ? null : Date.now());
    },
    generation_completed: (data) => {
      liveTurn.timing.setNote("");
      const current = store.current;
      // The generation's speed and the session's token totals, from the
      // server; the rows per model, the server's whole list (the open one
      // with this generation in). An event without them (a replay, an older
      // worker) keeps the page's: the timing object stays, no redraw.
      const patch = {};
      const tokens = generationTokens(current.timing.tokens, data);
      const segments = Array.isArray(data?.model_segments) ? data.model_segments : null;
      if (tokens !== current.timing.tokens || segments) {
        patch.timing = { ...current.timing, tokens, ...(segments ? { modelSegments: segments } : {}) };
      }
      if (data?.served_model) patch.served = [data.served_model, data.requested_model, data.served_expected_by || null];
      // A served model's generation was asked for the id it runs on now. A
      // served model is a served ref, or one whose id came (an alias of
      // main:served: command_ran's model_name is the ref and model_alias its name).
      if (data?.requested_model && (current.modelServed || isServedRef(current.model))) patch.modelServed = String(data.requested_model);
      store.update({ current: patch });
      turnDom.generationCompleted();
    },
    // Prompts sent while a turn ran merge into it at an iteration boundary:
    // input_merged names them (their bubbles turn "steered"), then
    // pending_input_merged carries the merged text, shown only for prompts
    // this tab has no bubble for. Its `answer` (the answer the merge
    // superseded) is the TUI's line: here it streamed as that step's text.
    input_merged: (data) => applyPromptOps(data),
    pending_input_merged: (data) => {
      applyPromptOps(data);
      showSteers(data.steers);
    },
    turn_enqueued: (data) => applyPromptOps(data),
    // A queued message taken back before it ran (the × here or in another
    // tab, /unqueue in a terminal): its bubble goes, in every tab.
    turn_dequeued: (data) => applyPromptOps(data),
    turn_started: (data) => keepFollowing(historyEl, () => {
      if (stream.takeGuess()) {
        // A replay of a turn the render drew: re-read and stream from there.
        if (replaysDrawnTurn(data, store.current.timing.turnRecords)) {
          stream.restart();
          return;
        }
      }
      // A finished turn still in the stage goes first: the start op looks
      // for a queued prompt among its rows.
      turnDom.handOff({ immediate: true });
      markRecapStale();
      shownTexts.turnStarted();
      const promptBubble = applyPromptOps(data);
      // The turn's wall time (a replay's: its start): the divider above its
      // prompt, or where the turn goes when it has none; its bubble's hover.
      const startedAt = data.at || data.started_at || null;
      gapBefore(startedAt, promptBubble);
      const when = fullTime(startedAt);
      if (when && promptBubble?.setAttribute && !promptBubble.title) promptBubble.title = when;
      liveTurn.cutAfter = data.cut_after ?? null;
      liveTurn.serverGen = null;
      const author = data.author || data.origin?.author;
      const participant = isParticipantAuthor(author);
      // Its prompt drawn while queued takes the turn's mode now.
      if (data.participant_mode) setBadgeMode(promptBubble, data.participant_mode);
      // The owner's input queues behind it (the composer's delivery line).
      liveTurn.participantTurn = participant;
      // One redraw of the composer, the bar and the lists, before
      // keepFollowing's scroll.
      store.batch(() => {
        setTurnRunning(true);
        setLiveStatus("running");
      });
      liveTurn.timing.detach();
      turnDom.turnStarted({ ...data, promptBubble });
      liveTurn.timing.start(data.started_at, data.turn_id || null);
    }),
    turn_completed: async (data) => {
      // The turn's id: the event names it (an older worker names
      // none: its turn_started did).
      const turnId = data.turn_id || liveTurn.timing.turnId || null;
      activityEnded();
      // A participant's turn: their spend and turns in the panel moved.
      if (data.origin?.author) participantsControl?.reload();
      endTurnView("completed", null, { emptyAnswer: data.turn_summary?.empty_answer || null });
      // Its peer sends' state as an ended turn's (no fetch).
      peers?.touch?.();
      const out = turnOutput(data);
      if (out) appendChunk(out);
      if (data.verdict) deps.placeVerdict?.(data.verdict);
      // Its prompt takes the turn's stamps, as a reload draws them
      // (revise_stack.js follows the DOM): a Revise turn that revised
      // (the stack folds), and a Verify turn (no Revise on its answer, for
      // every viewer, verdict or not; the sender's echo had it already).
      if ((data.revises?.turn_id || data.verify) && turnId) {
        for (const prompt of findInTurnRoots(".bubble.user[data-turn-id]")) {
          if (prompt.dataset.turnId !== turnId) continue;
          if (data.revises?.turn_id) prompt.dataset.revises = data.revises.turn_id;
          if (data.verify) prompt.dataset.verify = "1";
        }
      }
      // after_turn hooks are running and may present the answer: its
      // answer_display (display: null when they didn't) comes next. A worker
      // that dies before it never sends one: workerGone releases the wait, and
      // displayWait's timeout ends it whatever happens (4.14).
      const display = data.display_pending ? displayWait() : null;
      if (display) liveTurn.displayPending = display;
      liveTurn.endRead = readTurnEnd();
      await liveTurn.endRead;
      // The stage's answer is settled now that the rendered markdown is in
      // it (or the re-read failed), and the display if one was coming, so
      // the hand-off never moves it before its links swap in.
      if (display) await display.promise;
      turnDom.answerReady();
    },
    // An after_turn hook presented the answer (AnswerDisplay) or attached
    // refs to it (AnswerRefs: refs, a count; display null when only refs):
    // it comes after turn_completed, so re-read the answer once that read
    // is done: the session's open then, so a switch meanwhile leaves the
    // other session's answers alone.
    answer_display: async (data) => {
      const id = selected();
      const still = stillOn(selected, id);
      try {
        await liveTurn.endRead;
        if (!id || !still() || (!data.display && !data.refs)) return;
        const d = await getSession(id, { tail: true, recent: true });
        if (!still()) return;
        if (Array.isArray(d.messages)) applyFinalMarkdown(d.messages);
      } catch (_) {
      } finally {
        liveTurn.releaseDisplay();
      }
    },
    turn_canceled: (data) => {
      activityEnded();
      endTurnView("canceled", cancelLineText(data.cancellation_reason || "", data.cancelled_by), { stopped: true });
      setLiveStatus("idle");
      refreshTimingFromSession();
    },
    // The turn raised (e.g. the model server stayed unreachable). The worker
    // stays up: it rolls the turn back and hands the prompt back
    // (prompt_restored), and the prompts queued behind it run as usual. A turn
    // that got to tool steps stays as it is (kept_steps; no prompt_restored).
    turn_failed: (data) => {
      activityEnded();
      const text = failedTurnText(data);
      // Only a rolled-back turn's line waits for its prompt_restored.
      const kept = Number.isInteger(data.kept_steps);
      liveTurn.failedText = kept ? null : text;
      // A turn that failed before it began (no turn_started: the worker's
      // step before the Engine's turn raised) has no turn to end: its line
      // only, and the prompt_restored that follows draws it again.
      if (!liveTurn.running && !kept) {
        addEndBubble(text);
        setLiveStatus("idle");
        return;
      }
      endTurnView("failed", text);
      setLiveStatus("idle");
      // A kept turn's timing line from its record, as a canceled one's and a
      // reload's (a rolled-back one is drawn again by prompt_restored's resync).
      if (kept) refreshTimingFromSession();
    },
    // The rolled-back turn left the session: render it from the server again,
    // then show the prompt once more, marked failed (with why). This tab's own
    // prompt goes back into an empty composer.
    prompt_restored: async (data) => {
      const id = selected();
      keepEarlyRestore(data, earlyRestores, { myId: clientId, sentIds });
      const { refill, label, own, author, images: restoredImages, verify, revises } = restoreAction(data, { myId: clientId, sentIds, composerEmpty: composer.empty() });
      if (refill) composer.refill(refill);
      if (refill && verify) deps.restoreVerify?.(verify);
      // A Revise turn's draft too: its chip comes back with the text.
      if (refill && revises) deps.restoreRevise?.(revises);
      if (restoredImages?.length) composer.setChips(restoredChips(selected(), restoredImages));
      const failedText = liveTurn.failedText;
      liveTurn.failedText = null;
      await resync();
      // Another session was opened during the re-read: its history isn't
      // this one's (the re-read drew nothing either).
      if (selected() !== id) return;
      // The re-render drew it from the session (failed_turn): drawn again
      // below with this event's label and images.
      const drawn = historyEl.querySelector(".bubble.user[data-failed-turn]");
      if (drawn) {
        if (drawn.nextElementSibling?.classList.contains("cancel")) drawn.nextElementSibling.remove();
        drawn.remove();
      }
      // Not an echo waiting for its turn_enqueued: it keeps its enqueued_id, so
      // a resend's echo isn't matched to it.
      // A participant's own failed bubble takes their badge from the viewer (own), anyone else's from the event.
      makeUserBubble(data.prompt || "", { state: "failed", label, author: own ? null : author, own: own && !!author, enqueuedId: data.origin?.enqueued_id || `failed:${Date.now()}`, images: data.images });
      if (failedText) addEndBubble(failedText);
    },
    // A session command ran in the worker (any client's). One that changed
    // the conversation (!rollback, !cmd, a continue answered no) re-reads it.
    command_ran: async (data) => {
      const id = selected();
      // A queued /working-set line is no longer pending (the list's pill).
      workingSet?.commandRan(data);
      // A /claude validate … may have sent to a peer.
      peers?.refresh();
      const view = commandView(data, clientId);
      // What the command changed, in one patch: the bar and the chips'
      // popovers redraw once (the store; the working set's list follows
      // /llm-context: workingSetStrategy).
      const patch = {};
      if (store.current.runningCommand && store.current.runningCommand.command_id === data.command_id) patch.runningCommand = null;
      if (view.modelName) {
        if (view.modelName !== store.current.model) Object.assign(patch, { model: view.modelName, served: null });
        patch.modelAlias = data.model_alias || null;
        // A served model's id now (none: another model, or an older worker).
        patch.modelServed = data.model_served || null;
      }
      // /llm-context changed what the next turn runs under.
      if (data.llm_context) patch.llmContext = data.llm_context;
      // /thinking (or /model) changed the level the next turn runs at.
      if (data.thinking) patch.thinking = data.thinking;
      // /reasoning-history (or /model) changed it; null: the model now runs
      // on a native host, which ignores it (the chip goes).
      if ("reasoning_history" in data) patch.reasoningHistory = data.reasoning_history || null;
      // /toolkit changed what the next turn declares; null: full (no chip).
      if ("toolkit" in data) patch.toolkit = data.toolkit || null;
      // /reload changed the session's commands: the / list and the local
      // "Unknown command" hint follow, with no page reload.
      if (Array.isArray(data.commands)) patch.commands = data.commands;
      store.update({ current: patch });
      // A fresh link's picker shows the model the worker kept, a refused
      // /model too (its pick set the button before the answer): an event (D9).
      if (view.modelName) syncModelPick?.();
      let reread = false;
      if (view.resync) {
        reread = await resync() === true;
        // Another session was opened during the re-read: the bubble isn't its.
        if (selected() !== id) return;
      }
      // A picked switch's --yes, applied: its mark is the trace (model_switch.js, D9 B).
      if (pickReply(id, view, { marks: workerMarks(store.current.workerFeatures, store.current.bridgeUp) }) === "skip") {
        dropAnsweredBlock(findInTurnRoots(".bubble.command"), view.line);
        return;
      }
      // A card's action that isn't anytime (the step-limit question's
      // /continue) has no bubble: nothing to remove. An anytime or queued
      // one's bubble was drawn at its command_queued, a shell command's at its
      // command_started: filled in here. One queued for after the turn ran
      // after it: its bubble moves from among the turn's rows to after its
      // answer and timing line (a shell command's moved when it started).
      // A card's action the worker refused: its buttons come back.
      if (data.card && data.status === "error") deps.cardActionFailed?.(data.line);
      const bubble = commandBubble(view.commandId);
      if (view.hidden) bubble?.remove();
      // A `!cmd`'s output is a saved message ("!(<command>)\n<output>"): a
      // history read again has it as its own bubble, whatever ran after it.
      else if (reread && isShellCommandLine(view.line)) bubble?.remove();
      else if (bubble && view.queued && !view.anytime && !bubble.classList.contains("running")) {
        bubble.remove();
        addCommandBubble(view);
      } else if (bubble) fillCommand(bubble, view);
      else addCommandBubble(view);
      // This tab's command refused as busy (a plugin's command mid-turn): the
      // composer was cleared when it went; its line comes back to send later.
      if (view.own && view.busy && composer.empty()) composer.refill(view.line);
    },
    // An anytime command (/help, a plugin's /btw) runs at once, beside a
    // turn: its bubble goes here, so the cards it shows come after it. One
    // queued for after the turn (/model X mid-turn) shows waiting here.
    command_queued: (data) => {
      // A /working-set line queued for after the turn: pending in the list.
      workingSet?.commandQueued(data);
      // A card's action waits for its command_ran: shown only if it answers.
      // So does a picked switch's --yes (model_switch.js).
      const view = { ...commandView(data, clientId), replayed: data.replayed };
      if (pickReply(selected(), view, { marks: workerMarks(store.current.workerFeatures, store.current.bridgeUp), queued: true }) === "skip") return;
      if (!(data.anytime || data.waits) || data.card) return;
      const bubble = commandBubble(data.command_id);
      if (!bubble) addCommandBubble(view);
      // Announced again: what it waits for changed (a turn began before it ran).
      else if (view.waiting && bubble.classList.contains("queued")) fillCommand(bubble, view);
    },
    // A shell command (`!cmd`) runs now: shown at once, its output comes with
    // its command_ran. One that waited for a turn goes after that turn.
    command_started: (data) => {
      store.update({ current: { runningCommand: { command_id: data.command_id, line: data.line } } });
      const view = { ...commandView(data, clientId), running: true, at: data.at, replayed: data.replayed };
      const bubble = commandBubble(view.commandId);
      if (bubble && !(view.queued && bubble.classList.contains("queued"))) return fillCommand(bubble, view);
      bubble?.remove();
      addCommandBubble(view);
    },
    // Due reminders went into the turn (a reminder turn has no prompt bubble).
    reminder_injected: (data) => {
      gapBefore(data.at);
      // Its turn's id: a resync that draws the turn from its drawing (which
      // has the reminder) drops this kept bubble (commands.js).
      addCommandBubble({ own: false, label: null, line: reminderText(data), text: "", at: data.at, turnId: liveTurn.timing.turnId || null });
    },
    // A context note joined the conversation: between turns, or as a turn starts
    // (the memory list's, after its turn_started: drawn under the turn's prompt here,
    // above it after a reload, where it sits in the messages).
    // A plain note is activity of its own: it starts nothing, so it ends there too.
    context_added: (data) => {
      const at = data.at || data.created_at || null;
      gapBefore(at);
      // A wake's note opens its turn (turn_start, turn_id), as a reload draws it.
      addNoteBubble({ label: data.label, content: data.text || "", at, objectives: data.objectives, peer: data.peer,
                      context_source: data.context_source, turn_start: data.turn_start, turn_id: data.turn_id });
      // An attached context source's note: its chip changed; a peer's answer: its exchange.
      if (data.context_source) contextChips?.refresh();
      if (data.peer) peers?.refresh();
    },
    // The session's list changed (objectives_strip.js): an edit waiting, a
    // list note in, a turn's moves.
    objectives_updated: (data) => deps.objectivesUpdated?.(data),
    // A bundle's chips changed (ctx.chips): the strip reads GET …/context again.
    // With peers: a peer message's receipt was written after its note's
    // context_added (WorkerInbound#absorb_mail), so the peers are read again.
    chips_updated: (data) => (data?.peers ? peers?.refresh() : contextChips?.refresh()),
    // Someone joined, left or was revoked (the worker's ParticipantsWatch):
    // the owner's chip and panel read the list again.
    participants_changed: () => participantsControl?.reload(),
    // A Verify fresh child's verdict, taken onto its card by the worker.
    verdict_recorded: (data) => deps.placeVerdict?.(data.verdict),
    continue_offered: (data) => questionCards.renderContinue(data),
    continue_resolved: (data) => questionCards.resolveContinue(data),
    tool_call_started: (data) => turnDom.toolStarted(data),
    tool_call_completed: (data) => {
      turnDom.toolCompleted(data);
      // A peer send: its exchange went out (or didn't).
      if (peerRef(data)) peers?.refresh();
    },
    // The engine's list, after every memory read and at a turn's end.
    used_memories_updated: (data) => {
      if (Array.isArray(data.used_memory_names)) setUsedMemories(data.used_memory_names);
    },
    // The server's working set (WorkingSet), at a request and at turn end;
    // ignored with web.working_set off.
    working_set_updated: (data) => { workingSet?.update({ items: data.items, at: data.at, ...(data.adds ? { adds: data.adds } : {}) }); },
    context_status: (data) => {
      const current = store.current;
      const patch = {};
      // After /model (Engine#announce_switched_context!): the new model's
      // window, and usage null when it didn't resolve (the % clears, "ctx ?").
      // Only that event carries the key: a null drops the old model's window,
      // so the chunks before the next window count no % against it.
      if (data && "context_window_tokens" in data) {
        patch.ctxWindow = data.context_window_tokens || null;
        patch.ctxWindowSource = data.context_window_tokens ? data.context_window_source || null : null;
        // The ctx tooltip's "until the next request" (ctxBarTip).
        patch.ctxUnknownAfterSwitch = !data.context_window_tokens;
      }
      if (data && "usage" in data && data.usage === null) {
        store.update({ current: { ...patch, ctxPct: null, ctxTokens: null } });
        return;
      }
      const ctxWindow = "ctxWindow" in patch ? patch.ctxWindow : current.ctxWindow;
      const pct = extractCtxPct(data, ctxWindow, current.llmContext?.budget_tokens);
      if (pct !== null) patch.ctxPct = pct;
      const tokens = ctxTokensOf(data);
      if (tokens !== null) patch.ctxTokens = tokens;
      store.update({ current: patch });
    },
    question_requested: (data) => {
      const pq = data.pending_question;
      if (!pq || !pq.id) return;
      // A plugin's refs on the reply that asks: on its step before the card
      // draws its lead-in bubble.
      if (pq.refs) turnDom.questionRefs(pq.refs);
      questionCards.renderQuestion(pq);
    },
    question_answered: (data) => {
      questionCards.resolveQuestion(data.id, { answer: data.answer });
    },
    // A delegate's question relayed to its parent's card, or no longer.
    question_relay: (data) => questionCards.markRelayed(data.id, data.relayed_to),
    question_cancelled: (data) => {
      questionCards.resolveQuestion(data.id, { cancelled: true, reason: data.reason });
    },
    // The worker's word on a block fix it was asked for (block_fix.js): a
    // fixed answer is read again and drawn; a failed or dropped one says so.
    block_fix: (data) => blockFix?.(data),
    // A side request (the recap, /btw, a plugin's ctx.ask_model) counted:
    // the server's whole side block, for the ctx tooltip's line at once.
    side_usage: (data) => {
      if (!data?.side || typeof data.side !== "object") return;
      store.update({ current: { timing: { ...store.current.timing, side: data.side } } });
    },
    // One collected just as a turn started describes the chat before it.
    recap_ready: (data) => {
      // After the turn it covers, never above it.
      turnDom.handOff({ immediate: true });
      if (!liveTurn.running) showRecap(data.recap, 0, data.created_at || null);
    },
    guardrail_warning: (data) => showGuardrailWarning(data.message, data.label || "guardrails"),
    // A notice during a turn is a row of its current step. One the page
    // shows elsewhere (a hook's links in the rendered answer) isn't drawn,
    // not even in the stage trail; a joined turn's notices come here too.
    hook_notice: (data) => {
      // A peer bundle's line (a /claude pair wait ran out): the waiting chip goes.
      if (ofPeer(data)) peers?.refresh();
      // A plugin put the session on another toolkit (ctx.use_toolkit).
      if ("toolkit" in data) {
        store.update({ current: { toolkit: data.toolkit || null } });
      }
      if (shownElsewhere(data, capabilities())) return;
      // A /model switch's mark is the history's own line, never a turn's row.
      if (isModelMark(data) || !turnDom.notice(data)) showHookNotice(data);
    },
    // The loop asks again after an empty answer: a row of the empty step
    // (a reload puts it back from the snapshot's cards).
    empty_answer_retry: (data) => { turnDom.notice({ line: emptyRetryLine(data) }); },
    steer_cut: (data) => { turnDom.notice({ line: steerCutLine(data), cls: "steer-cut" }); },
    // A batch of LLM context edits the server applied: a ✂ row of the
    // current step, its hover listing the outputs; with no running turn (a
    // plugin's change of the stored messages, announced between turns) a
    // line after the last turn, as a hook's notice then.
    llm_context_edited: (data) => {
      const notice = llmContextNotice(data);
      if (!turnDom.notice(notice)) showHookNotice(notice);
    },
    // The provider is asked again after an error, or the turn waits for
    // plugins' setup: a note on the live timing line until it streams.
    generation_retrying: (data) => {
      // A dropped stream's step, or a too long request's, asked again: what
      // it streamed is void.
      if (data?.restarted) turnDom.generationRestarted(data);
      liveTurn.timing.setNote(retryStatusLine(data));
    },
    plugin_init_wait: (data) => liveTurn.timing.setNote(initWaitLine(data)),
    plugin_init_started: (data) => onInitEvent("plugin_init_started", data),
    plugin_init_finished: (data) => onInitEvent("plugin_init_finished", data),
    // A plugin's card, or a new version of one (the same id).
    card: (data) => {
      upsertCard(data);
      if (data.body) refreshCardBodies();
      // A peer bundle's card (/claude pair's list): the waiting chip may have come.
      if (ofPeer(data)) peers?.refresh();
    },
    // The stream's cursor could not be replayed: render from scratch and recover missed chip changes.
    reset: () => { contextChips?.refresh(); return resync(); },
    // A participant's audience (docs/internals/audiences.md): a finished
    // turn whose saved messages differ from what the stream drew (a rolled
    // back turn, one that kept nothing). The show reads the settled turns.
    turn_settled: () => resync(),
    // An audience stream joined without a cursor (a woken worker's first
    // stream, opened from 0) starts with its snapshot: the page draws from
    // the show instead, which gives the stream a cursor to open from.
    snapshot: () => resync(),
    // Synthetic (a join's replay, TurnAccumulator.join_events): a prompt merged into the turn in progress.
    merged_input: (data) => {
      const origin = (data.origins || [])[0] || {};
      const own = isOwn(origin.client_id, clientId);
      makeUserBubble(data.content, {
        state: "steered", own, enqueuedId: origin.enqueued_id || null, label: own ? null : clientLabel(origin.client_id),
      });
    },
  };
}
