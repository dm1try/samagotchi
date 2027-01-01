import {
  listSessions,
  getSession,
  sendTurn,
  stopTurn, stopSession,
  sessionHolds,
  stopSessionHolds,
  restartSession,
  deleteSession, deleteChain, deletePlan,
  archiveSession,
  unarchiveSession,
  sendCommand,
  openStream,
  openEvents,
  createIdleSession,
  continueSession,
  uploadImage,
  listModels,
  fetchHistory,
  listContext,
  listParticipants,
  getContext,
  detachContext,
  renderText,
  getWorkingSet,
  updateChi,
  restartWorkers,
  restartWeb,
  onAuthLost,
  api,
} from "./data.js";
import { authProbe, createAuthLost } from "./auth_lost.js";
import { REPLACE_SESSION_TEXT, fragmentCode, tradeFragmentCode } from "./token_fragment.js";
import { createContextChips } from "./context_chips.js";
import { createParticipantsFeed } from "./participants_feed.js";
import { createPanelChips } from "./plugin_panel.js";
import { createSettingsControl } from "./settings_chip.js";
import { thinkingModelFor } from "./thinking_levels.js";
import { renderInfoBar } from "./info_bar.js";
import { createMoreSheet } from "./more_sheet.js";
import { createBarFold } from "./bar_fold.js";
import { barItemKeys, sessionBar } from "./info_bar_model.js";
import { wireModelSwitch } from "./model_switch.js";
import { createShownTexts } from "./shown_texts.js";
import { emptySessionState } from "./session_state.js";
import { sessionFieldsFrom } from "./session_payload.js";
import { createSessionStore } from "./session_store.js";
import { createFeatureGates } from "./feature_gates.js";
import { stillOn } from "./latest.js";
import { normalize, cantText } from "./format.js";
import { createBubbles } from "./bubbles.js";
import { createCardsPlace } from "./cards_place.js";
import { createStageView } from "./stage_view.js";
import { createStageMissing } from "./stage_missing.js";
import { createReloadCheck } from "./reload_check.js";
import { createCardRegistry, observeCards } from "./card_registry.js";
import { createWorkingSet } from "./working_set_view.js";
import { createWorkingSetPreview } from "./ws_reader.js";
import { createObjectives } from "./objectives_wiring.js";
import { trackWorkerUnavailable } from "./objectives_track.js";
import { createGapClock } from "./time_gaps.js";
import { createMarkdownPlace } from "./markdown_place.js";
import { openerText, openTitle } from "./chains.js";
import { wireRunningNow } from "./running_wiring.js";
import { createSystemOneWrongAction } from "./system_one_wrong.js";
import { appendQuote } from "./annotations.js";
import { nameVerdictCards } from "./verdict_card.js";
import { redrawFresh } from "./verdict_fresh.js";
import { authorBadge, nameUnnamedBadges } from "./participant_names.js";
import { parsePresets } from "./annotate_presets.js";
import { createAnnotateBar } from "./annotate_bar.js";
import { VERIFY_PRESET, VERIFY_UNAVAILABLE, verifyWorkerUnavailable, withVerify } from "./verify_preset.js";
import { actionLine, annotationActions, composerWithAction } from "./annotate_actions.js";
import { wireDiagrams } from "./diagram_wiring.js";
import { wireBlockFix } from "./block_fix.js";
import { createWidgetDrawer } from "./inline_widgets.js";
import { copyText, installCopy } from "./copy.js";
import { installAnswerFold, sweepAnswerFolds } from "./answer_fold.js";
import { installAgentRuns } from "./agent_runs.js";
import { sweepSessionPrefs } from "./session_prefs.js";
import { installDetailsMotion } from "./details_motion.js";
import { installReviseStacks } from "./revise_stack.js";
import { createReviseArm } from "./revise_arm.js";
import { createMessageActions } from "./message_actions.js";
import { createQuestionCards } from "./question_cards.js";
import { PROMPT_LINE_PX, PROMPT_MIN_PX } from "./composer_size.js";
import { mountComposer } from "./composer_mount.js";
import { createDrafts } from "./drafts.js";
import { continuedDrafts } from "./draft_follow.js";
import { hasHistory, historyLoader } from "./participant_history.js";
import { createResend } from "./resend.js"; // an earlier page's unanswered lines, once the open session is read
import { watchLeaving } from "./page_leaving.js";
import { createCommandList } from "./command_list.js";
import { sessionHash } from "./route.js";
import { createViews } from "./views.js";
import { wirePages } from "./pages_wiring.js";
import { wireEdits } from "./edits_wiring.js";
import { createOwnerClaim } from "./owner_claim.js";
import { createOwnerVerify } from "./owner_verify.js";
import { scopeDir, scopeTemplate } from "./scope.js";
import { createProjectPicker } from "./project_picker.js";
import { render } from "./vendor/lit-html.js";
import { shouldFollowScroll } from "./scroll.js";
import { createStripHidden } from "./strip_hidden.js";
import { waitingOn } from "./notify.js";
import { applySessionEvent } from "./sessions_list.js";
import { createNotifications } from "./notifications.js";
import { renameShown, tabTitle, topBarTitle } from "./session_title.js";
import {
  appendAboveLiveTiming, mergeTiming, normalizeTiming,
} from "./timing.js";
import { createLiveTurn } from "./live_turn.js";
import { answerRefsOf, applyFinalAnswer, pairAnswerRefs, setAnswerRefs } from "./answer_refs.js";
import { installRefClicks } from "./refs.js";
import { linkRefs, touchedFiles } from "./ref_scan.js";
import { createInitRow } from "./init_row_view.js";
import { wireAway } from "./away_wiring.js";
import { newClientId } from "./turn_events.js";
import { applyConfirm } from "./commands.js";
import { startCommands } from "./start_commands.js";
import { createComposerCommands } from "./composer.js";
import { createStreamHandlers } from "./stream_handlers.js";
import { createListsView } from "./lists_view.js";
import { createDeliveryControl, QUEUE_NEEDS_WORKER } from "./delivery_line.js";
import { createComposerMode } from "./composer_mode.js";
import { liveSlots } from "./stage_model.js";
import { currentGen } from "./turn_model.js";
import { toolName } from "./activity.js";
import { createDockReserve } from "./dock_reserve.js";
import { createToasts } from "./toasts.js";
import { createUnqueue } from "./unqueue.js";
import { wireCommandStop } from "./command_stop.js";
import { createStartPage } from "./start_page.js";
import { createSessionActions } from "./session_actions.js";
import { createStopSheet } from "./stop_sheet.js";
import { createDeleteSheet } from "./delete_sheet.js";
import { createVersionNotices } from "./version_notices.js";
import { createRename } from "./session_rename.js";
import { createSendTurn } from "./send_turn.js";
import { createSessionSync } from "./session_sync.js";
import { createSessionView } from "./session_view.js";
import { createMarkdownTip } from "./markdown_tip.js";
import { IMAGES_NOT_HERE } from "./images.js";
import { withoutStaleParams } from "./stale_params.js";
import { createViewer } from "./viewer.js";
import { createPictureViewer, thumbPicture } from "./picture_viewer.js";
import { createParticipantMain } from "./participant_main.js";
import { createPeers } from "./peer_data.js";
import { getPeerMessage, unpairPeer } from "./peer_mailbox_api.js";
import { peerStatusCommand } from "./peer_chip.js";
import { createPeerLinks } from "./peer_links.js";
import { createViewerTurn } from "./viewer_turn.js";
import { damagedNotice } from "./damaged_session.js";

// A link's #code= (behind an auth proxy): traded for the cookie before
// anything else runs; the page reloads without it.
// This page has a session already: the trade would replace it (a link
// someone sent to swap this browser's session for theirs), so ask first.
if (fragmentCode(globalThis.location?.hash)
    && await tradeFragmentCode({ ask: () => globalThis.confirm(REPLACE_SESSION_TEXT) })) await new Promise(() => {});
// A query parameter the page no longer reads (?view=, the removed turn
// view's) leaves the address bar, so the next bookmark is clean.
const staleFree = withoutStaleParams(location.search);
if (staleFree !== null) history.replaceState(null, "", location.pathname + staleFree + location.hash);
// Signed out (the proxy's session or chi's token): a banner, or one reload.
const authLost = createAuthLost();
onAuthLost(authLost);

const $ = (s) => document.querySelector(s);
// Who looks and what they may do (viewer.js): every owner-only control and call asks it.
const viewer = createViewer(document.body);
const pictures = createPictureViewer({ el: $("#lightbox") }); // a picture over the page (picture_viewer.js)
const topStripEl = $("#topStrip");
const allListEl = $("#allList");
const historyEl = $("#history");
const emptyEl = $("#empty");
const composerEl = $("#composer");
viewer.controls([composerEl, $("#composeGrip"), $("#deliveryLine")], "send"); // the composer is send's (and handleSendTurn)
// The open session's title in the top bar, when no strip card in sight
// shows it; the tab's base ("Chi · <project>"), set by renderScope.
const sessionTitleEl = $("#sessionTitle");
const sessionTitleRowEl = $("#sessionTitleRow");
const titleRenameBtn = viewer.control($("#titleRenameBtn"), "rename");
let tabBase = null;
let tabShown = null;
const infoTextEl = $("#infoText");
// The bundles' declared session_bar panels (plugin_panel.js), from each GET …/context read below; a view panel asks its command held.
const panelChips = createPanelChips({ el: infoTextEl, session: () => store.selected, onChange: () => store.touch("infoBar"),
  ask: (id, line, opts) => sendCommand(id, line, opts), restart: (id) => restartSession(id), toast: (...args) => showToast(...args) });
