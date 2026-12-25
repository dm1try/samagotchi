// The turn block of a running turn (the stage's cloud, stage_view.js): one
// <details class="turn-work"> per turn holding one <details class="gen">
// per generation, the current one live (open, on top while the turn runs),
// the earlier ones collapsed to one line each. At the turn's end the last
// generation's narration moves out of the block as the answer bubble, so
// markdown, annotate and the turn output dedupe work on a plain bubble.
// The grouping rules live in turn_model.js.
//
// A step is ONE lit-html template (stepTemplate) for the live page and a
// reload: the live view keeps each step's state (its rows, the ticker's
// line, the narration's sentences) and renders the template again when an
// event changed it; lit writes only what changed, so a hand toggle, a
// selection in the thinking and a row's kept parts stay.
//
// lit leaves comment nodes in the DOM (its part markers: <!--?lit$…$-->
// and <!---->), in a live step and in a reloaded history alike. Code that
// walks childNodes (or reads firstChild/lastChild) must skip comments;
// element queries, :empty and textContent are unaffected.
//
// A block that holds one live gen with no thinking and no tool rows hides its
// chrome (CSS :has), so a plain answer streams like today's bubble, and is
// removed at the end: the answer bubble takes its place. A lone step that
// closed with text keeps its chrome: a line steered in after it left it alone
// in the block when the answer went, and its summary is the way to its text.
import { authorBadge, READ_ONLY } from "./participant_names.js";
import { isParticipantAuthor } from "./participant_model.js";
import { html, nothing, render } from "./vendor/lit-html.js";
import { answerRefsOf, setAnswerRefs } from "./answer_refs.js";
import { bindRowRefs } from "./refs.js";
import { openAfterEnd } from "./block_open.js";
import { drawCard, isNoticeCard, leavesBlock, shownElsewhere } from "./card.js";
import { settleOrder } from "./turn_settle.js";
import { routeChunk } from "./chunk_router.js";
import { drawCommandBubble } from "./commands.js";
import { endBubbleTemplate } from "./bubbles.js";
import { drawnKind } from "./turn_drawing.js";
import { failedTurnText, fullTime, normalize, sourceLabel } from "./format.js";
import { thumbsTemplate } from "./images.js";
import { shouldFollowScroll } from "./scroll.js";
import { clientLabel, emptyRetryLine, hookNoticeLabel, isOwn, llmContextNotice, reminderText, steerCutLine } from "./turn_events.js";
import { viewerSelf } from "./viewer_self.js";
import {
  answerBubbleTemplate, commandBubbleTemplate, elementOf, emptyAnswerTemplate, noteBubbleTemplate, shellCommandMessage,
  steerRowTemplate, toolRowInnerTemplate, userBubbleTemplate,
} from "./turn_html.js";
import { cancelLineText, formatDuration, turnGroups, turnTimingText } from "./timing.js";
import { createSentenceFeed } from "./sentences.js";
import { createTicker } from "./thinking_ticker.js";
import * as model from "./turn_model.js";
import { answerGen, turnPieces } from "./turn_pieces.js";
import { linkedLine } from "./notice_links.js";
import { taskCommand, taskStopButton } from "./task_stop.js";
import { footprintTemplate, groupItems, stampHistory } from "./working_set_view.js";
import { groupGaps, timeGapTemplate } from "./time_gaps.js";
import { bubbleFormTemplate, formClasses, hasForm, leftOutStep, sentFoldText, sentSummaryText, sentWork } from "./llm_forms.js";

// ---- The templates: one step, its thinking, its label ----

// Streaming text reaches the page at most this often (docs/internals/web-frontend.md, Frames).
const FLUSH_MS = 100;

// A closed step's summary (model.genLabel). When its head is the words the
// body starts with (the narration's first line, the first call's title)
// and it has calls, the summary is marked .repeats and its parts are
// spans: an open step shows only its calls (index.html), so it doesn't say
// the same words twice. Its text stays genLabel's either way.
function closedLabel(gen) {
  const { head, calls, repeats } = model.genLabelParts(gen);
  if (!repeats || !calls) return { repeats: false, content: model.genLabel(gen) };
  return { repeats: true, content: html`<span class="gen-head">${head}</span><span class="gen-sep"> · </span><span class="gen-calls">${calls}</span>` };
}

// A step's thinking: a collapsed <details> whose summary is "thinking" (a
// live step's ticker: "thinking · <newest sentence>") over its body; a
// thinking-only step's body sits bare under the step's own summary (no wrap
// that would repeat "thinking"). +body+ is the text: a string, or the live
// step's Text node (appended by delta: a selection in it survives).
// +cls+ "bubble thinking" is a plain answer's collapsed thinking block.
function thinkingTemplate({ body, wrapped = true, line = null, cls = "thinking", on = {} }) {
  const inner = html`<div class="thinking-body">${body}</div>`;
  if (!wrapped) return inner;
  const summary = line === null ? "thinking" : html`<span class="thinking-tag">thinking · </span>${line}`;
  return html`<details class=${cls} @toggle=${on.thinkingToggle ?? nothing}><summary @click=${on.thinkingClick ?? nothing}>${summary}</summary>${inner}</details>`;
}

// A step's narration: the live box of complete sentences (one per line,
// the newest last), the live "…" until the first one, or a closed step's
// full text. None when there is nothing to say. A closed step's text is
// set whole (.textContent): its refs (ref_scan.js) split it into spans
// that a text part's update would leave behind. +at+: a reloaded step's
// message index, for its refs (data-answer-at, as an answer's). A
// reloaded step's +rendered+ markdown (its message's html, sanitised on the
// server, as an answer's) shows in place of the text, which it keeps as
// its source (stepText); a live step's renders once it closed
// (markdown_place.js renderStepTexts).
function textTemplate(text, { live, sentences, placeholder, at = null, rendered = null }) {
  if (live && sentences?.length) {
    return html`<div class="gen-text streaming"><div class="narration">${sentences.map((s) => html`<div class="sentence">${s}</div>`)}</div></div>`;
  }
  if (live) return placeholder ? html`<div class="gen-text streaming">…</div>` : nothing;
  if (!text) return nothing;
  if (typeof rendered === "string" && rendered) {
    return html`<div class="gen-text markdown md-compact" data-answer-at=${at ?? nothing} data-copy-source=${text} .innerHTML=${rendered}></div>`;
  }
  return html`<div class="gen-text" data-answer-at=${at ?? nothing} .textContent=${text}></div>`;
}

// What the model reads in place of the step's text and thinking (a dropped step that keeps its calls), from its rows' marks.
// The answer's own step has none: its bubble shows it.
function stepForm(gen) {
  if (gen.answer) return null;
  return gen.tools.find((row) => hasForm(row.edit?.step))?.edit.step || null;
}

