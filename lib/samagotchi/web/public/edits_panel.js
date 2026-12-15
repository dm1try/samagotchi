// The ✂ chip's panel (messages-edit P4b; the design:
// ~/.claude/plans/messages-edit.mockup.html, section 2): the switch between
// the two views, the totals, and the edits in force, one line per turn, the
// newest turn open; at most 12 turns, then "Older turns…". chi's own stubs
// of outdated outputs are one line, the edits that wait for the turn's end
// one line. An opened edit shows its note, what it covers, what Restore
// costs, Show in the conversation (P4c: edits_walk.js, the Model's view as it
// was after that edit, at its place) and Restore (it sends
// `/edits restore ID`: the one place to restore an edit). A popover on chip_popover.js' shell, a bottom sheet on a phone.
//
// The list is chi web's GET …/edits (LLMContextBatch.list, the same as
// /edits: it starts no worker), read at each open and again while open when
// the chip's count moves; guarded by latest.js (a session switch, a close).
// The page never sorts or counts: the list's turns, order and sizes are the
// server's.
//
// A module of its own: the page's modules are cached at unversioned URLs,
// and a new export on an old module would blank the page.

import { html, nothing, render } from "./vendor/lit-html.js";
import { createChipPopover } from "./chip_popover.js";
import { createLatest } from "./latest.js";

// Turns drawn before "Older turns…" (EditsCommand::TURNS_SHOWN's number).
export const TURNS_SHOWN = 12;

// "640", "1.4k", "14k", "118k": a token count as the panel says it.
export function tokens(n) {
  const v = Math.max(0, Math.round(Number(n) || 0));
  if (v < 1000) return String(v);
  return v < 10000 ? `${(v / 1000).toFixed(1)}k` : `${Math.round(v / 1000)}k`;
}

const plural = (n, word) => `${n} ${word}${n === 1 ? "" : "s"}`;

// "14:41" from a turn opening's time, "" without one.
export function clock(at) {
  const t = at ? new Date(at) : null;
  if (!t || Number.isNaN(t.getTime())) return "";
  return `${String(t.getHours()).padStart(2, "0")}:${String(t.getMinutes()).padStart(2, "0")}`;
}

// The totals line: the edits in force, what they free, what the model gets.
export function sumWords(list) {
  const count = Number(list?.count) || 0;
  const head = count ? `${plural(count, "edit")} in force` : "No edits in force";
  const frees = count ? ` · they free about ${tokens(list.freed_tokens)} tokens` : "";
  const gets = ` · the model gets ${tokens(list?.sent_tokens)} of ${tokens(list?.whole_tokens)}`;
  return { head, frees, gets };
}

// "the agent 2, loop-guard 1" (a turn's makers, in the order they first edited).
export function makersWords(makers) {
  return Object.entries(makers || {}).map(([who, n]) => `${who} ${n}`).join(", ");
}

// What an opened edit covers: each item's id, its tool and title (a step's by its first call), an answer's
// or a message's ref.
export function partsWords(items) {
  return (Array.isArray(items) ? items : []).map((item) => {
    // A step by its first call (its id, tool and row title; an older worker's: the id alone).
    if (item?.kind === "step") return [String(item.ref || "step").replace(/^step:/, ""), item.tool, item.title].filter(Boolean).join(" ");
    if (item?.kind === "answer" || item?.kind === "message") return `${item.kind} ${item.ref || ""}`.trim();
    return [item?.id, item?.tool, item?.title].filter(Boolean).join(" ");
  }).filter(Boolean).join(" · ");
}

// What Restore costs: the next turn reads from the edit's first entry again; with the model's
// price, the money too (the worker's restore_cost, "≈$0.39": CacheConfirm.money).
export function restoreWords(edit) {
  const which = (Number(edit?.items?.length) || 0) > 1 ? "them" : "it";
  const money = typeof edit?.restore_cost === "string" && edit.restore_cost ? `, ${edit.restore_cost}` : "";
  return `Restore sends ${which} again. The next turn reads what comes after the first of ${which} again (about ${tokens(edit?.restore_tail_tokens)} tokens${money}).`;
}