// The open session's attached context, in its own row of the session bar
// (updateInfoBar redraws #infoText every tick; the chips keep their popover).
const contextChips = viewer.can("context") ? createContextChips({
  el: $("#contextChips"), onRead: (data) => { panelChips.read(data); messageActions?.read(data); if (data.out_bundles) store.update({ current: { outBundles: data.out_bundles } }); },
  api: { list: listContext, show: getContext, detach: detachContext, message: getPeerMessage, unpair: unpairPeer,
         command: (id, line) => sendCommand(id, line, { clientId, card: true }).then(() => store.selected === id && followWokenWorker()) },
  toast: (text) => showToast(text),
  // A paired peer's one chip (peer_chip.js): its exchanges are the peers model's (below).
  peers: () => peers,
  peerActions: { status: (name) => peerStatusCommand(store.current.commands, name), run: (line) => runSessionCommand(line),
                 drawn: (id) => peerLinks.hasSend(id), jump: (id) => peerLinks.showSend(id) },
}) : null;
// The open session's ⚙ chip and panel; picks run in its worker.
let thinkingModelRows = [];
const settingsControl = viewer.can("session_controls") ? createSettingsControl({
  el: infoTextEl,
  summaries: () => (store.selected ? { thinking: store.current.thinking, reasoningHistory: store.current.reasoningHistory,
                                       llmContext: store.current.llmContext, modelThinking: thinkingModelFor(thinkingModelRows, store.current.model, store.current.modelAlias) } : null),
  session: () => store.selected,
  running: () => liveTurn.running,
  run: (line) => runSessionCommand(line),
}) : null;
// ⋯ on the info bar, and its menu: the chips and buttons the row has no room for; and the bar's other buttons (Continue: sessions too).
const [continueBtn, archiveBtn, stopBtn, deleteBtn, moreBtn] = viewer.controls([viewer.control($("#infoContinueBtn"), "sessions"),
  ...["#infoArchiveBtn", "#infoStopBtn", "#infoDeleteBtn", "#infoMoreBtn"].map($)], "session_controls");
// Delete on a chained session turns the panel into the delete sheet
// (session_actions.js deleteIn); sessionActions is made below.
const moreSheet = moreBtn ? createMoreSheet({ el: $("#infoBar"), button: moreBtn, session: () => store.selected, hash: sessionHash,
                                             onDelete: (id, host) => sessionActions.deleteIn(id, host) }) : null;
// The bar's fold (bar_fold.js): one row, what doesn't fit folded into ⋯. A
// resize, the fonts or a zoom refolds it by itself: ⋯ follows on the redraw.
const barFold = createBarFold({ barEl: $("#infoBar"), keysFor: barItemKeys, onChange: () => store.touch("infoBar") });
// The open session's participants' names and claim links (participants_feed.js); their panel is the bundle's view panel.
const participantsControl = viewer.can("participants_admin") ? createParticipantsFeed({
  session: () => store.selected, api: { list: listParticipants },
  // An older prompt drawn before the list came says "a participant": named now.
  onNames: () => {
    nameUnnamedBadges(document);
    nameVerdictCards(historyEl, (author) => { const badge = authorBadge(author); return badge && !badge.unnamed ? badge.name : null; });
  },
}) : null;
const leaving = watchLeaving(); // the page's end, for the start page and the drafts
// The start page's model picker, ⚙ panel and 🧰 list (start_page.js).
const startPage = createStartPage({
  leaving,
  pickEl: $("#modelPick"),
  panelEl: $("#modelPanel"),
  searchEl: $("#modelSearch"),
  listEl: $("#modelList"),
  composerEl: $("#composer"),
  centerEl: $("#center"),
  settingsEl: $("#settingsNew"),
  llmContextEl: $("#llmContextNew"),
  thinkingEl: $("#thinkingNew"),
  toolkitBtnEl: $("#toolkitBtn"),
  toolkitEl: $("#toolkitNew"),
  selected: () => store.selected,
  state: () => store.current,
  running: () => liveTurn.running,
  sessions: () => store.sessions,
  run: (line) => runSessionCommand(line),
  focusPrompt: () => focusPrompt(), fitPrompt: () => fitPrompt(),
  toast: (text) => showToast(text),
  listModels, onModels: (rows) => { thinkingModelRows = rows; store.touch("infoBar"); settingsControl?.refresh(); },
});
const markdownWarningEl = $("#markdownWarning");
// While web.markdown is off: how to turn it on, until dismissed here.
const markdownTip = createMarkdownTip($("#markdownTip"));
// What the page renders that a notice may stand in for (the server's
// Web::Capabilities, next to markdown_warning); a notice it names isn't
// drawn (shownElsewhere). An older server sends none: every notice shows.
// And whether this request's viewer can open a path in this machine's
// editor (per request), with the editor's URL template (editor_url) next
// to it: refs.js's actions read both (refEditor).
let pageCapabilities = {};
let pageEditorUrl = null;
const promptEl = $("#prompt");
const actionBtn = $("#actionBtn");
const [attachBtn, attachInput] = viewer.controls([$("#attachBtn"), $("#attachInput")], "images");
const composeHintEl = $("#composeHint");

// The open session (store.selected), its fields (store.current: session_state.js;
// forgetSession() starts them over) and every card (store.sessions, the hub's
// projection): session_store.js. Read store.current fresh after every await.
// A write redraws what reads it (the redraws are registered below, before
// the page's first draw); an input the store doesn't hold calls
// store.touch(name).
const store = createSessionStore({ initial: emptySessionState() });
// An invited person's link (participant_main.js): made when <body> carries the grant's session (data present).
const participant = document.body.dataset.session ? createParticipantMain({ body: document.body, topBar: $("#topBar"), infoBar: $("#infoBar"),
  composer: $("#composer"), store, running: () => liveTurn.running, stage: { redraw: () => turnDom.redraw?.() }, read: (id) => getSession(id),
  onClosed: () => reviseStacks?.decorate() }) : null;
const viewerTurn = createViewerTurn({ viewer, participant }); // the running turn's and the answers' controls by privilege
// The page actions the open session's worker must support (feature_gates.js),
// the store's featureGates redraw: a gate's redraw runs when its answer
// flips (a restart brings the feature, the worker goes). forgetSession and
// renderSessionView prime them: the history they draw has the answer already.
const featureGates = createFeatureGates([
  // Verify fresh on a verdict's card.
  {
    name: "verify",
    unavailable: (cur) => verifyWorkerUnavailable(cur.workerFeatures, cur.bridgeUp),
    redraw: () => redrawFresh(historyEl, ownerVerify.freshState()),
  },
  // Revise on an answer and the composer's Revising chip (revise_stack.js).
  {
    name: "revise",
    unavailable: (cur) => viewerTurn.reviseGate(cur.workerFeatures, cur.bridgeUp),
    redraw: () => reviseArm.redraw(),
  },
  // The objectives' Where are we? (objectives_track.js).
  { name: "objectivesTrack", unavailable: (cur) => trackWorkerUnavailable(cur.workerFeatures, cur.bridgeUp), redraw: () => objectives.redraw() },
]);
featureGates.prime(store.current);
// The open session's id, for the stale-answer guards (latest.js stillOn).
const openId = () => store.selected;
// The draft on view: the open session's, "" the start page's (drafts.js).
const shownDraft = () => store.selected ?? "";
// What the next Send is for instead of a message: a Revise (revise_arm.js),
// or a bundle's button on an answer (message_actions.js). Arming one drops the other.
let reviseStacks = null;
let messageActions = null;
const reviseUnavailable = () => viewerTurn.reviseGate(store.current.workerFeatures, store.current.bridgeUp);
const reviseArm = createReviseArm({
  chipEl: $("#reviseChip"), historyEl, unavailable: reviseUnavailable, text: viewerTurn.reviseOffText,
  decorate: () => reviseStacks?.decorate(), onArm: () => messageActions?.disarm(), focus: () => focusPrompt(),
});
let annotateBar = null;
// The session list's stream (GET /api/events); null while the page falls
// back to fetching (a chi web without a hub).
let eventsControl = null;
// The running turn's texts on the page (the turn output dedupe).
const shownTexts = createShownTexts();
const markdownPlace = createMarkdownPlace({
  capabilities: () => pageCapabilities,
  renderText: viewer.can("render") ? renderText : null,
  roots: () => turnRoots(),
  touchedFiles,
  currentDir: () => store.current.dir,
  linkRefs,
  applyFinalAnswer,
  findInTurnRoots: (selector) => findInTurnRoots(selector),
  normalize,
  pairAnswerRefs,
  setAnswerRefs,
  answerRefsOf,
});
const { renderMarkdown, pairRefsIn, linkRefsIn, applyFinalMarkdown } = markdownPlace;
// The stage view's working set (web.working_set, or ?working_set=1|0):
// what each turn brought into context, in a rail in the stage, a footprint
// under each finished turn and a "set N" chip in the mem chip's place
// (working_set_view.js).
const wsLine = viewer.can("session_controls") ? (line) => (store.selected ? sendCommand(store.selected, line, { clientId }) : null) : null;
// What chi has of an item (the owner's): the rows' peek and the reader over the stage (ws_reader.js).
const wsPreview = document.body.dataset.workingSet === "1" && viewer.can("working_set_items")
  ? createWorkingSetPreview({ centerEl: $("#center"), session: () => store.selected, state: () => store.current, sendLine: wsLine, renderMarkdown }) : null;