// One step, live or reloaded. +gen+: { text, thinking, tools, answer } (a
// taken answer's text is out of the step). The live view's state: +live+
// (open, "step N" by its +index+, no failed mark yet), +open+ (lit sets it
// only when it changes: a hand toggle stays), the +steers+ rows it
// answers, its +items+ (tool rows, notices, cards: nodes or templates; a
// reload's are its rows' nodes), the thinking +body+ node, the ticker's
// +line+, the narration's +sentences+ and "…" +placeholder+, +on+ (the
// click and toggle handlers). A reload's +at+: the step's message index
// (textTemplate).
export function stepTemplate(gen, st = {}) {
  const { live = false, index = 0, open = live, steers = [], items = [], body = gen.thinking, line = null,
    sentences = null, placeholder = false, on = {}, at = null } = st;
  const form = live ? null : stepForm(gen);
  const text = gen.answer ? "" : gen.text || "";
  const label = live ? { repeats: false, content: `step ${index + 1}` } : closedLabel({ ...gen, text });
  const summary = form
    ? html`<span class="llm-orig">${label.content}</span><span class="llm-sum">${closedLabel({ ...gen, text: form.text }).content}</span>`
    : label.content;
  const failed = !live && model.failedCount(gen.tools) > 0;
  // A step left with its thinking only reads "thinking" once.
  const wrapped = live || !!text || gen.tools.length > 0;
  // A step the model doesn't get (llm_view.css: the Model's view hides it, all but a ✂ line, card or steer in it).
  const left = leftOutStep(gen) ? " llm-left-step" : "";
  return html`<details class=${`gen${live ? " live" : ""}${failed ? " has-failed" : ""}${left}${formClasses(form)}`} .open=${open}><summary class=${label.repeats ? "repeats" : nothing} @click=${on.stepClick ?? nothing}>${summary}</summary>${steers}${gen.thinking ? thinkingTemplate({ body, wrapped, line, on }) : nothing}${textTemplate(text, { live, sentences, placeholder, at, rendered: gen.html })}${bubbleFormTemplate(form)}${items.length ? html`<div class="activity-body">${items}</div>` : nothing}</details>`;
}

// A hook's line (hook_notice) as a step's row. data.line is a whole row of
// chi's own (an empty-answer retry), shown as is; data.cls a class of its
// own and data.title its hover (a ✂ row's), data.batch its first edit (a ✂ row's). Its http(s) URLs are links.
function noticeTemplate(data) {
  const cls = "hook-notice" + (data.level === "warn" ? " warn" : "") + (data.cls ? ` ${data.cls}` : "");
  return html`<div class=${cls} title=${data.title || nothing} data-batch=${data.batch || nothing}>${linkedLine(data.line || `${hookNoticeLabel(data.hook)}: ${data.text || ""}`)}</div>`;
}

// +template+ rendered as detached nodes (a fragment).
function nodesOf(template) {
  const frag = document.createDocumentFragment();
  render(template, frag);
  return frag;
}

// ---- A finished block's outline ----

function spanOf(className, text) {
  const span = document.createElement("span");
  span.className = className;
  span.textContent = text;
  return span;
}

// A finished block as its outline (turn_model.js outlineRuns of +gens+, its
// steps in order): each narrated step a one-line row as before, each
// run of steps that said nothing hidden behind one "N steps" fold that
// shows them. The live turn's end and a reload call it alike. The folds sit
// between the steps, not in them (`:scope > .gen` still counts steps), each
// before its run's first step and before that step's lit marker comment, so
// a later render of the step leaves it alone. False when there is nothing
// to outline (no step said anything): the block stays as it is.
export function outlineBlock(blockEl, gens) {
  const runs = model.outlineRuns(gens);
  const steps = blockEl ? [...blockEl.querySelectorAll(":scope > .gen")] : [];
  if (!runs.length || steps.length !== gens.length) return false;
  blockEl.classList.add("outline");
  // A folded step → its fold's opener: a ref's "show in turn" (refs.js
  // showInTurn dispatches ref:reveal on the row before it scrolls) unfolds
  // the run its row is in, or the row stays hidden.
  const unfold = new Map();
  for (const { fold } of runs) {
    if (!fold) continue;
    const folded = fold.map((i) => steps[i]);
    folded.forEach((el) => el.classList.add("folded"));
    const marker = document.createElement("div");
    marker.className = "outline-fold";
    marker.setAttribute("role", "button");
    marker.tabIndex = 0;
    marker.setAttribute("aria-expanded", "false");
    marker.textContent = `${fold.length} step${fold.length === 1 ? "" : "s"}`;
    // The Model's view's count of the fold, when a step in it is left out (llm_view.css swaps them).
    const sent = sentFoldText(fold.map((i) => gens[i]));
    if (sent) marker.replaceChildren(spanOf("fold-all", marker.textContent), spanOf("llm-sum", sent));
    const toggle = () => {
      const open = marker.classList.toggle("open");
      marker.setAttribute("aria-expanded", String(open));
      folded.forEach((el) => el.classList.toggle("unfolded", open));
    };
    folded.forEach((el) => unfold.set(el, () => { if (!marker.classList.contains("open")) toggle(); }));
    marker.addEventListener("click", toggle);
    marker.addEventListener("keydown", (e) => {
      if (e.key !== "Enter" && e.key !== " ") return;
      e.preventDefault();
      toggle();
    });
    const first = folded[0];
    const anchor = first.previousSibling?.nodeType === 8 ? first.previousSibling : first;
    anchor.before(marker);
  }
  blockEl.addEventListener("ref:reveal", (e) => {
    const step = e.target.closest?.(".gen.folded");
    if (step?.parentElement === blockEl) unfold.get(step)?.();
  });
  return true;
}

// ---- The live block ----