// The foot lines: chi's stubs, the waiting edits.
export function footWords(list) {
  const lines = [];
  const stubs = list?.stubs || {};
  if (Number(stubs.count) > 0) {
    lines.push({ key: "stubs", text: `chi stubbed ${plural(Number(stubs.count), "outdated output")} · ~${tokens(stubs.freed_tokens)}`,
                 more: " (a newer copy of each is sent; nothing to restore)" });
  }
  const waiting = Array.isArray(list?.waiting) ? list.waiting.length : 0;
  if (waiting) lines.push({ key: "waiting", text: `Waiting: ${plural(waiting, "edit")} of the agent (applies when the running turn ends)`, more: "" });
  return lines;
}

// @param el where the chip is drawn (#infoText); session() the open session
// @param read(id) the list (GET …/edits); send(line) runs a session command
// @param view the conversation's views (llm_view.js): on(), show(view)
// @param onSeen() the panel showed the list (the chip's dot goes)
// @param onShow(id, list) Show in the conversation on edit +id+ of +list+ (the panel closes first); none: no button
export function createEditsPanel({ el, session, read, send, view, toast = () => {}, onSeen = () => {}, onShow = null, doc = document, win = window }) {
  let list = null;
  let error = null;
  let openTurns = new Set();
  let openEdit = null;
  let older = false;
  let busy = null;
  // The edit a ✂ line opened the panel at: its turn opens once the list comes.
  let pendingEdit = null;
  const latest = createLatest(session);

  const shell = createChipPopover({
    id: "editsPopover", className: "ctx-popover edits-popover", width: 520, el, anchor: ".edits-chip",
    openers: ".edits-chip, .hook-notice.llm-context, [data-llm-act=\"list\"]", sheet: true, label: "Edits",
    summary: () => (session() ? {} : null), session,
    // Drawn before the shell shows it (it places what is drawn).
    show: (_data, opening) => {
      if (opening) load();
      paint();
    },
    onClose: () => {
      latest.drop();
      openEdit = null;
      older = false;
    },
    onAct: (act) => onAct(act),
    doc, win,
  });

  function load() {
    const still = latest.begin();
    const id = session();
    read(id).then((data) => {
      if (!still()) return;
      list = data;
      error = null;
      if (!openTurns.size && list?.turns?.length) openTurns = new Set([list.turns[0].turn]);
      const turn = pendingEdit && list?.turns?.find((t) => t.edits.some((e) => e.id === pendingEdit));
      if (turn) openTurns.add(turn.turn);
      // An edit of an older turn (a ✂ line's, "Not sent: show the edit"): the older turns show, the edit in view.
      if (turn && list.turns.indexOf(turn) >= TURNS_SHOWN) older = true;
      pendingEdit = null;
      draw();
      if (turn) shell.pop.querySelector(".ed.open")?.scrollIntoView?.({ block: "nearest" });
      onSeen();
    }, (e) => {
      if (!still()) return;
      error = e?.message || "the list didn't load";
      draw();
    });
  }

  function editRow(edit) {
    const open = openEdit === edit.id;
    const row = html`<span class="ed-who">${edit.who}</span><span class="ed-what">${edit.what}</span><span class="ed-fr">~${tokens(edit.freed_tokens)}</span><span class="ed-nt">${edit.note}</span>`;
    if (!open) return html`<button type="button" class="ed" data-act=${`edit:${edit.id}`} aria-expanded="false">${row}</button>`;
    const parts = partsWords(edit.items);
    return html`<div class="ed open" data-edit=${edit.id}><button type="button" class="ed-head" data-act=${`edit:${edit.id}`} aria-expanded="true">${row}</button>${parts ? html`<span class="ed-parts">${parts}</span>` : nothing}<span class="ed-cost">${restoreWords(edit)}</span><span class="ed-acts">${onShow && Number.isInteger(edit.order) ? html`<button type="button" class="ws-act-b primary ed-show" data-act=${`show:${edit.id}`}>Show in the conversation</button>` : nothing}<button type="button" class="ws-act-b ed-restore" data-act=${`restore:${edit.id}`} ?disabled=${busy === edit.id}>${busy === edit.id ? "Restoring…" : "Restore"}</button></span></div>`;
  }

  function turnRows(turn) {
    const open = openTurns.has(turn.turn);
    const at = clock(turn.at);
    const makers = makersWords(turn.makers);
    return html`<button type="button" class="grp" data-act=${`turn:${turn.turn}`} aria-expanded=${open ? "true" : "false"}><span class="grp-w" aria-hidden="true">${open ? "▾" : "▸"}</span><span class="grp-t">Turn ${turn.turn}${at ? ` · ${at}` : ""}${makers ? html`<span class="grp-mk"> · ${makers}</span>` : nothing}</span><span class="grp-r">${plural(turn.count, "edit")} · ~${tokens(turn.freed_tokens)}</span></button>${open ? turn.edits.map(editRow) : nothing}`;
  }

  function draw() {
    if (shell.isOpen()) paint();
  }

  function paint() {
    const model = view.on();
    const seg = html`<span class="seg" role="group" aria-label="View"><button type="button" class=${model ? "" : "on"} aria-pressed=${String(!model)} data-act="view:everything">Everything</button><button type="button" class=${model ? "on" : ""} aria-pressed=${String(model)} data-act="view:model">Model's view</button></span>`;
    // A phone's sheet: the More sheet's grip on top (more-grip, index.html; hidden on the popover, llm_view.css).
    const head = html`<div class="more-grip" aria-hidden="true"></div><div class="ctx-pop-head edits-head"><strong>Edits</strong>${seg}<button type="button" class="ctx-pop-close" data-act="close" aria-label="Close">×</button></div>`;
    if (!list) {
      render(html`${head}<div class="ctx-pop-meta">${error ? `Can't read the list: ${error}` : "Reading the list…"}</div>`, shell.pop);
      return shell.replace();
    }
    const sum = sumWords(list);
    const turns = Array.isArray(list.turns) ? list.turns : [];
    const shown = older ? turns : turns.slice(0, TURNS_SHOWN);
    const foot = footWords(list);
    render(html`${head}<div class="ctx-pop-meta edits-sum">${sum.head}<span class="sum-free">${sum.frees}</span>${sum.gets}</div>
      ${shown.map(turnRows)}
      ${turns.length > shown.length ? html`<button type="button" class="grp grp-older" data-act="older">Older turns…</button>` : nothing}
      ${foot.map((line, i) => html`<div class=${`foot-line${i ? " next" : ""}`} data-foot=${line.key}>${line.text}<span class="foot-more">${line.more}</span></div>`)}`, shell.pop);
    shell.replace();
  }

  function onAct(act) {
    const [name, arg] = [act.slice(0, act.indexOf(":") < 0 ? act.length : act.indexOf(":")), act.slice(act.indexOf(":") + 1)];
    if (name === "view") return view.show(arg).then(draw);
    if (name === "turn") {
      const n = Number(arg);
      if (openTurns.has(n)) openTurns.delete(n);
      else openTurns.add(n);
    } else if (name === "edit") {
      openEdit = openEdit === arg ? null : arg;
    } else if (name === "older") {
      older = true;
    } else if (name === "restore") {
      return restore(arg);
    } else if (name === "show" && onShow && list) {
      const shown = list;
      shell.close();
      return onShow(arg, shown);
    }
    return draw();
  }

  async function restore(id) {
    if (busy) return;
    busy = id;
    draw();
    try {
      await send(`/edits restore ${id}`);
    } catch (e) {
      toast(`Can't restore: ${e?.message || e}`);
    } finally {
      busy = null;
      draw();
    }
  }

  return {
    // Opens at +anchor+ (the chip; the ✂ line or the pinned line's List),
    // with +edit+'s turn and the edit opened when given (a ✂ line's first).
    open(anchor, { edit = null, from = anchor } = {}) {
      if (edit) {
        openEdit = edit;
        pendingEdit = edit;
      }
      if (shell.isOpen()) shell.close();
      shell.open(anchor, { from });
    },
    // The chip's count moved, or the view switched: the open panel reads again.
    refresh() {
      if (!shell.isOpen()) return;
      load();
      draw();
    },
    // Another session opened: what was opened in the last one goes.
    reset() {
      list = null;
      openTurns = new Set();
      openEdit = null;
      if (shell.isOpen()) shell.close();
    },
    isOpen: () => shell.isOpen(),
    redraw: draw,
  };
}