const workingSet = document.body.dataset.workingSet === "1" && viewer.can("working_set")
  ? createWorkingSet({
    historyEl, stageRoot: () => turnDom.root, state: () => store.current, session: () => store.selected, infoEl: infoTextEl,
    onChange: () => store.touch("infoBar"), getWorkingSet, sendLine: wsLine, peek: wsPreview?.peek ?? null, onTimeline: wsPreview?.open ?? null,
  })
  : null;
wsPreview?.attach(workingSet);
document.body.classList.toggle("working-set", !!workingSet);
// Running now (running_wiring.js): the list behind the status chip, and the stopper the stage's stop-task buttons share.
const runningNow = wireRunningNow({ viewer, store, el: infoTextEl });
// The running turn's DOM: the stage pinned above the composer
// (stage_view.js), the turn block (turn_block.js) in its cloud. The
// running-with-no-turn check (stage_missing.js) hangs on its hooks, so it is
// made right after the stage.
let stageMissing = null;
const turnDom = createStageView({
  historyEl,
  isNearBottom: () => atHistoryEnd(),
  sawText: (k) => shownTexts.saw(k),
  sessionId: () => store.selected,
  taskStop: runningNow.taskStop,
  dockEl: $("#dock"),
  centerEl: $("#center"),
  renderMarkdown,
  linkRefs: linkRefsIn,
  workingSet,
  // Stop turn in its status row (disabled until the request settles).
  onCancel: viewer.can("stop_any_turn") || viewer.can("stop_own_turn") ? () => handleCancel() : null,
  canCancel: viewerTurn.canCancel, ownerWait: viewerTurn.ownerWait,
  onHandedOff: (handed) => { reloadCheck.handedOff(handed); stageMissing?.check(); },
  onStageCleared: () => stageMissing?.check(),
  // The quiet signal (stage_stall.js): the stream, what the turn waits on, a joiner's step clock.
  streamLive: () => sessionSync.streamLive(), timingNote: () => liveTurn.timing.note, serverGen: () => liveTurn.serverGen,
});
// The stage's own look at "running, nothing on it" (stage_missing.js): the
// bare status row, the mark and one console line per session visit. A status
// that leaves running, a resize or a composer that changed size looks again.
stageMissing = createStageMissing({ store, turnDom, composerEl });
store.on("infoBar", stageMissing.checkOnStatus);
window.addEventListener("resize", () => stageMissing.check());
if (window.ResizeObserver) new window.ResizeObserver(() => stageMissing.check()).observe(composerEl);
// The open session's cards as data (card_registry.js: fed by the stream's card events and renderSessionView's seed).
const cardRegistry = createCardRegistry();
// The opt-in reload check (web.reload_check): a handed-off turn against a
// reload of it, the counts to chi web (reload_check.js).
const reloadCheck = createReloadCheck({
  enabled: () => document.body.dataset.reloadCheck === "1" && viewer.can("session_controls"),
  sessionId: () => store.selected,
  running: () => liveTurn.running,
  read: (id) => getSession(id),
  render: (data) => sessionView.reloadRender(data),
  cards: () => cardRegistry,
  post: (id, body) => api(`/api/sessions/${id}/reload_check`, { method: "POST", body: JSON.stringify(body) }),
});
// The history's bottom reserve and the toast's place follow the composer
// card and the stage floating over the history (dock_reserve.js).
const { placeToast } = createDockReserve({
  dockEl: $("#dock"),
  centerEl: $("#center"),
  stageEl: turnDom.root,
  historyEl,
  toastEl: $("#toast"),
  modelPanelEl: $("#modelPanel"),
  atHistoryEnd,
});
// Where a running turn's rows can be: the history, and the stage while it
// holds a turn (lookups by id, copy, annotate, card actions).
function turnRoots() {
  return [historyEl, turnDom.root];
}
const systemOneWrongAction = createSystemOneWrongAction({ sessionId: () => store.selected });
if (viewer.can("answer_cards")) turnRoots().forEach((root) => root.addEventListener("click", systemOneWrongAction));
function findInTurnRoots(selector) {
  return turnRoots().flatMap((root) => [...root.querySelectorAll(selector)]);
}
// The open session's peers (peer_data.js, owner only) and their exchange drawn in the conversation (peer_links.js).
const peers = contextChips ? createPeers({ sessionId: () => store.selected, onChange: () => { peerLinks.draw(); contextChips.peersChanged(); },
  hasPeer: () => true }) : null;
const peerLinks = peers && createPeerLinks({ peers, roots: turnRoots, running: () => liveTurn.running, showText: (name) => contextChips.showText?.(name), showMessage: (name, serial, box) => contextChips.showMessage?.(name, serial, box), renderMarkdown });
// The running turn as the page follows it (live_turn.js): whether one
// runs, its timing line and the turns this page saw end (live_timing.js),
// its merges' bubble flags, its turn-end reads.
const liveTurn = createLiveTurn({
  timing: () => store.current.timing,
  // The stage's status row while it holds the turn (the line moves into
  // the history with it), else the history.
  place: (el) => {
    const stageHost = turnDom.timingHost();
    (stageHost || historyEl).appendChild(el);
    return !!stageHost;
  },
  stageToolRunning: () => turnDom.callClockActive?.() ?? false,
  // The stage's quiet signal and tool clock tick with it (?.: a stage_view.js an open tab loaded before).
  onTick: () => { store.touch("infoBar"); turnDom.tick?.(); },
});

// The composer's delivery line while the open session's turn runs
// (delivery_line.js): where a message typed now goes in, and the cut and
// queue links.
const deliveryControl = createDeliveryControl({
  el: $("#deliveryLine"),
  read: () => {
    const turn = turnDom.current().turn || null;
    const running = turn ? turn.gens.flatMap((g) => g.tools).reverse().find((r) => r.status === "running") : null;
    return {
      phase: turnDom.phase() || liveSlots(turn).phase,
      gen: turn ? currentGen(turn) : null,
      tool: running ? { name: toolName(running), startedAt: running.startedAt ?? null } : null,
      cutAfter: liveTurn.cutAfter,
      serverGen: liveTurn.serverGen,
      canQueue: store.current.workerFeatures.includes("delivery"),
      model: store.current.model,
      participantTurn: !!liveTurn.participantTurn, viewerTurn: viewerTurn.viewerTurn(),
    };
  },
  composerEmpty: () => !drafts.has(shownDraft()),
  history: hasHistory(viewer),
  send: (delivery) => handleSendTurn({ delivery }), note: () => messageActions?.hint() ?? null,
});

// This tab's id in the session's events: tells its own prompts from the
// ones other clients (an attached TUI, another tab, reminders) sent.
const clientId = newClientId();
const objectives = createObjectives({
  el: $("#objectivesStrip"), historyEl, session: () => store.selected, running: () => liveTurn.running, holding: () => turnDom.holds(), commands: () => store.current.commands,
  clientId, sendCommand, sendTurn, follow: () => followWokenWorker(), toast: (...args) => showToast(...args),
  canTrack: () => !trackWorkerUnavailable(store.current.workerFeatures, store.current.bridgeUp),
});
// The question and continue cards in the history (question_cards.js).
const questionCards = createQuestionCards({
  sessionId: () => store.selected,
  clientId,
  answers: viewer.can("answer_cards"),
  place: (card) => appendToHistory(card),
  isNearBottom: () => isNearBottom(),
  scrollToEnd: () => { historyEl.scrollTop = historyEl.scrollHeight; },
  removeHintIfEmpty: () => removeHintIfEmpty(),
  askingText: (pq) => turnDom.askingText(pq),
  renderMarkdown,
  linkRefs: linkRefsIn,
  pairRefs: pairRefsIn,
  // The bar's chip reads questionCards.pendingQuestion() (sessionWaits).
  onPending: () => store.touch("infoBar"),
  // The stage's waiting cards as data (stage_waiting.js).
  onArrive: (key, info) => turnDom.expectWaiting?.(key, info),
  onSettled: (key, opts) => turnDom.settleWaiting?.(key, opts),
});
// The history's bubbles (bubbles.js): output, end lines, every client's
// prompts, the recap, warnings and notices, command and note bubbles.
const bubbles = createBubbles({
  historyEl,
  appendToHistory: (el) => appendToHistory(el),
  isNearBottom: () => isNearBottom(),
  turnDom,
  findInTurnRoots: (selector) => findInTurnRoots(selector),
  shownTexts,
  liveTurn,
  selected: () => store.selected,
  clientId,
});
const {
  removeHintIfEmpty, appendChunk, addEndBubble, makeUserBubble, bubbleById, applyPromptOps, showRecap, markRecapStale,
  showGuardrailWarning, showSteers, showHookNotice, addCommandBubble, commandBubble, addNoteBubble, addTimeGap,
} = bubbles;
// The open session's last activity, for the live gap dividers
// (time_gaps.js): renderHistory seeds it, the stream moves it.
const gapClock = createGapClock();
// The plugin cards and a snapshot's notices in the history (cards_place.js).
const cards = createCardsPlace({
  historyEl,
  turnDom,
  findInTurnRoots: (selector) => findInTurnRoots(selector),
  selected: () => store.selected,
  clientId,
  questionCards,
  bubbles,
  followWokenWorker: () => followWokenWorker(),
  isNearBottom: () => isNearBottom(),
});
const { upsertCard, refreshCardBodies } = cards;
turnRoots().forEach((root) => root.addEventListener("click", cards.onCardAction));
// The open session's view (session_view.js): a read drawn, a turn's end,
// the reset for another session; and its sync with the server
// (session_sync.js): select, resync and the stream. Made before the views that
// take their functions (the session actions, the send, the stream handlers);
// the ones made later come in as getters, and each reaches the other lazily.
const sessionView = createSessionView({
  store, historyEl, getSession, clientId,
  liveTurn, turnDom, questionCards, shownTexts, objectives, featureGates, markdownTip, workingSet, wsPreview, gapClock,
  bubbles, cards, markdown: markdownPlace, cardRegistry, peerLinks, pictures, stageMissing,
  capabilities: () => pageCapabilities,
  page: {
    setReviseAnchor: reviseArm.set, renderInitRow: () => initRow.draw(), setMarkdownWarning, setCapabilities, findInTurnRoots, appendToHistory,
    setTurnRunning, mergeTurnTiming, applySessionPayload, turnEndStatus, replaceSelectedCard,
  },
  later: {
    handlers: () => streamHandlers, composer: () => composer, ownerVerify: () => ownerVerify,
    commandList: () => commandList, initTasks: () => initRow.tasks, resetTurnView: () => sessionSync.resetTurnView(),
    drafts: () => drafts, messageActions: () => messageActions, followContinuedDrafts: () => followContinuedDrafts(),
  },
});
const { forgetSession, readTurnEnd, endTurnView } = sessionView;
const sessionSync = createSessionSync({
  store, historyEl, emptyEl, getSession, openStream, tellSlowOpen: (slow) => away?.presence.slowOpen?.(slow),
  liveTurn, turnDom, questionCards, contextChips, participantsControl,
  view: sessionView,
  page: { clearNotice, setSessionHash: (id) => setSessionHash(id), setTurnRunning, setLiveStatus, replaceCard, addEndBubble,
    showDamaged: (id, words) => showNotice(damagedNotice(id, words)), keepSessionHash: (id) => keepSessionHash(id) },
  later: {
    handlers: () => streamHandlers, composer: () => composer, focusPrompt: (opts) => focusPrompt(opts),
    sessionActions: () => sessionActions, ownerClaim: () => ownerClaim,
  },
});
const { select, resync, followSelectedSession, followWokenWorker, workerGone } = sessionSync;
// The enqueued_ids this page sent (from the /turn acks): only these come back
// into the composer when their turn fails.
const sentIds = new Set();
// Own prompt_restored events that came before their /turn ack, by
// enqueued_id: the ack puts that prompt back instead of clearing it.
const earlyRestores = new Map();