// The container seams (the stage composes the block, stage_view.js):
//   blockHost(el)  puts the turn's block in the page (the cloud);
//   follow()       keeps the live part in view, called only when
//                  isNearBottom() said so before the change;
//   placeAnswer(pieces, { plain, blockEl }) puts the promoted answer (a
//                  plain answer's thinking, cards, bubble) in the page;
//   onChange()     after anything in the turn changed (the stage redraws
//                  its slots from current());
//   onThinkingLine(sentence) the live step's ticker showed a new line;
//   taskStop       the page's stopper (task_stop.js): a running task_wait
//                  row gets its stop-task button (none: no button).
// A new step goes on top of the block while the turn runs (chronological()
// restores the order at its end), or last once inOrder() was called (the
// block went into the history mid-turn).
export function createTurnBlock({
  historyEl, isNearBottom, sawText, sessionId, blockHost, follow, placeAnswer,
  onChange = () => {},
  onThinkingLine = () => {},
  taskStop = null,
  thumbs = null,
}) {
  let turn = null;
  let blockEl = null;
  let blockSummaryEl = null;
  let blockStepsEl = null;
  let blockSentEl = null;
  // gen → a step's live state (newStep), its rendered nodes between
  // part.startNode and end.
  const genEls = new Map();
  // Steer rows waiting for the step that answers them (steer()).
  let pendingSteers = [];
  const dirty = new Set();
  // A flush is pending: a timer running (flushTimer) or a frame requested.
  let rafPending = false;
  let flushTimer = null;
  // When the last flush wrote something (performance.now()).
  let lastFlushAt = -Infinity;
  // New steps go last, not on top (inOrder: the block left the stage's
  // cloud for the history, stage_opened.js).
  let inOrder = false;

  function removeHint() {
    const hint = historyEl.querySelector(".hint");
    if (hint) hint.remove();
  }

  function createBlock() {
    removeHint();
    blockEl = document.createElement("details");
    blockEl.className = "turn-work";
    blockEl.open = true;
    blockSummaryEl = document.createElement("summary");
    const line = document.createElement("span");
    line.className = "tw-sum";
    blockStepsEl = document.createElement("span");
    blockStepsEl.className = "turn-steps";
    line.appendChild(blockStepsEl);
    // The Model's view's count (llm_view.css shows it in place of .turn-steps).
    blockSentEl = document.createElement("span");
    blockSentEl.className = "llm-sum";
    blockSentEl.hidden = true;
    line.appendChild(blockSentEl);
    blockSummaryEl.appendChild(line);
    blockEl.appendChild(blockSummaryEl);
    updateBlockSummary();
    blockHost(blockEl);
  }

  function updateBlockSummary() {
    if (blockStepsEl && turn) blockStepsEl.textContent = model.blockSummary(turn, { running: !turn.ended });
    if (!blockSentEl || !turn) return;
    const sent = sentWork(turn);
    blockSentEl.hidden = !sent;
    blockSentEl.textContent = sent ? sentSummaryText(sent, (t) => model.blockSummary(t, { running: !turn.ended })) : "";
  }

  // The step rendered again from its state (stepTemplate). Each live step
  // is its own lit root, not an item of one block template: a new step
  // goes on top and chronological() reorders them, and lit
  // (without the keyed repeat directive, not vendored) matches list items
  // by index, so a block-wide render would hand step N's <details> (and
  // its hand toggle) to another gen. The root's part lives on entry.end
  // (render's renderBefore), so the step's nodes can move anywhere in the
  // page between lit's start marker and that end comment (stepNodes).
  function draw(entry) {
    entry.part = render(stepTemplate(entry.gen, {
      live: !entry.closed, index: entry.index, open: entry.open, steers: entry.steers, items: entry.items,
      body: entry.thinkingText, line: entry.line, sentences: entry.sentences, placeholder: entry.placeholder, on: entry.on,
    }), entry.frag, { renderBefore: entry.end });
    // A closed step that asked a question knows its refs (model.questionRefs):
    // the page pairs them with its text at the turn's end (linkTextRefs).
    const text = entry.closed && entry.gen.refs ? entry.el?.querySelector(":scope > .gen-text") : null;
    if (text && !answerRefsOf(text)) setAnswerRefs(text, entry.gen.refs);
  }

  // A step's nodes (lit's start marker, the <details>, the end marker), to
  // move or remove them together.
  function stepNodes(entry) {
    const nodes = [];
    for (let n = entry.part.startNode; n; n = n.nextSibling) {
      nodes.push(n);
      if (n === entry.end) break;
    }
    return nodes;
  }

  const thinkingWrap = (entry) => entry.el.querySelector(":scope > details.thinking");
  const narrationEl = (entry) => entry.el.querySelector(":scope > .gen-text > .narration");

  function createGenEl(gen) {
    const entry = {
      gen, index: turn.gens.length - 1, frag: document.createDocumentFragment(), end: document.createComment(""),
      part: null, el: null, open: true, toggled: false, closed: false,
      // A plugin's steers merged since the last step: this step answers them.
      steers: pendingSteers, items: [], rows: new Map(),
      // A step after the first shows "…" until its text comes (the first one
      // only for a prompt).
      placeholder: turn.gens.length > 1, sentences: null, feed: createSentenceFeed(),
      thinkingText: null, line: null, ticker: null, tickerTimer: null, thinkingToggled: false, on: null,
    };
    pendingSteers = [];
    // A real click on a summary is a hand toggle: the code's auto-collapse
    // then leaves it as the user left it. A peek at the thinking is per step
    // (the page is for glancing): later steps start closed. The toggle event
    // (queued after <details>.open flips) only scrolls the body to its tail
    // on open.
    entry.on = {
      stepClick: () => { entry.toggled = true; },
      thinkingClick: () => { entry.thinkingToggled = true; },
      thinkingToggle: (e) => {
        const wrap = e.currentTarget;
        const body = wrap.querySelector(".thinking-body");
        if (wrap.open && body) body.scrollTop = body.scrollHeight;
      },
    };
    entry.frag.append(entry.end);
    genEls.set(gen, entry);
    draw(entry);
    entry.el = entry.end.previousElementSibling || entry.frag.querySelector("details.gen");
    const stick = isNearBottom();
    if (inOrder) blockEl.appendChild(entry.frag);
    else blockEl.insertBefore(entry.frag, blockSummaryEl.nextSibling);
    if (stick) follow();
    return entry;
  }

  function stopTicker(entry) {
    if (entry.tickerTimer) { clearTimeout(entry.tickerTimer); entry.tickerTimer = null; }
    entry.ticker?.close();
  }

  // The ticker's newest sentence into the thinking's summary, with a subtle
  // fade on change; the class is removed at close (reload parity: the
  // re-rendered summary is plain "thinking").
  function setThinkingLine(entry, sentence) {
    entry.line = sentence;
    draw(entry);
    const summary = thinkingWrap(entry)?.querySelector(":scope > summary");
    if (summary) {
      summary.classList.remove("thinking-fade");
      void summary.offsetWidth;
      summary.classList.add("thinking-fade");
    }
    onThinkingLine(sentence);
  }

  // Feed the step's ticker from its accumulated thinking; the caller's timer
  // (entry.tickerTimer) shows a pending line when its dwell elapses.
  function feedTicker(gen) {
    const entry = genEls.get(gen);
    const { line, changed, dueIn } = entry.ticker.feed(gen.thinking);
    if (changed) setThinkingLine(entry, line);
    else if (dueIn > 0 && !entry.tickerTimer) {
      entry.tickerTimer = setTimeout(() => {
        entry.tickerTimer = null;
        const r = entry.ticker.tick();
        if (r.changed) setThinkingLine(entry, r.line);
      }, dueIn);
    }
  }

  // Complete sentences into the narration box, which follows its own tail
  // unless the user scrolled up inside it to read (decided before the
  // append: a burst lands several lines at once).
  function addSentences(entry, sentences) {
    if (!sentences.length) return;
    const box = narrationEl(entry);
    const stick = !box || shouldFollowScroll(box, 24);
    entry.sentences = [...(entry.sentences || []), ...sentences];
    draw(entry);
    const drawn = narrationEl(entry);
    if (stick && drawn) drawn.scrollTop = drawn.scrollHeight;
  }

  // The gen's text and thinking into its step. The thinking is appended by
  // delta to one Text node (a selection survives; a full rewrite would drop
  // it) and rewritten only when it shrank (the close's rtrim); the ticker
  // advances from it while the step is live. The live narration goes into
  // the box by complete sentences; a closed gen shows its full text (the
  // close itself, a late chunk via genFor).
  function writeGen(gen, { follow = false } = {}) {
    const entry = genEls.get(gen);
    if (!entry) return;
    if (gen.thinking) {
      const before = entry.thinkingText?.parentNode;
      const stick = follow && before && shouldFollowScroll(before, 24);
      if (!entry.thinkingText) {
        entry.thinkingText = document.createTextNode("");
        entry.ticker = createTicker({ now: () => Date.now(), dwellMs: 1500 });
      }
      const node = entry.thinkingText;
      if (gen.thinking.length > node.length) node.appendData(gen.thinking.slice(node.length));
      else if (gen.thinking.length < node.length) node.data = gen.thinking;
      draw(entry);
      if (stick) before.scrollTop = before.scrollHeight;
      // Late chunks reach closed gens (genFor); their ticker stays still.
      if (!gen.closed) feedTicker(gen);
    }
    if (!gen.text) return;
    if (gen.closed) draw(entry);
    else addSentences(entry, entry.feed.feed(gen.text));
  }

  function cancelTimer() {
    clearTimeout(flushTimer);
    flushTimer = null;
  }

  // Nothing pending from here on. A frame already requested can't be taken
  // back this way: it runs flush with nothing to write.
  function cancelFlush() {
    cancelTimer();
    dirty.clear();
    rafPending = false;
  }

  function flush() {
    rafPending = false;
    cancelTimer();
    // A late frame with nothing to write (a direct flush, a turn's end came
    // first) doesn't count: it would hold back the next first token.
    if (dirty.size) lastFlushAt = performance.now();
    // Runs up to every FLUSH_MS while streaming — must not yank a user who
    // scrolled up to read; only follow when they were already near the bottom.
    const stick = isNearBottom();
    for (const gen of dirty) writeGen(gen, { follow: true });
    dirty.clear();
    if (stick) follow();
    onChange();
  }

  function scheduleFlush(gen) {
    dirty.add(gen);
    if (rafPending) return;
    rafPending = true;
    const wait = lastFlushAt + FLUSH_MS - performance.now();
    if (wait <= 0) {
      requestAnimationFrame(flush);
      return;
    }
    // Still on a frame after the timer: a hidden tab's flush pauses, as it always did.
    flushTimer = setTimeout(() => {
      flushTimer = null;
      requestAnimationFrame(flush);
    }, wait);
  }

  // A closed gen: its final text, collapsed to its label (unless the user
  // opened it by hand), no longer live; its thinking's summary back to the
  // plain "thinking", collapsed unless the user opened it.
  function closeGenEl(gen) {
    const entry = genEls.get(gen);
    if (!entry) return;
    dirty.delete(gen);
    writeGen(gen);
    stopTicker(entry);
    entry.line = null;
    entry.closed = true;
    entry.sentences = null;
    if (!entry.toggled) entry.open = false;
    const wrap = thinkingWrap(entry);
    if (wrap && !entry.thinkingToggled) wrap.open = false;
    draw(entry);
    // The fade gone without a class="" left behind (the reloaded summary has none).
    const summary = thinkingWrap(entry)?.querySelector(":scope > summary");
    if (summary?.classList.contains("thinking-fade")) {
      summary.classList.remove("thinking-fade");
      if (!summary.classList.length) summary.removeAttribute("class");
    }
    // Every generation's text goes into the shown texts (the turn output dedupe).
    const k = normalize(gen.text);
    if (k) sawText(k);
  }

  function apply(r) {
    if (!r) return;
    if (r.closed) closeGenEl(r.closed);
    if (r.opened) createGenEl(r.gen);
    if (r.closed || r.opened) updateBlockSummary();
    onChange();
  }

  // A live tool row is its own element, the reloaded row's template
  // (turn_html.js toolRowInnerTemplate) rendered into it on each event.
  const rowThumbs = thumbs || ((images) => thumbsTemplate(sessionId(), images));
  // A row element → its stop-task button (syncTaskStop).
  const rowStops = new WeakMap();

  // A row, notice or card into the step's activity; a step that wrote no
  // narration before it drops the "…".
  function addItem(entry, item) {
    if (!entry.gen.text) entry.placeholder = false;
    const stick = isNearBottom();
    entry.items.push(item);
    draw(entry);
    if (stick) follow();
  }

  function toolEvent(r) {
    apply(r);
    const entry = genEls.get(r.gen);
    let el = entry.rows.get(r.row.key);
    if (!el) {
      el = document.createElement("div");
      el.className = "activity-row";
      el.dataset.key = r.row.key;
      // What the row ran, for what reads a finished block (objectives_moves.js).
      if (r.row.tool) el.dataset.tool = r.row.tool;
      // Its place in the turn (step.row), for the working set's jump
      // (working_set_view.js): gens and rows are only appended, so it never
      // changes once the row is made.
      el.dataset.at = `${entry.index}.${r.gen.tools.indexOf(r.row)}`;
      stampToolId(el, r.row);
      entry.rows.set(r.row.key, el);
      drawRow(el, r.row);
      addItem(entry, el);
    } else {
      if (!r.gen.text) entry.placeholder = false;
      stampToolId(el, r.row);
      drawRow(el, r.row);
      // A late result in a closed step: its label and failed mark.
      draw(entry);
    }
    updateBlockSummary();
    onChange();
  }

  // The id its output is saved under (the server's ToolIds, "t41"; a live
  // row gets it with its result): what the selection bar's "Don't send"
  // names a row and its step by (edit_ask.js). A row without one (an older
  // session's derived id is never sent) offers no pill.
  function stampToolId(el, row) {
    if (row.tool_id && !el.dataset.toolId) el.dataset.toolId = String(row.tool_id);
  }

  // The row rendered again (lit writes only what changed: a toggled raw
  // command, an opened diff or read and the thumbs stay), its stop-task
  // button in its slot, its plugin refs bound to its title (refs.js).
  function drawRow(el, row) {
    render(toolRowInnerTemplate(row, { thumbs: rowThumbs, stop: syncTaskStop(el, row) }), el);
    bindRowRefs(el, row);
  }

  // The stop-task button of a running task_wait's row (after its title),
  // nothing once the row completes.
  function syncTaskStop(el, row) {
    const taskId = taskStop?.target(row);
    let btn = rowStops.get(el);
    if (!taskId) {
      rowStops.delete(el);
      return nothing;
    }
    if (btn) {
      btn.disabled = taskStop.busy(taskId);
      return btn;
    }
    const command = () => taskCommand(turn?.gens, taskId);
    btn = taskStopButton(taskStop, taskId, { command });
    rowStops.set(el, btn);
    return btn;
  }

  // A hook's line (hook_notice) as a row of the current step, above the row
  // of the call it judged; false with no running turn (app.js shows the
  // bubble then).
  function notice(data) {
    const r = turn && model.notice(turn, data);
    if (!r) return false;
    addItem(genEls.get(r.gen), noticeTemplate(data));
    return true;
  }

  // A plugin's steer (pending_input_merged's steers) as the first row of
  // the step that answers it: it joined the turn after the current step's
  // tools, and the next generation (a new, open step) reads it; the
  // current step collapses when that one starts. Held until then (a turn
  // that ends first puts it in its last step). False with no running turn.
  function steer(data) {
    if (!turn || turn.ended) return false;
    pendingSteers.push(elementOf(steerRowTemplate(data)));
    return true;
  }

  // Held steer rows into the last step (the turn ends without another).
  function flushSteers() {
    const gen = turn.gens[turn.gens.length - 1];
    const entry = gen && genEls.get(gen);
    if (entry) {
      entry.steers = [...entry.steers, ...pendingSteers];
      draw(entry);
    }
    pendingSteers = [];
  }

  // A card shown during the turn (a plugin's, app.js draws it) as a row of
  // the current step, like a notice; false with no running turn (app.js
  // puts it between turns then).
  function card(el) {
    const gen = turn && !turn.ended ? model.currentGen(turn) : null;
    const entry = gen && genEls.get(gen);
    if (!entry) return false;
    addItem(entry, el);
    return true;
  }

  // The answer: the gen's narration leaves the block as a bubble.
  // +endNote+: the notice of a turn that ended with no answer (app.js
  // builds it), placed where the answer bubble would go. +turnId+: a
  // completed turn's id, the bubble's data-answer-turn as a reload's.
  function promote(gen, { endNote = null, turnId = null } = {}) {
    const entry = genEls.get(gen);
    // No text (an empty answer): no bubble.
    let bubble = null;
    if (gen.text) {
      bubble = document.createElement("div");
      bubble.className = "bubble output";
      bubble.textContent = gen.text;
      if (turnId) bubble.dataset.answerTurn = turnId;
    }
    model.takeAnswer(turn, gen);
    draw(entry);
    // Cards and hook notices in a step that goes (below, or with the whole
    // block for a plain answer) stay: before the answer, out of the block,
    // where a reload puts a turn's cards; a notice as the bubble it is
    // between turns. These are lit-rendered nodes taken out of the step:
    // safe only because the step is never rendered again with other items
    // or steers (it is removed, its block goes, or it only closes); such a
    // render would move them back in, and a changed class binding on a
    // notice would drop the "bubble" class added here.
    const leaving = !gen.thinking && gen.tools.length === 0;
    const plain = turn.gens.length === 1 && gen.tools.length === 0;
    const cards = leaving || plain ? [...entry.el.querySelectorAll(".plugin-card, .hook-notice, .steer-row")] : [];
    cards.forEach((el) => { if (!el.classList.contains("plugin-card")) el.classList.add("bubble"); });
    if (leaving) stepNodes(entry).forEach((n) => n.remove());
    if (plain) {
      // A plain answer: no block, the bubble where it was; its thinking, if
      // any, as a collapsed thinking block above it.
      const pieces = [];
      if (gen.thinking) pieces.push(nodesOf(thinkingTemplate({ body: gen.thinking, cls: "bubble thinking" })).firstElementChild);
      pieces.push(...cards);
      if (bubble) pieces.push(bubble);
      else if (endNote) pieces.push(endNote);
      placeAnswer(pieces, { plain: true, blockEl });
      blockEl = null;
      blockSummaryEl = null;
      blockStepsEl = null;
      blockSentEl = null;
    } else {
      placeAnswer(bubble ? [...cards, bubble] : [...cards, ...(endNote ? [endNote] : [])], { plain: false, blockEl });
    }
  }

  // Returns the cards that left the block (card.js leavesBlock), detached:
  // app.js puts them after the turn's end line. +endNote+ (a completed turn
  // with no answer): its notice, in the answer's place; left unplaced
  // with no turn to end (app.js then shows it itself). +turnId+: the
  // turn's id (app.js: the live timing's, from turn_started), the key of a
  // completed turn's answer; the bubble keeps it through the stage's
  // hand-off (the same node moves).
  function turnEnded({ kind, endNote = null, turnId = null }) {
    // Once per turn: a second end (a re-dispatched event) would promote again.
    if (!turn || turn.ended) return [];
    // A completed turn's answer is its last generation's text; a one-step
    // turn without tools leaves the block in any case (canceled, it is the
    // partial text bubble): turn_pieces.js answerGen.
    const last = answerGen(turn, kind);
    if (pendingSteers.length) flushSteers();
    apply(model.turnEnded(turn));
    if (last) promote(last, { endNote, turnId: kind === "completed" ? turnId : null });
    else if (endNote) placeAnswer([endNote], { plain: false, blockEl });
    const kept = [];
    if (blockEl) {
      updateBlockSummary();
      // Its tool calls, counted (the run line's "N calls", agent_runs.js:
      // never parsed from the summary's words); stamped before `done`, whose
      // class change is what the history's observers settle on.
      blockEl.dataset.calls = String(turn.gens.reduce((n, gen) => n + gen.tools.length, 0));
      blockEl.classList.add("done");
      // How it ended (completed, canceled, failed), live and reloaded alike.
      blockEl.dataset.end = kind;
      // The outline (turn_model.js outlineRuns), for when it is opened. Closed
      // as a reload draws it, unless the turn was cut short (block_open.js).
      // The stage decides again as the block reaches the history.
      chronological();
      const outlined = outlineBlock(blockEl, model.blockGens(turn));
      blockEl.open = openAfterEnd(kind, outlined);
      for (const el of blockEl.querySelectorAll(".plugin-card")) {
        if (leavesBlock({ warn: el.classList.contains("warn"), kind })) kept.push(el);
      }
      kept.forEach((el) => el.remove());
    }
    cancelFlush();
    onChange();
    return kept;
  }

  // The steps back in chronological order (they ran newest first); a fold
  // (outlineBlock) stays before its run's first step.
  function chronological() {
    if (!blockEl || !turn) return;
    for (const gen of turn.gens) {
      const entry = genEls.get(gen);
      if (entry?.el.parentNode !== blockEl) continue;
      const nodes = stepNodes(entry);
      const fold = nodes[0].previousSibling;
      if (fold?.classList?.contains("outline-fold")) nodes.unshift(fold);
      blockEl.append(...nodes);
    }
  }

  function reset() {
    turn = null;
    blockEl = null;
    blockSummaryEl = null;
    blockStepsEl = null;
    blockSentEl = null;
    // Clear every ticker timer before the map goes (a live step mid-dwell).
    for (const entry of genEls.values()) stopTicker(entry);
    genEls.clear();
    pendingSteers = [];
    cancelFlush();
    lastFlushAt = -Infinity;
    inOrder = false;
  }

  return {
    turnStarted(data) {
      reset();
      turn = model.newTurn();
      createBlock();
      // A participant's turn says so on its block (a reload's: drawnGroupPieces).
      if (isParticipantAuthor(data.author || data.origin?.author)) blockEl.dataset.participant = "1";
      const r = model.turnStarted(turn);
      apply(r);
      if (data.prompt) {
        const entry = genEls.get(r.gen);
        entry.placeholder = true;
        draw(entry);
      }
    },
    // +now+: the page's clock at a live start (stream_handlers.js), null
    // for a replayed one.
    generationStarted(data, now = null) {
      if (!turn) this.turnStarted({});
      apply(model.generationStarted(turn, data.iteration ?? null, now));
    },
    chunk({ text, thinking, iteration, now = null }) {
      if (!text && !thinking) return;
      if (!turn) this.turnStarted({});
      const r = model.chunk(turn, { text, thinking, iteration, now });
      // A step's edge shows now; the text, and the stage's refresh that goes
      // with it, wait for the flush (apply's onChange would refresh per frame).
      if (r.opened || r.closed) apply(r);
      scheduleFlush(r.gen);
    },
    // A dropped stream's step, or a too long request's, asked again
    // (generation_retrying with restarted): its gen's thinking and narration so far go, the step
    // shows "…" until the new stream's text comes.
    generationRestarted(data) {
      if (!turn) return;
      const r = model.generationRestarted(turn, data?.iteration ?? null);
      const entry = r && genEls.get(r.gen);
      if (!entry) return;
      dirty.delete(r.gen);
      stopTicker(entry);
      Object.assign(entry, { thinkingText: null, line: null, ticker: null, sentences: null, placeholder: true,
        feed: createSentenceFeed() });
      draw(entry);
      onChange();
    },
    generationCompleted() {
      if (!turn) return;
      const r = model.generationCompleted(turn);
      if (!r) return;
      // The text lands at the next flush; a generation can end before one
      // runs (inside FLUSH_MS, a hidden tab).
      writeGen(r.gen);
      // The remainder is the step's last line: narration without a final
      // period ("Let me check the shell first") would otherwise never show.
      const entry = genEls.get(r.gen);
      if (entry && r.gen.text && !r.gen.closed) addSentences(entry, entry.feed.flush(r.gen.text));
    },
    toolStarted(data) {
      if (!turn) this.turnStarted({});
      toolEvent(model.toolStarted(turn, data, Date.now()));
    },
    toolCompleted(data) {
      if (!turn) this.turnStarted({});
      toolEvent(model.toolCompleted(turn, data, Date.now()));
    },
    turnEnded,
    notice,
    steer,
    card,
    flush,
    // The live gen's narration box shows complete sentences, its thinking is
    // appended by delta (the ticker); a selection in either is refused while
    // the step is live — the quote lands once it closes (then on the full
    // text).
    containsLive(el) {
      const gen = turn && model.currentGen(turn);
      const entry = gen && genEls.get(gen);
      if (!entry) return false;
      const text = entry.el.querySelector(":scope > .gen-text");
      return !!text?.contains(el) || !!entry.thinkingText?.parentNode?.contains(el);
    },
    reset,
    // For the stage that composes the block: the turn's model and block, a
    // step's elements by index, and the steps back in chronological order.
    current() { return { turn, blockEl }; },
    // The running turn's asking reply (turn_model.js askingText): what a
    // question or approval card keeps once answered.
    askingText: () => model.askingText(turn),
    // A question's refs (its pending question's) on the step that asks it.
    questionRefs(refs) {
      if (turn) model.questionRefs(turn, refs);
    },
    step(i) {
      const entry = turn && genEls.get(turn.gens[i]);
      return entry ? { el: entry.el, summary: entry.el.querySelector(":scope > summary"), thinkingWrap: thinkingWrap(entry) } : null;
    },
    chronological,
    // From now on the steps are in order: the ones so far, and each new
    // one last.
    inOrder() {
      chronological();
      inOrder = true;
    },
  };
}

// ---- A reload ----

// The text of a reloaded block's step +iteration+ (1-based, as the snapshot's
// cards count), "" when it has none: a reloaded question card's asking
// reply, as written (a rendered step keeps it as data-copy-source).
export function stepText(block, iteration) {
  const step = block?.querySelectorAll(":scope > .gen")[Number(iteration) - 1];
  const text = step?.querySelector(":scope > .gen-text");
  return text?.getAttribute("data-copy-source") ?? text?.textContent ?? "";
}

// ---- A drawn turn ----

// A drawn turn's card: the snapshot's card of its id when the page has it
// (+cards+: CardStore's, its latest version, an update after the turn too,
// as live shows it), else the drawing's with its buttons off. Where it
// goes is the drawing's (drawnTurnNodes).
function drawnCardEl(event, cards) {
  const stored = (cards || []).find((c) => c?.type === "card" && String(c.id) === String(event.id));
  const card = stored ? { ...stored, in_turn: true } : event;
  const el = drawCard(document.createElement(isNoticeCard(card) ? "details" : "div"), card);
  // The drawing's own copy (no CardStore card: capped out, or its file
  // gone) can't tell whether its buttons still mean anything: off. A
  // CardStore card's buttons are as CardStore lists them (it drops the
  // dead ones itself: an earlier worker's, a turn that left nothing), as
  // live leaves them.
  if (!stored) el.querySelectorAll(".card-action").forEach((button) => { button.disabled = true; });
  return el;
}