// The page's scope (scope.js): ?dir= is the folder a project view came
// from (new sessions start there), else on a bare page chi web's start
// folder (data-scope-dir); the server names its project, if any.
const scope = {
  dir: scopeDir(location.search) || document.body.dataset.scopeDir || null,
  projectName: document.body.dataset.projectName || null,
  projectDir: document.body.dataset.projectDir || "",
  serverDir: document.body.dataset.serverDir || "",
  // The all view's way back to a project view (?from=, or chi web's own).
  backName: document.body.dataset.backName || null,
  backDir: document.body.dataset.backDir || "",
};
// The server refused ?dir (a folder deleted since the link was made).
let scopeError = null;
// The list's first load sweeps the folded answers and the view settings of
// sessions gone since (answer_fold.js, session_prefs.js), once per page.
let foldsSwept = false;
function sweepFoldsOnce() {
  if (foldsSwept) return;
  foldsSwept = true;
  sweepAnswerFolds(store.sessions, { scoped: !!scope.dir });
  sweepSessionPrefs(store.sessions, { scoped: !!scope.dir });
}

// The list by fetching: the fallback when there is no events stream (a
// chi web without a hub, or ?dir the server refused: the 400 is read here).
async function refresh() {
  if (!viewer.can("sessions")) return;
  try {
    store.update({ sessions: await listSessions("updated_at", "desc", { dir: scope.dir }) });
    notifications?.noticeList(store.sessions);
    sweepFoldsOnce();
  } catch (e) {
    if (e.status !== 400 || !scope.dir) throw e;
    scopeError = e.message;
    store.update({ sessions: [] });
    renderScope();
  }
}

// The list as a projection of the hub's events: a snapshot on every
// (re)connect, then upserts and removals. The selected session's owner and
// worker follow its events (a new worker's bridge_up reconnects the stream).
function openSessionEvents() {
  if (!viewer.can("sessions")) return;
  eventsControl = openEvents({
    // The list redraws the lists and the bar (its children chip, its chain's
    // ← → links): store.update({sessions}).
    snapshot: (data) => store.batch(() => {
      versionNotices.notice(data);
      versionNotices.reconnected(data.version);
      pagesUi?.snapshot();
      if (data.chi_update) versionNotices.frame(data.chi_update, { snapshot: true });
      notifications?.noticeSessions("snapshot", data);
      away?.snapshot();
      store.update({ sessions: applySessionEvent(store.sessions, "snapshot", data) });
      sweepFoldsOnce();
      const sess = store.sessions.find((s) => s.id === store.selected);
      if (sess) followSelectedSession(sess);
      followContinuedDrafts();
    }),
    session: (data) => store.batch(() => {
      notifications?.noticeSessions("session", data);
      away?.session(data.session);
      store.update({ sessions: applySessionEvent(store.sessions, "session", data) });
      if (data.session && data.session.id === store.selected) followSelectedSession(data.session);
      followContinuedDrafts();
    }),
    session_gone: (data) => {
      notifications?.noticeSessions("session_gone", data);
      lists.forget(data.id);
      store.update({ sessions: applySessionEvent(store.sessions, "session_gone", data) });
      leaveGoneSession(data.id, "deleted");
    },
    chi: (data) => versionNotices.notice(data),
    chi_update: (data) => versionNotices.frame(data),
    pages: () => pagesUi?.changed(), // a page script made or removed, or a page ran (pages_wiring.js)
  }, {
    dir: scope.dir,
    onError: () => {
      eventsControl = null;
      refresh();
    },
    // The browser gave up after frames: signed out (the proxy's sign-in
    // page answered the reconnect), or chi web went away for a while.
    onClosed: () => {
      eventsControl = null;
      authProbe().then((state) => {
        if (state === "lost") authLost("events");
        else setTimeout(openSessionEvents, EVENTS_REOPEN_MS);
      });
    },
  });
}

const EVENTS_REOPEN_MS = 3000;

// The header's scope chip: "<project> · all" in a project view (all links
// to the same place without ?dir); "all projects" otherwise, with where a
// new session starts on the start page.
function renderScope() {
  const el = viewer.control($("#scope"), "sessions");
  if (el) {
    render(scopeTemplate(scope, { error: scopeError, where: () => ({ hash: location.hash }) }), el);
    el.hidden = false;
  }
  // The tab: "<session title> · Chi · <project>" (updateSessionTitle).
  tabBase = scope.projectName ? `Chi · ${scope.projectName}` : "Chi";
  updateSessionTitle();
}

if (viewer.can("sessions")) createProjectPicker({ el: $("#scope"), scope, scopeError: () => scopeError, api });
// The strip, its pill and grip: the session list's (lists_view.js draws into the hidden strip all the same).
viewer.controls([topStripEl, $("#stripStatus"), $("#stripGrip")], "sessions");

// The session lists (lists_view.js): the strip, all sessions, their cards,
// select mode, the family and chain popovers.
const lists = createListsView({
  doc: document,
  win: window,
  topStripEl,
  allListEl,
  sessions: () => store.sessions,
  selected: () => store.selected,
  scope,
  scopeError: () => scopeError,
  eventsLive: () => !!eventsControl,
  refresh: () => refresh(),
  select: (id) => {
    away?.select(id);
    select(id);
  },
  confirmDelete: (id, options) => confirmDelete(id, options),
  setArchived: (id, archive) => setArchived(id, archive),
  archiveOne: (id, archive) => archiveOne(id, archive),
  updateSessionTitle: () => updateSessionTitle(),
  showToast: (text, action) => showToast(text, action),
  allViewOpen: () => allViewOpen(),
  openAllView: () => openAllView(),
  closeAllView: () => closeAllView(),
  leaveAllView: (hash) => leaveAllView(hash),
  renameShown,
  onRename: () => rename.open(),
  renaming: () => rename.isOpen(),
});

// Continue, Archive, Delete and Stop, and the start page when the open
// session is gone (session_actions.js).
// The Stop sheet first (stop_sheet.js): its buttons are the two ways to stop,
// and the sheet is only shown when the worker has something the user can stop.
const stopSheet = createStopSheet({
  doc: document, win: window,
  stopAll: (id) => sessionActions.stopSelected(id, { stopHolds: true }),
  // The sheet asked already: "Stop session only" is the stop itself.
  stopSession: (id) => sessionActions.stopSelected(id, { asked: true }),
});

// A card's ✕ on a chained session: the delete sheet at the card (delete_sheet.js).
const deleteSheet = createDeleteSheet({ doc: document, win: window });