// A drawn turn's question, before its card is placed (cards_place.js
// placeResolvedQuestion replaces it; placeSnapshotCards drops one whose
// question never came).
function questionSlot(id) {
  const el = document.createElement("div");
  el.className = "question-slot";
  el.dataset.questionSlot = String(id);
  return el;
}

// +pieces+ (turn_settle.js settleOrder) as their entries, with each +loose+
// card (one that waited later, or no step took) before the first piece that
// arrived after it.
function placedPieces(pieces, els, loose) {
  const out = [];
  const rest = [...loose];
  for (const piece of pieces) {
    while (rest.length && rest[0].at < piece.at) out.push(rest.shift().entry);
    const entry = els.get(piece.at);
    if (entry) out.push(entry);
  }
  return [...out, ...rest.map((x) => x.entry)];
}

// A drawn turn's pieces (+group+: turnGroups' drawn group, its drawing
// {events, end}), drawn by the live turn block itself: its events go
// through the block's own handlers as the stream handlers send them live
// (stream_handlers.js, the stage's view), so the steps, their rows,
// notices, steers and in-turn cards are where live put them, then the
// turn ends as live ended it. What live put beside the block (the stage's
// extras: a reminder's bubble, a merged line's, a card that asks or
// warns) comes back in arrival order. A merged line and the answer are
// drawn from their saved items (their markdown, refs, keys), the steps'
// texts take their items' markdown and refs.
// @return {block, extras: [{el} | {merged: index}], answer: [nodes], end, kept: [nodes]}
function drawnTurnNodes(group, items, { thumbs, capabilities = {}, cards = null }) {
  const { events = [], end = {} } = group.drawing || {};
  const kind = drawnKind(end);
  let blockEl = null;
  const answer = [];
  const extras = [];
  const view = createTurnBlock({
    historyEl: document.createElement("div"), isNearBottom: () => false, sawText: () => {}, sessionId: () => null,
    thumbs: (images) => thumbs(images), follow: () => {},
    blockHost: (el) => { blockEl = el; },
    placeAnswer: (pieces, { plain }) => {
      if (plain) blockEl = null;
      answer.push(...pieces);
    },
  });
  const merged = [...(group.merged || [])];
  // What live put beside the block, in the order it left (turn_settle.js):
  // each piece's element by its event's index; a loose card (no step took it).
  const settled = settleOrder(events);
  const pieceEls = new Map();
  const loose = [];
  // The ✂ marks a strategy saved on the turn's outputs since (its items'
  // marks, by output id): an overlay on the rows, as a reload's.
  const marks = Object.assign({}, ...items.filter((it) => it?.drawn === group.drawn && it.marks).map((it) => it.marks));
  for (const it of items.filter((it) => it?.drawn === group.drawn)) {
    if (!hasForm(it.llm) || !it.ref?.startsWith("step:")) continue;
    const id = it.ref.slice("step:".length);
    marks[id] = { ...marks[id], step: it.llm };
  }
  for (const [at, event] of events.entries()) {
    switch (event?.type) {
      case "turn_started": view.turnStarted(event); break;
      case "generation_started": view.generationStarted(event, null); break;
      case "generation_chunk": view.chunk({ ...routeChunk(event), iteration: event.iteration ?? null }); break;
      case "generation_completed": view.generationCompleted(); break;
      case "tool_call_started": view.toolStarted(event); break;
      case "tool_call_completed": view.toolCompleted(marks[event.tool_id] ? { ...event, edit: marks[event.tool_id] } : event); break;
      case "hook_notice": if (!shownElsewhere(event, capabilities)) view.notice(event); break;
      case "empty_answer_retry": view.notice({ line: emptyRetryLine(event) }); break;
      case "steer_cut": view.notice({ line: steerCutLine(event), cls: "steer-cut" }); break;
      case "llm_context_edited": view.notice(llmContextNotice(event)); break;
      case "pending_input_merged": (event.steers || []).forEach((steer) => view.steer(steer)); break;
      case "merged_input": pieceEls.set(at, { merged: merged.shift() ?? null }); break;
      case "reminder_injected": {
        const el = document.createElement("div");
        drawCommandBubble(el, { label: null, line: reminderText(event), text: "" });
        const when = fullTime(event.at);
        if (when) el.title = when;
        pieceEls.set(at, { el });
        break;
      }
      case "card": {
        // Live: a card that waited when it arrived (it asked, or warned)
        // stays in sight beside the block (cards_place.js upsertCard, the
        // stage's card) until it leaves (turn_settle.js); any other is a row
        // of its step. Kept with the block's when it still warns: read off
        // the drawn element (CardStore's latest).
        const el = drawnCardEl(event, cards);
        const warn = el.classList.contains("warn");
        if (settled.cards.has(at)) pieceEls.set(at, { el, warn });
        else if (warn || !view.card(el)) loose.push({ at, entry: { el, warn } });
        break;
      }
      default: break;
    }
  }
  // A question is an empty slot: cards_place.js placeResolvedQuestion puts
  // the answered card there.
  for (const piece of settled.pieces) {
    if (piece.kind === "question") pieceEls.set(piece.at, { el: questionSlot(piece.id) });
  }
  extras.push(...placedPieces(settled.pieces, pieceEls, loose));
  const empty = kind === "completed" && (group.emptyAnswer != null || end.turn_summary?.empty_answer);
  const endNote = empty ? elementOf(emptyAnswerTemplate(group.emptyAnswer != null ? items[group.emptyAnswer] : end.turn_summary.empty_answer)) : null;
  // The answer's key (data-answer-turn: Revise, the fold) is the turn's own
  // id, which a live line's end always names; a drawing made from the
  // messages names none for an id it made up (m…, …~N).
  const kept = view.turnEnded({ kind, endNote, turnId: end.turn_id || null }) || [];
  if (endNote && !answer.includes(endNote)) answer.push(endNote);
  // The stage's turn end: the warn cards beside the block leave with the
  // block's, after the end line.
  kept.push(...extras.filter((x) => x.warn).map((x) => x.el));
  const steps = blockEl ? [...blockEl.querySelectorAll(":scope > .gen > .gen-text")] : [];
  pairStepTexts(steps, group, items);
  return {
    block: blockEl,
    extras: extras.filter((x) => !x.warn),
    answer: answer.map((el) => (el.matches?.(".bubble.output") ? savedAnswer(el, group, items, kind) : el)),
    end: kind === "canceled" ? endBubbleTemplate(cancelLineText(end.cancellation_reason || "", end.cancelled_by), { stopped: true })
      : kind === "failed" ? endBubbleTemplate(failedTurnText(end)) : null,
    kept,
  };
}

// The live answer bubble as the reload draws it from its saved message
// (its markdown, refs, display: answerBubbleTemplate), when one of the
// turn's texts says what it says, or the answer had a block fixed in its
// text since (block_fixed: what streamed is the block before the fix);
// else as live drew it.
function savedAnswer(el, group, items, kind) {
  const text = el.textContent.trim();
  const said = [group.answer, ...[...(group.texts || [])].reverse()].find((i) => i != null && String(items[i]?.content ?? "").trim() === text);
  const at = said ?? (group.answer != null && items[group.answer]?.block_fixed ? group.answer : null);
  if (at == null) return el;
  const turnId = kind === "completed" ? group.drawing?.end?.turn_id || null : null;
  return nodesOf(answerBubbleTemplate(items[at], { at, turnId })).firstElementChild;
}

// The steps' texts paired with the turn's saved texts in order: each its
// message's index (data-answer-at: its refs) and its rendered markdown,
// as a reloaded step's (textTemplate).
function pairStepTexts(els, group, items) {
  const texts = (group.texts || []).filter((i) => i !== group.answer);
  let k = 0;
  for (const el of els) {
    const text = el.textContent.trim();
    const found = texts.slice(k).findIndex((i) => String(items[i]?.content ?? "").trim() === text);
    if (found < 0) continue;
    const at = texts[k + found];
    k += found + 1;
    const rendered = items[at]?.html;
    if (typeof rendered === "string" && rendered) {
      el.replaceWith(nodesOf(textTemplate(String(items[at].content), { live: false, at, rendered })).firstElementChild);
    } else {
      el.dataset.answerAt = String(at);
    }
  }
}