const sessionActions = createSessionActions({
  selected: () => store.selected,
  store,
  sessions: () => store.sessions,
  setSessions: (list) => store.update({ sessions: list }),
  api: { continueSession, archiveSession, unarchiveSession, deleteSession, deleteChain, deletePlan, stopSession,
         sessionHolds, stopSessionHolds },
  eventsLive: () => !!eventsControl,
  refresh,
  select: (id) => {
    away?.opened(id, { touch: false }); // a continue's new link
    return select(id);
  },
  clearSelection,
  showNotice,
  toast: showToast,
  addCreatedSession,
  // Continue →: the session's draft to the new link (else its opener), then shown once it opens.
  handOverDraft: (from, to, created) => drafts.handOver(from, to, created ? openerText(created) : null),
  revealDraft,
  moveDraft: (from, to) => drafts.move(from, to),
  dropDraft: (id) => drafts.drop(id), waiting: (id) => drafts.waiting(id),
  closeLiveStream: () => sessionSync.closeLive(),
  workerGone,
  stopSheet,
  deleteSheet,
});
// The title's ✎: /title through the chips' path (session_rename.js), the
// input over the title row on screen: the top bar's when it shows the
// title, else the active strip card's (updateSessionTitle decides which).
const rename = createRename({
  doc: document,
  anchor: () => {
    if (!sessionTitleRowEl.hidden) return sessionTitleRowEl;
    const row = topStripEl.querySelector(".card.active .preview-row");
    return row && row.getClientRects().length ? row : null; // not in the All sessions view's hidden strip
  },
  session: () => store.selected,
  titleOf: (id) => lists.sessionsById().get(id)?.title || null,
  shownTitle: () => shownTitle(),
  closePopovers: () => {
    lists.familyPop.close();
    lists.chainPop.close();
  },
  // Not from inside a strip draw (its paintActive repositions, which may
  // close): the held strip catches up after it.
  onClose: () => queueMicrotask(() => lists.catchUp()),
  run: (line) => runSessionCommand(line),
});
titleRenameBtn?.addEventListener("click", () => rename.open());
document.addEventListener("scroll", () => rename.reposition(), true);
window.addEventListener("resize", () => rename.reposition());

const { confirmDelete, leaveGoneSession, continueSelected, archiveOne, setArchived } = sessionActions;

// The pages capability's parts (pages_wiring.js): the pages pill, the Pages list at #/pages, a page at #/p/NAME, the #/p/ links.
const pagesUi = wirePages({ viewer, $, api, toast: (text) => showToast(text), copyText, turnRoots, views: () => views });
// The views by hash: All sessions, a page and the session's own (views.js).
const views = createViews({
  pinnedSession: participant?.sessionId ?? null, canSessions: viewer.can("sessions"), store, lists, topStripEl, pictures, eventsLive: () => !!eventsControl, refresh, updateSessionTitle,
  select, clearSelection, ownerClaim: () => ownerClaim, pages: pagesUi?.pageView ?? null, pagesList: pagesUi?.pagesList ?? null,
  allViewOpened: () => pagesUi?.allViewOpened(), opened: (id) => away?.opened(id), showAnswer: (id) => away?.showAnswer(id),
});
const { allViewOpen, openAllView, closeAllView, leaveAllView, setSessionHash, keepSessionHash, selectFromHash, applyView, pageOpen } = views;
// The page's claim links (owner_claim.js): one opened here, once drawn, and
// annotate's Copy link.
const ownerClaim = createOwnerClaim({
  historyEl, store, claimTarget: () => participantsControl?.claimTarget() ?? null,
  toast: (...args) => showToast(...args), copyText, keepSessionHash,
  home: document.body.dataset.home || "",
});

// The composer's placeholder, hint, buttons and delivery row (composer_mode.js).
const composerMode = createComposerMode({
  els: { body: document.body, prompt: promptEl, hint: composeHintEl, button: actionBtn, attach: attachBtn, empty: emptyEl,
         history: historyEl },
  store, liveTurn, startPage, deliveryControl, fitPrompt, placeToast, steers: viewerTurn.steers,
  blocked: () => !!messageActions?.blocked(),
});

function setTurnRunning(running) {
  // A running turn the stage held none of goes with it (runningWithoutTurn).
  if (!running) turnDom.runningWithoutTurn?.(false);
  store.batch(() => {
    liveTurn.running = !!running;
    // A fresh link's picker goes now, not at the timing re-read after the turn.
    if (running && store.selected) store.update({ current: { turnStarted: true } });
    // liveTurn.running isn't the store's: the composer, the bar and the open ⚙ panel's note read it.
    store.touch("composer");
    store.touch("infoBar");
    store.touch("settingsPanel");
  });
}

// Session status is turn state (idle/running): follow the live stream in the
// info bar and the session's card without a refetch.
function setLiveStatus(status) {
  // Its card gets the new dot and time (withLiveStatus); it keeps its place
  // until the next snapshot or the all view re-sorts (no card jumping under
  // the pointer; a session event replaces it in place too, see sessions_list.js).
  store.setStatus(status, "stream");
}

// Plugins' slow setup still running in the open session's worker (chi.init),
// over the composer; a done line fades (init_row_view.js).
const initRow = createInitRow({ el: $("#initRow"), stillHere: () => stillOn(openId) });

function clearSelection() {
  store.batch(() => {
    store.update({ selected: null });
    setSessionHash(null);
    forgetSession();
    contextChips?.clear();
    participantsControl?.load(null);
  });
  focusPrompt();
}

// A short line on the start page (the open session went away); gone at the
// next session or keystroke.
const noticeEl = $("#notice");
function showNotice(text) {
  noticeEl.textContent = text;
  noticeEl.hidden = false;
}
function clearNotice() {
  noticeEl.hidden = true;
  noticeEl.textContent = "";
}
promptEl.addEventListener("input", clearNotice);
promptEl.addEventListener("input", () => drafts.syncFromView());
// An emptied composer lets go of its Verify claim and its Revise.
promptEl.addEventListener("input", () => {
  if (promptEl.value.trim()) return;
  ownerVerify.clear();
  reviseArm.set(null);
});

function setMarkdownWarning(warning) {
  if (!warning) {
    markdownWarningEl.hidden = true;
    markdownWarningEl.textContent = "";
    return;
  }
  markdownWarningEl.textContent = warning;
  markdownWarningEl.hidden = false;
}

// Both from one payload, together; the body's has-editor class follows. A
// show's viewer narrows the page's (viewer.js); none read (forgetSession) is the stamp's again.
function setCapabilities(capabilities, editorUrl, shownViewer = null, panels = undefined) {
  pageCapabilities = capabilities && typeof capabilities === "object" ? capabilities : {};
  pageEditorUrl = pageCapabilities.editor === true && typeof editorUrl === "string" && editorUrl ? editorUrl : null;
  document.body.classList.toggle("has-editor", pageEditorUrl !== null);
  if (shownViewer) viewer.update(shownViewer);
  else if (!capabilities) viewer.reset();
  participant?.shown(shownViewer, { panels });
}

// Where this page can open a ref (refs.js REF_ACTIONS): not the viewer's capabilities (viewer.js).
function refEditor() {
  return { editor: pageCapabilities.editor === true, editorUrl: pageEditorUrl };
}

// Refs anywhere on the page (a tool row's file, its diff lines, an
// answer's path:line): one listener set; "Copy path" says so in a toast.
installRefClicks(document.body, refEditor, {
  copy: async (text) => showToast((await copyText(text)) ? "Path copied" : "Couldn't copy the path"), whatChiHas: wsPreview?.whatChiHas ?? null,
});

// Sticky-follow scroll: only auto-scroll to the bottom while the user is
// already near it; never yank them back down mid-read. Capture the decision
// BEFORE any DOM mutation that grows the content (new chunk / row / thinking
// delta), so the gap measured is the one the user was sitting at. While the
// stage holds a turn its rows go there: nothing it does moves the history.
function isNearBottom() {
  return !turnDom.holds() && atHistoryEnd();
}

function atHistoryEnd() {
  const { scrollHeight, scrollTop, clientHeight } = historyEl;
  return shouldFollowScroll({ scrollHeight, scrollTop, clientHeight });
}

infoTextEl.addEventListener("click", (e) => {
  if (e.target.closest(".worker-restart")) versionNotices.restart();
  // Pushed as openAllView does, so the view's back returns here.
  if (e.target.closest(".children-chip")) {
    e.preventDefault();
    openAllView();
  }
});
wireModelSwitch({ el: infoTextEl, open: (from) => startPage.openForSession?.(from) }); // the model's name opens its list (model_switch.js)
// The info bar's id: a click copies the full id, which the bar shows only short.
infoTextEl.addEventListener("click", async (e) => {
  if (!e.target.closest(".id") || !store.selected) return;
  showToast((await copyText(store.selected)) ? "Session id copied" : "Couldn't copy the session id");
});

// The owner's Verify (owner_verify.js): verdict cards, Verify fresh, the claim.
const ownerVerify = createOwnerVerify({
  historyEl, store, api, claim: ownerClaim, liveTurn, toast: (text) => showToast(text),
});

// The session bar (info_bar_model.js sessionBar): its buttons, and the
// info line rendered by info_bar.js.
// The open session waits on the user: its card is up, or its summary says so
// (not for a question answered here: the summary is a refresh behind).
function sessionWaits() {
  const summary = waitingOn(store.sessions.find((s) => s.id === store.selected));
  return !!((summary && !questionCards.isResolved(summary.id)) || questionCards.pendingQuestion());
}
function updateInfoBar() {
  annotateBar?.refresh();
  if (participant) return [participant.drawBar(), updateSessionTitle()];
  const { buttons, bar } = sessionBar({
    id: store.selected, state: store.current, sessions: store.sessions, versions: versionNotices.versions(), cardTitle: (s) => lists.cardTitle(s),
    canContinue: !!continueBtn, canRestart: viewer.can("session_controls"), continuing: sessionActions.continuing,
    restarting: versionNotices.restarting, streaming: sessionSync.hasStream(), running: liveTurn.running, waiting: sessionWaits(),
    workingSet: workingSet ? workingSet.chip() : undefined, ...panelChips.bar(), ...edits.bar(), modelSwitch: !!settingsControl && !!startPage.modelsLoaded?.() && typeof startPage.openForSession === "function",
    thinkingModels: thinkingModelRows, runningNow: runningNow.on,
  });
  if (continueBtn) {
    continueBtn.style.display = buttons.continue.shown ? "" : "none";
    continueBtn.disabled = buttons.continue.disabled;
    continueBtn.textContent = buttons.continue.text;
    // The accent on an archived session, where it is the thing to do.
    continueBtn.classList.toggle("accent", buttons.archive.archived);
  }
  if (deleteBtn) deleteBtn.style.display = buttons.delete.shown ? "" : "none";
  if (archiveBtn) {
    archiveBtn.style.display = buttons.archive.shown ? "" : "none";
    archiveBtn.textContent = buttons.archive.text;
    archiveBtn.classList.toggle("archived", buttons.archive.archived);
    archiveBtn.title = buttons.archive.title;
  }
  if (stopBtn) stopBtn.style.display = buttons.stop.shown ? "" : "none";
  // The ⚙ chip only with its panel (session_controls, viewer.js).
  if (bar && !settingsControl) bar.settings = null;
  drawFoldControls();
  // No session: the start page hides the info bar (the storage path is on
  // #/sessions). The session clock ticks every second while a turn runs:
  // lit writes its text alone, the bar's other nodes (a tooltip, a button
  // mid-press) stay.
  renderInfoBar(infoTextEl, bar, $("#scheduleNotice"));
  const { folded, phone } = barFold.update({ bar, buttons });
  moreSheet?.update({ bar, buttons, folded, phone });
  updateSessionTitle();
  // A fresh link's picker follows what the bar follows: its model, its
  // owner, a next link continued from elsewhere.
  startPage.syncModelPick();
}

// The open session's title, once on screen (session_title.js): its strip
// card says it when the strip is shown and has one; else the top bar. The
// browser tab names it too. It follows the card's (openTitle): a chain link
// reads its card's title (cardTitle), whatever opener it was sent.
function shownTitle() {
  if (participant) return participant.title();
  const shown = store.selected ? lists.sessionsById().get(store.selected) : null;
  const first = store.current.firstPreview || "";
  const raw = !store.selected ? "" : openTitle({ shown, first, cardTitle: (s) => lists.cardTitle(s) });
  return raw === "\u2014" ? "" : raw; // "—": no first message yet
}
// The top bar's ✎ follows it (not a plain terminal's session), and an open
// rename input follows the title row on screen (or closes, none showing).
function updateSessionTitle() {
  const title = shownTitle();
  const text = topBarTitle({
    title,
    cardShown: !!topStripEl.querySelector(".card.active"),
    stripHidden: document.body.classList.contains("strip-hidden"),
    allView: allViewOpen(),
  });
  if (sessionTitleEl.textContent !== text) sessionTitleEl.textContent = text;
  if (sessionTitleRowEl.hidden !== !text) sessionTitleRowEl.hidden = !text;
  const renamable = !!text && renameShown(store.current.owner);
  if (titleRenameBtn && titleRenameBtn.hidden !== !renamable) titleRenameBtn.hidden = !renamable;
  const tip = text ? title : "";
  if (sessionTitleEl.title !== tip) sessionTitleEl.title = tip;
  const tab = tabBase === null ? null : tabTitle({ title, base: tabBase });
  if (tab !== null && tab !== tabShown) {
    tabShown = tab;
    if (notifications) notifications.setBaseTitle(tab);
    else document.title = tab;
  }
  rename.follow(store.selected);
  rename.reposition();
}

// The stage takes a running turn's rows (its extras); else the history.
// @return true when the stage took +el+ (it scrolls it into its view itself)
function appendToHistory(el) {
  // (The stage's place first moves a turn still sliding away into the history.)
  if (turnDom.place(el)) return true;
  appendAboveLiveTiming(historyEl, el, liveTurn.timing.el);
  return false;
}

// A turn-end re-read's timing (?tail=1&recent=1: the newest turn's records
// and turn_count) merged into the page's (mergeTiming); when the merge comes
// up short, the whole timing (?timing=1). Never (re)starts live timing: a
// turn that started meanwhile keeps its line and its own active turn.
// @return false when the session changed meanwhile
async function mergeTurnTiming(id, data) {
  const keepActive = () => (liveTurn.running ? store.current.timing.activeTurn : null);
  const merged = mergeTiming(store.current.timing, data);
  store.update({ current: { timing: { ...merged.timing, activeTurn: keepActive() } } });
  if (merged.short) {
    const still = stillOn(openId, id);
    try {
      const full = await getSession(id, { timing: true });
      if (!still()) return false;
      store.update({ current: { timing: { ...normalizeTiming(full.timing), activeTurn: keepActive() } } });
    } catch (_) {
      if (!still()) return false;
    }
  }
  liveTurn.timing.ended = Math.max(liveTurn.timing.ended, store.current.timing.turnRecords.length);
  return true;
}

function setUsedMemories(names) {
  store.batch(() => {
    store.update({ current: { usedMemories: names.slice() } });
    replaceSelectedCard((sess) => ({ ...sess, used_memory_names: store.current.usedMemories.slice() }));
  });
}

// The open session's card replaced by +change(card)+'s copy, in a new list
// (replaceCard). @return whether the list has it
function replaceSelectedCard(change) {
  return replaceCard(store.selected, change);
}

// Session +id+'s card replaced by +change(card)+'s copy, in a new list
// (never changed in place: setStatus and the hub's events replace too).
// @return whether the list has it
function replaceCard(id, change) {
  const i = store.sessions.findIndex((s) => s.id === id);
  if (i < 0) return false;
  const next = store.sessions.slice();
  next[i] = change(next[i]);
  store.update({ sessions: next });
  return true;
}

// A partial re-read of the open session (readTurnEnd, the turn_canceled
// timing re-read): its named +fields+ into the store, read as a full load
// reads them (session_payload.js). Not its status: turnEndStatus. Their
// redraws follow (session_fields.js FIELDS).
function applySessionPayload(data, { fields }) {
  store.update({ current: sessionFieldsFrom(data, fields) });
}

// A turn end's re-read's status, when it carries one (the "turnEnd" rule:
// not over a turn that started meanwhile).
function turnEndStatus(data) {
  const { status } = sessionFieldsFrom(data, ["status"]);
  if (status) store.setStatus(status, "turnEnd", { running: liveTurn.running });
}

// The edits' parts (edits_wiring.js: the ✂ chip, its list, the Model's view), noting the stream's ✂ events.
const edits = wireEdits({ viewer, store, historyEl, infoEl: infoTextEl, lineEl: $("#llmViewLine"), centerEl: $("#center"), api, resync, running: () => liveTurn.running, toast: (text) => showToast(text), send: (id, line) => sendCommand(id, line, { clientId }).then(() => store.selected === id && followWokenWorker()), clientId, run: (line) => runSessionCommand(line), turnDom });
// The stream's event handlers (stream_handlers.js); renderSessionView replays a snapshot through them too.
const streamHandlers = runningNow.observe(edits.observe(observeCards(cardRegistry, viewerTurn.wrapHandlers(createStreamHandlers({
  selected: () => store.selected,
  store,
  clientId,
  capabilities: () => pageCapabilities,
  historyEl,
  liveTurn,
  turnDom,
  shownTexts,
  questionCards,
  contextChips,
  peers,
  workingSet,
  participantsControl,
  placeVerdict: ownerVerify.placeVerdict,
  restoreVerify: (anchor) => ownerVerify.set(anchor),
  restoreRevise: reviseArm.restore,
  sentIds,
  earlyRestores,
  stream: {
    takeGuess: () => {
      const guess = store.current.streamFromGuess;
      store.update({ current: { streamFromGuess: false } });
      return guess;
    },
    restart: () => sessionSync.restart(),
  },
  composer: {
    empty: () => !drafts.has(shownDraft()), commandsRead: () => drafts.commandsRead(),
    // A failed turn's line back: seen, so the composer opens (this visit).
    refill: (text) => drafts.setText(shownDraft(), text, { reveal: true }),
    // One list, the open session's.
    setChips: (list) => drafts.putChips(shownDraft(), list),
  },
  getSession,
  // The page's hooks, passed as they are: function declarations (hoisted)
  // and the views' methods bound above.
  resync, setTurnRunning, setLiveStatus, endTurnView, readTurnEnd, refreshTimingFromSession,
  setUsedMemories, onInitEvent: (type, data) => initRow.onEvent(type, data), findInTurnRoots, applyFinalMarkdown,
  // bubbles.js
  applyPromptOps, showSteers, markRecapStale, appendChunk, makeUserBubble, addEndBubble, commandBubble,
  addCommandBubble, addNoteBubble, showRecap, showGuardrailWarning, showHookNotice, addTimeGap,
  gapClock,
  // cards_place.js
  upsertCard, refreshCardBodies,
  syncModelPick: startPage.commandRan,
  objectivesUpdated: (data) => objectives.update(data),
  cardActionFailed: cards.actionFailed,
  blockFix: (data) => blockFix?.onEvent(data),
})))));

async function refreshTimingFromSession() {
  if (!store.selected) return;
  const id = store.selected;
  const line = liveTurn.timing.capture();
  const still = stillOn(openId);
  try {
    const data = await getSession(id, { tail: true, recent: true, turnId: line.turnId });
    if (!still()) return;
    turnEndStatus(data);
    if (!(await mergeTurnTiming(id, data.timing))) return;
    liveTurn.timing.finishLine(line);
  } catch (_) {}
}