// A reloaded history as nodes: each finished turn drawn from its drawing
// (+drawings+, chi web's turn_drawings: a turn stamped with a drawn id,
// drawnTurnNodes), its pieces marked data-drawn, then its timing line;
// notes and `!cmd` records between them. chi web draws every finished
// turn, so an unstamped turn item is the running turn's (+runningTurnId+:
// its prompt, before its line is written) or a miss (a bug, a cover that
// failed): a plain row of its text (its prompt or answer bubble, no
// steps), marked data-undrawn (the reload check counts them) and logged
// once per render (console.warn), never a throw.
// +thumbs(images)+ draws a prompt's or a tool row's image thumbs (a
// template, images.js thumbsTemplate). +workingSet+ (the stage's
// web.working_set): each block stamped with its
// turn's ordinal and its rows with theirs (working_set_view.js), and the
// turn's footprint on its summary line.
const historyClientLabel = (clientId, myId) => viewerSelf() || isOwn(clientId, myId) ? null : clientLabel(clientId);

// +cards+ the snapshot's cards (a drawn card's body), +capabilities+ the
// page's (a notice shown elsewhere).
export function turnHistoryNodes(items, timing, { thumbs, workingSet = false, now = Date.now(), drawings = null, cards = null, capabilities = {},
  runningTurnId = null, clientId = null }) {
  const timingTemplate = (group) => {
    const record = group.record;
    // Numbered by its place in the turn records, as live (a failed turn
    // whose prompt went back still counts).
    const at = (timing?.turnRecords || []).indexOf(record);
    return record && formatDuration(record.duration_ms)
      ? html`<div class="turn-timing">${turnTimingText(at >= 0 ? at + 1 : group.turnIndex + 1, record.duration_ms, { canceled: record.status === "canceled" })}</div>`
      : nothing;
  };
  // An answer's bubble; +at+, the message's index, is for its refs
  // (data-answer-at, gone before the nodes are returned); +turnId+, its
  // turn's (data-answer-turn: a turn's answer only, not a report reply);
  // +replyKey+, a report reply's (data-reply-key).
  const answerBubble = (at, cls = "", turnId = null, replyKey = null) => answerBubbleTemplate(items[at], { cls, at, turnId, replyKey });
  // A user's line, labelled when chi brought it in (a delegate report). A
  // `!cmd`'s saved message (the worker's "!(<command>)\n<output>") renders
  // as its command bubble, as live does — not as a user bubble.
  const userTemplate = (m, opts = {}) => {
    const shell = shellCommandMessage(m?.content);
    if (shell) return commandBubbleTemplate({ ...shell, at: m?.at });
    const label = sourceLabel(m?.source) || historyClientLabel(m?.client_id, clientId);
    return userBubbleTemplate(m, { label, thumbs: thumbs(m.images), author: authorBadge(m?.author, m?.author_name, m?.participant_mode || READ_ONLY), ...opts });
  };
  // The first text after a delegate report merged mid-turn, unless it is
  // the turn's answer (shown anyway). Its key (answer_fold.js): the turn's
  // id and the report's place after the turn's opening (the history only
  // grows); none in a turn saved before turn ids.
  const reportReplyTemplate = (i, group) => {
    if (items[i]?.source !== "delegate_report") return nothing;
    const j = items.findIndex((m, k) => k > i && m?.role === "assistant" && String(m.content ?? "").trim());
    if (j < 0 || j === group.answer || items.slice(i + 1, j).some((m) => m?.role === "user" && !m.merged)) return nothing;
    const replyKey = group.turnId ? `${group.turnId}:report:${i - group.user}` : null;
    return answerBubble(j, " report-reply", null, replyKey);
  };
  const steerTemplate = (i, bubble) => steerRowTemplate({ source: items[i].source, text: items[i].content }, { bubble });
  // A drawn turn's pieces (drawnTurnNodes), in the hand-off's order, each
  // top-level element marked with its turn (data-drawn: cards_place.js
  // leaves its in-turn entries alone, the reminder dedupe finds it).
  const drawnGroupPieces = (group, ordinal) => {
    const prompt = group.user != null ? items[group.user] : null;
    const drawn = drawnTurnNodes(group, items, { thumbs, capabilities, cards });
    if (drawn.block) {
      if (isParticipantAuthor(prompt?.author)) drawn.block.dataset.participant = "1";
      if (workingSet) drawn.block.querySelector(":scope > summary > .tw-sum")?.prepend(nodesOf(footprintTemplate(groupItems(group, ordinal), ordinal)));
      blockTurns.push(ordinal);
    }
    const lineKey = (i) => (items[i]?.source === "delegate_report" ? `${group.turnId}:input:${i - (group.user ?? i)}` : null);
    const pieces = turnPieces({
      prompt: prompt ? (prompt.role === "note" ? noteBubbleTemplate(prompt) : userTemplate(prompt)) : null,
      block: drawn.block,
      merged: drawn.extras.map((x) => (x.el ? x.el : x.merged != null
        ? html`${userTemplate(items[x.merged], { state: items[x.merged].merged ? "steered" : null, step: items[x.merged].step, lineKey: lineKey(x.merged) })}${reportReplyTemplate(x.merged, group)}`
        : null)),
      answer: drawn.answer,
      timing: timingTemplate(group),
      end: drawn.end,
      kept: drawn.kept,
    });
    return pieces.flatMap((piece) => {
      const els = piece?.nodeType === 1 ? [piece] : [...nodesOf(piece).children];
      els.forEach((el) => { el.dataset.drawn = group.drawn; });
      return els;
    });
  };
  const parts = [];
  // Each drawn block's turn's place among the turns (the working set's stamp).
  const blockTurns = [];
  let turnOrdinal = -1;
  // An unstamped item's row: its prompt (or a wake's note), its answer,
  // a steer's bubble, an empty answer's notice; nothing for a text-less
  // step.
  const plainTemplate = (i) => {
    const item = items[i];
    if (item?.role === "note") return noteBubbleTemplate(item);
    if (item?.role === "user") return userTemplate(item, item.merged ? { state: "steered", step: item.step } : {});
    if (item?.role === "steer") return steerTemplate(i, true);
    if (item?.role === "empty_answer") return emptyAnswerTemplate(item);
    if (item?.role === "assistant" && String(item.content ?? "").trim()) return answerBubble(i);
    return nothing;
  };
  let misses = 0;
  const groups = turnGroups(items, timing, { drawings, runningTurnId });
  // A quiet stretch before a group: its divider first (time_gaps.js).
  const gaps = groupGaps(groups, items, now);
  for (const [k, group] of groups.entries()) {
    if (gaps[k]) parts.push(timeGapTemplate(gaps[k]));
    if (group.kind === "note") { parts.push(noteBubbleTemplate(items[group.i])); continue; }
    // A `!cmd`'s record: its command bubble, no steps, no timing.
    if (group.kind === "command") { parts.push(userTemplate(items[group.i])); continue; }
    if (group.kind === "plain") {
      const piece = plainTemplate(group.i);
      if (piece === nothing) continue;
      if (group.running) { parts.push(piece); continue; }
      misses += 1;
      const els = [...nodesOf(piece).children];
      els.forEach((el) => { el.dataset.undrawn = "1"; });
      parts.push(els);
      continue;
    }
    turnOrdinal += 1;
    parts.push(drawnGroupPieces(group, turnOrdinal));
  }
  const out = nodesOf(parts);
  if (misses) console.warn(`chi: ${misses} history item(s) came without their turn's drawing; drawn as plain rows`);
  // A drawn block is outlined and opened as its live end left it.
  if (workingSet) stampHistory([...out.children].filter((el) => el.matches(".turn-work")), blockTurns);
  // Each answer bubble and step text knows its message's refs
  // (answer_refs.js; the page pairs them after the render), the index
  // stays out of the DOM.
  for (const bubble of out.querySelectorAll("[data-answer-at]")) {
    setAnswerRefs(bubble, items[Number(bubble.dataset.answerAt)]?.display_refs);
    bubble.removeAttribute("data-answer-at");
  }
  return out;
}