// A session this tab just created: onto the list now, as the events would
// put it (they follow, with its owner and bridge_up).
function addCreatedSession(created) {
  const { bridge_port: _port, ...session } = created;
  store.update({ sessions: applySessionEvent(store.sessions, "session", { session }) });
}

// The drafts by key (drafts.js), as the sends read and write them.
const sendComposer = {
  text: (key) => drafts.text(key), setText: (key, text, opts) => drafts.setText(key, text, opts),
  putChips: (key, list) => drafts.putChips(key, list), move: (from, to) => drafts.move(from, to),
  sending: (...line) => drafts.sending(...line), settle: (...line) => drafts.settle(...line), uploading: (...line) => drafts.uploading(...line),
  chips: (key) => drafts.chips(key), clear: (key) => drafts.clear(key), hidden: (line) => drafts.hidden(line), ownText: (key) => drafts.ownText(key),
  button: actionBtn, fit: fitPrompt, openForVisit: () => openForVisit(), focus: () => focusPrompt(),
};

// /model, !ls … from the composer, and a control's command (the llm ctx
// and thinking chips): composer.js.
const composerCommands = viewer.can("session_controls") ? createComposerCommands({
  session: () => store.selected,
  clientId,
  sendCommand, sent: (id) => away?.sent(id),
  followWokenWorker: () => followWokenWorker(),
  refreshHistory: () => refreshHistory(), resync: () => resync(), note: (line, text) => addCommandBubble({ label: null, line, text }),
  failed: (line, text) => addCommandBubble({ label: null, line, text, failed: true, notice: true }),
  // As send_turn.js says a turn's failure after a switch.
  failedElsewhere: (line, text, id) => showToast(cantText(`run ${line} in ${id.slice(0, 8)}`, text), null, { sticky: true }),
  ownedByTui: () => {
    // The composer and the bar (its continue and stop, the title's ✎) follow.
    store.update({ current: { owner: "tui" } });
  },
  composer: {
    ...sendComposer,
    busy: () => { actionBtn.disabled = true; },
    done: (here) => {
      actionBtn.disabled = store.current.owner === "tui";
      // A chip's command (the info bar) leaves a folded composer folded.
      if (here) focusPrompt({ open: false });
    },
  },
}) : null;

// The bundles' buttons on an answer (message_actions.js), the owner's.
messageActions = contextChips && viewer.can("session_controls") ? createMessageActions({
  chipEl: $("#actionChip"), historyEl, store, clientId, composer: sendComposer, sendCommand,
  onChange: () => store.touch("composer"),
  onArm: () => { reviseArm.set(null); ownerVerify.clear(); openForVisit(); focusPrompt(); },
  toEnd: () => { if (!turnDom.holds()) historyEl.scrollTop = historyEl.scrollHeight; },
  followWokenWorker, leaveGoneSession, sent: (id) => away?.sent(id), toast: showToast,
}) : null;

// The composer's send (send_turn.js): a line into the open session, or a
// new session first on the start page.
const sendTurnControl = createSendTurn({
  session: () => store.selected,
  store,
  running: () => liveTurn.running,
  clientId,
  sentIds,
  earlyRestores,
  api: { createIdleSession, uploadImage, sendTurn },
  verify: () => ownerVerify.anchor(),
  clearVerify: (anchor) => ownerVerify.clear(anchor),
  restoreVerify: (anchor) => ownerVerify.set(anchor),
  // Not while the gate refuses (the chip says so; the line goes as a plain message).
  revise: reviseArm.sending, clearRevise: reviseArm.clear, restoreRevise: reviseArm.restore, messageActions,
  dir: scope.dir,
  startPage,
  takeDelivery: () => deliveryControl.take(),
  composer: sendComposer,
  historyEl,
  turnDom,
  makeUserBubble,
  bubbleById,
  addCommandBubble,
  addCreatedSession,
  select, showNotice,
  followWokenWorker, resync, refreshHistory, leaveGoneSession,
  closesOn: participant?.refused ?? null,
  runCommand: composerCommands ? (...command) => composerCommands.send(...command) : null, continueSession: continueBtn ? continueSelected : null,
  sent: (id) => away?.sent(id),
  toast: showToast,
});
// +delivery+: the composer's choice for a running turn (Alt+Enter: queue;
// a delivery-line link: cut or queue); else the armed one.
function handleSendTurn({ delivery = null } = {}) {
  return viewer.can("send") ? sendTurnControl.send({ delivery }) : undefined;
}

function runSessionCommand(line) {
  return composerCommands?.run(line);
}

// A queue (Alt+Enter) to a worker that can't queue (it would steer): not
// sent, the text kept, a note says why.
function queueRefused(altKey) {
  if (!store.selected || !liveTurn.running || store.current.workerFeatures.includes("delivery")) return false;
  if (!altKey) return false;
  addCommandBubble({ label: null, line: drafts.text(shownDraft()).trim(), text: QUEUE_NEEDS_WORKER, failed: true });
  return true;
}

// The stage's Stop turn (its button stays disabled until this settles).
async function handleCancel() {
  if (!store.selected) return;
  await stopTurn(store.selected, liveTurn.timing.turnId, { resync: () => resync(), onError: (e) => alert(e.message) });
}

// The chi logo: back to the empty start, where the composer makes a new
// session (from all sessions too).
// The start page has its own draft (drafts.js): clearSelection's
// forgetSession shows it, and the session left keeps its own.
viewer.control($("#newBtn"), "sessions")?.addEventListener("click", () => {
  if (allViewOpen() || pageOpen() || views.listOpen?.()) leaveAllView("");
  clearSelection();
  startPage.loadModels({ asked: true });
});

// The empty box: one line in a session, three on the start page.
function promptMinPx() {
  return document.body.classList.contains("has-session") ? PROMPT_LINE_PX : PROMPT_MIN_PX;
}

// The composer (composer_mount.js): the box, its height, image chips, grip
// and fold, ↑/↓ history and keys. The owner's parts come in as hooks: the
// recalled entry's write (drafts.js), the / list's keys, the delivery line's Esc and
// queue, the info bar's drop while folded, typing anywhere.
const composer = mountComposer({
  els: {
    composer: composerEl, prompt: promptEl, button: actionBtn, chips: $("#chips"), attachBtn, attachInput,
    grip: $("#composeGrip"),
  },
  minPx: promptMinPx,
  toast: (text) => showToast(text),
  // A recalled ↑/↓ entry goes through the drafts' writer.
  setText: (text) => drafts.setText(shownDraft(), text),
  // ↑/↓: the owner's prompt history shared with the TUI; a participant's own messages here.
  loadHistory: historyLoader(viewer, { fetchHistory, selected: () => store.selected }),
  imagesOff: viewer.can("images") ? null : IMAGES_NOT_HERE,
  // Alt/Option+Enter: queued for after the running turn (D6), only to a
  // worker that queues (else it would steer): the text stays, a note says why.
  send: ({ queue }) => {
    if (!store.selected) return handleSendTurn();
    if (!queueRefused(queue)) handleSendTurn(queue ? { delivery: "queue" } : {});
  },
  keyFirst: (e) => commandList.handleKey(e),
  // Esc lets go of a choice armed on the delivery line.
  escape: () => deliveryControl.disarm(),
  fold: {
    infoBarEl: $("#infoBar"),
    session: () => store.selected,
    waiting: sessionWaits,
    allViewOpen,
    lightboxOpen: () => pictures.isOpen(),
  },
});
// Bound here, not hoisted: no top-level code above this line may call them.
const { openForVisit, focusPrompt, drawFoldControls } = composer;
// The drafts (drafts.js): the one writer of #prompt and the chips (the mount's, handed over).
const drafts = createDrafts({
  promptEl, view: composer, fit: () => composer.fit(), shownKey: shownDraft, leaving, commands: () => store.current.commands, who: participant ? "participant" : "owner",
  reveal: { openForVisit: () => openForVisit(), focusPrompt: () => focusPrompt() },
  say: (text) => showToast(text, null, { sticky: true }), rearm: ({ verify, revise }) => { if (ownerVerify.anchor() || reviseArm.anchor() || messageActions?.armed()) return; if (verify) ownerVerify.set(verify); if (revise) reviseArm.set(revise); }, // never over one armed since
});
// Hoisted, for the hooks above that name them (called once the page runs).
function fitPrompt() {
  composer.fit();
}
function refreshHistory() {
  composer.refreshHistory();
}

// Edit: the removed text back into session id's draft when it is empty (never over a draft), open or not.
const putBackTo = (text, id) => drafts.putBack(id, text);
// The × on a message queued for after the turn takes it back (unqueue.js).
const unqueue = createUnqueue({
  sessionId: () => store.selected, clientId,
  toast: (text, action, options) => showToast(text, action, options),
  copy: (text) => copyText(text), putBackTo,
});
wireCommandStop({ viewer, roots: turnRoots(), sessionId: () => store.selected, toast: (text) => showToast(text) });
turnRoots().forEach((root) => root.addEventListener("click", (e) => {
  unqueue.onClick(e);
  const img = e.target.closest("img.thumb");
  if (img) pictures.open(thumbPicture(img));
}));

// The / autocomplete (command_list.js): the session's commands while the
// composer holds one "/word"; on the start page the few good as a first line.
const commandList = createCommandList({
  list: $("#commandList"), prompt: promptEl,
  commands: () => (!viewer.can("session_controls") ? [] : !store.selected ? startCommands().offered : store.current.owner !== "tui" ? store.current.commands : []),
  needsWords: () => !store.selected, afterPick: (text) => drafts.setText(shownDraft(), text),
});

stopBtn?.addEventListener("click", () => sessionActions.stopSelected());
deleteBtn?.addEventListener("click", () => {
  if (store.selected) confirmDelete(store.selected);
});
continueBtn?.addEventListener("click", () => continueSelected());
archiveBtn?.addEventListener("click", () => sessionActions.toggleArchiveSelected());

// The open session's draft seen (a continue's new link): the composer opens, the box takes the focus, the caret at the end.
function revealDraft() {
  drafts.setText(shownDraft(), drafts.text(shownDraft()), { reveal: true, focus: true, caretEnd: true });
}

const toasts = createToasts({ el: $("#toast"), onChange: placeToast });
// chi's versions, the update sheet, the worker Restart and the schedule notice's Start (version_notices.js).
// After toasts: openSessionEvents, its first caller, runs at boot.
if (participant) onAuthLost(participant.linkEnded);
const versionNotices = createVersionNotices({
  store, toasts, dialog: $("#updateSheet"), loadedVersion: document.body.dataset.version, noticeEl: $("#scheduleNotice"),
  api: { updateChi, restartWorkers, restartWeb, restartSession },
});

function showToast(text, action = null, options = {}) { toasts.show(text, action, options); }

// Annotate (annotate_bar.js): a selection in the conversation offers
// "Annotate" and the presets (then the built-in Verify: verify_preset.js,
// only in an ended turn's final answer: verify_target.js), which append a
// quote to the composer, the session's plugins' pills
// (chi.annotation, annotate_actions.js), which fill the composer with their
// command line and the quote, or send it at once, and Copy link in a turn
// (owner_claim.js linkFor).
function fillComposer(text) {
  drafts.setText(shownDraft(), text, { reveal: true, focus: true, caretEnd: true });
}
const composerText = () => drafts.text(shownDraft());
// A continue made elsewhere: the draft to the chain's newest link, as Continue → does (draft_follow.js).
function followContinuedDrafts() {
  const skip = (id) => id === shownDraft() || sessionActions.continuing.has(id);
  for (const [from, to] of continuedDrafts(store.sessions, { skip, has: (id) => drafts.has(id) })) drafts.follow(from, to);
}

annotateBar = createAnnotateBar({
  presets: withVerify(parsePresets(document.body.dataset.annotatePresets)),
  disabledPreset: (preset) => preset === VERIFY_PRESET
    && verifyWorkerUnavailable(store.current.workerFeatures, store.current.bridgeUp) ? VERIFY_UNAVAILABLE : null,
  offeredPreset: (preset, source, range) => preset !== VERIFY_PRESET || !!ownerVerify.anchorFor({ source, range }),
  canAnnotate: () => !!store.selected && store.current.owner !== "tui",
  roots: turnRoots,
  isLive: (root) => liveTurn.running && turnDom.containsLive(root),
  onQuote: (text) => fillComposer(appendQuote(composerText(), text)),
  onPreset: (preset, fields) => {
    ownerVerify.set(preset === VERIFY_PRESET ? ownerVerify.anchorFor(fields) : null);
    if (ownerVerify.anchor()) messageActions?.disarm();
  },
  actions: () => annotationActions(store.current.commands),
  running: () => liveTurn.running,
  onAction: (action, fields) => {
    const line = actionLine(action, fields);
    if (action.send) runSessionCommand(line);
    else fillComposer(composerWithAction(composerText(), action, line));
  },
  link: ownerClaim.linkFor,
  onLink: ownerClaim.copyLink, extra: edits.annotate?.extra, onExtra: edits.annotate?.onExtra, // extra: the owner's "Don't send…" (edit_ask.js)
  dock: () => $("#dock"),
});

historyEl.addEventListener("scroll", annotateBar.schedule);
// A command bubble's Apply (CacheConfirm), in the history or in the stage
// (right after a turn): sends the --yes line once; its own bubble answers.
turnRoots().forEach((root) => root.addEventListener("click", (e) => {
  const button = e.target.closest?.("[data-confirm-line]");
  if (button) applyConfirm(button, runSessionCommand);
}));
turnDom.scrollEl.addEventListener("scroll", annotateBar.schedule, true);
turnRoots().forEach((root) => installCopy(root));
// chi-ui blocks (inline_widgets.js) are a core drawer, ahead of the bundles'
// renderers; a picks' Fill reply only fills the composer.
const widgets = createWidgetDrawer({ roots: turnRoots(), composerText, fillComposer });
wireDiagrams({ roots: turnRoots(), sessionId: () => store.selected, drawers: [widgets], renderers: viewer.can("block_renderers"), store, pictures });
const blockFix = wireBlockFix({ viewer, roots: turnRoots(), store, getSession, composerText, fillComposer, linkTextRefs: markdownPlace.linkTextRefs });
// A steps block, a thinking block and the recap open and close by hand
// with their height animated (details_motion.js), in the history and on
// the stage.
installDetailsMotion({ root: document.body, selector: ".turn-work, .bubble.thinking, .bubble.recap" });
// Long answers fold by hand (answer_fold.js), per viewer and session; reports, peer answers and background items (agent_runs.js) start closed.
const projectRoot = () => store.sessions.find((s) => s.id === store.selected)?.project_root ?? null;
installAnswerFold({ historyEl, sessionId: () => store.selected, projectRoot });
installAgentRuns({ historyEl, sessionId: () => store.selected, projectRoot });
// Revise stacks (revise_stack.js): the superseded versions fold to stubs,
// the top answer gets its version chip, a final answer its Revise button.
reviseStacks = viewer.can("revise") || viewer.can("revise_own_turn") ? installReviseStacks({
  historyEl,
  sessionId: () => store.selected,
  projectRoot,
  running: () => (liveTurn.running ? { turnId: liveTurn.timing.turnId || null } : null),
  verifyTurn: (turnId) => (store.current.verdicts || []).some((v) => v.check_turn_id === turnId),
  unavailable: reviseUnavailable, unavailableText: viewerTurn.reviseOffText,
  armed: () => reviseArm.anchor()?.turn_id ?? null, mayRevise: viewerTurn.mayRevise, actions: messageActions,
  onRevise: (anchor) => {
    reviseArm.set(anchor);
    openForVisit();
    focusPrompt();
  },
}) : null;

// While you were away (away_wiring.js): the list over the conversation, and the page's presence with it.
const away = viewer.can("sessions") ? wireAway({
  $, store, scope, drafts, draftKey: shownDraft, atEnd: atHistoryEnd, turnStageEl: turnDom.root, select,
}) : null;

// Notifications (notifications.js): an OS notification and a title count
// when a session needs the user while this tab is not in front. On a
// project's page the Home Screen app's device tidy-up still covers every
// project: it gets a stream of every session of its own (allEvents).
const notifications = viewer.can("push") ? createNotifications({
  button: $("#notifyBtn"),
  scoped: !!scope.dir, presence: away?.presence,
  allEvents: (handlers, opts) => openEvents(handlers, opts),
}) : null;

// The strip hidden or shown (strip_hidden.js): its grip, the saved choice and
// the short window's rule; applied now.
if (viewer.can("sessions")) createStripHidden({
  gripEl: $("#stripGrip"), body: document.body, onApply: () => updateSessionTitle(),
  closeFamilyPop: () => lists.familyPop.close(),
});

// Esc leaves select mode first, then the all-sessions view.
document.addEventListener("keydown", (e) => {
  if (e.key !== "Escape" || !allViewOpen()) return;
  if (lists.selecting.on) {
    if (!lists.selecting.running) lists.leaveSelect();
    return;
  }
  closeAllView();
});
// The redraws the store runs, by name (session_store.js ORDER), after a
// write of what they read (session_fields.js FIELDS; sessions, selected) or
// a touch(). Registered here, once every piece they call exists: a write
// before it (none at load) would redraw nothing.
store.on("lists", () => lists.render());
store.on("paintActive", () => lists.paintActive());
store.on("settingsPanel", () => settingsControl?.refresh());
// The working set's list offers pin only under forget.
store.on("workingSetStrategy", () => workingSet?.strategyChanged());
store.on("workingSet", () => workingSet?.sessionChanged());
store.on("workingSetTokens", () => workingSet?.tokensChanged());
store.on("featureGates", () => featureGates.check(store.current));
store.on("composer", composerMode.update);
store.on("composer", () => objectives.redraw());
// The answers' Revise buttons follow liveTurn.running too (none on the
// running turn's answer), which touches the composer.
store.on("composer", () => reviseStacks?.decorate());
store.on("infoBar", updateInfoBar);

applyView();

// Where sessions live: a footer line under the all-sessions list (the server fills it in).
if (document.body.dataset.sessionsDir) {
  $("#allPath code").textContent = document.body.dataset.sessionsDir;
  $("#allPath").hidden = false;
}

renderScope();
store.batch(() => {
  store.touch("composer");
  store.touch("infoBar");
});
if (viewer.can("models")) startPage.loadModels();
// The list: the hub's stream when the browser has EventSource, else fetched.
if (typeof globalThis.EventSource === "function") openSessionEvents();
else refresh();
// The draft on view from the start (over a value the browser may have put back), before the hash opens a session.
drafts.show(store.selected ?? "");
Promise.resolve(selectFromHash({ load: true })).catch(() => {}).then(() => createResend({
  drafts, api: { sendTurn, sendCommand, getSession }, clientId, who: participant ? "participant" : "owner", session: () => store.selected, sentIds, leaving,
  actions: () => messageActions, addCommandBubble, select, followWokenWorker, resync, refreshHistory, toast: showToast }).run());
