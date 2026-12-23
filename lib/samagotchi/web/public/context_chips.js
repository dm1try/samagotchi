// The session bar's attached context (chi context): a chip per source the
// open session sees (name · age; a dot for a change the agent hasn't read,
// red for a failing refresh), and a popover with its summary, hint link,
// text and detach. The chips refresh when a context note arrives in the
// stream and when the page gets focus (no event of their own), and their
// ages tick every minute. The web attaches nothing itself (`chi context
// add` does; GET …/context's can_add_url is left unread).

import { html, nothing, render } from "./vendor/lit-html.js";
import { keepFocus } from "./keep_focus.js";
import { popoverPlace, SHEET_MAX, sheetPlace } from "./chip_popover.js";
import { focusBack, modalDialog } from "./popover_modal.js";
import { createSheetVeil } from "./sheet_veil.js";
import { cantText } from "./format.js";
import { createLatest } from "./latest.js";
import { createPeerChipKind } from "./peer_chip_kind.js";
import { createPluginChipKind } from "./plugin_chip_kind.js";
import { groupChipModel, groupListTemplate, groupRows, isGroup } from "./context_groups.js";

// "now", "3m", "2h", "4d" since an ISO time; "" for none.
export function ageText(iso, now = Date.now()) {
  const at = Date.parse(iso || "");
  if (Number.isNaN(at)) return "";
  const s = Math.max(0, Math.round((now - at) / 1000));
  if (s < 60) return "now";
  if (s < 3600) return `${Math.floor(s / 60)}m`;
  if (s < 86400) return `${Math.floor(s / 3600)}h`;
  return `${Math.floor(s / 86400)}d`;
}

// A hint the popover may link to: http(s) only.
export function hintUrl(hint) {
  const text = String(hint || "").trim();
  return /^https?:\/\/\S+$/i.test(text) ? text : null;
}

// GET …/context's rows as chips: the muted ones left out. state: "error"
// (the last refresh failed), "unread" (a text the agent hasn't read),
// "empty" (no text yet) or "ok".
export function chipModel(rows, now = Date.now()) {
  return (rows || []).filter((row) => row && !row.muted).map((row) => {
    const state = row.error ? "error" : !row.has_text ? "empty" : row.unread ? "unread" : "ok";
    const age = ageText(row.fetched_at, now);
    const why = { error: `last refresh failed: ${row.error}`, unread: "changed; the agent hasn't read it yet",
                  empty: "no text yet", ok: "the agent has read the latest" }[state];
    const title = [row.summary, why].filter(Boolean).join(" · ");
    return { name: row.name, label: age ? `${row.name} · ${age}` : row.name, state, title };
  });
}

// The chips (a lit-html template; attributes after a bound one are bound
// too, so they keep their order). open: the chip whose popover is open (its
// key: a source's name, or a peer chip's "peer:<name>", peer_chip.js). A
// peer chip (peerChipModel) is drawn as one: class "peer", its dot when it
// says answered. A chip that opens nothing (opens: false, a bundle's
// label-only chip) has no popup to announce.
export function chipsTemplate(chips, { open = null } = {}) {
  return html`${chips.map((chip) => html`<button type="button" class=${`ctx-chip${chip.peer ? " peer" : ""} ${chip.state}${chip.name === open ? " open" : ""}`}
    data-name=${chip.name} title=${chip.title} aria-haspopup=${chip.opens === false ? nothing : "dialog"}
    aria-expanded=${chip.opens === false ? nothing : chip.name === open ? "true" : "false"}>${
      chip.state === "unread" || chip.dot ? html`<span class="ctx-dot" aria-hidden="true"></span>` : nothing}${chip.label}</button>`)}`;
}

// The popover's inside for one row (GET …/context's); +text+ the row's
// text once "view text" read it (null before); +back+: the label of the
// group it was opened from (context_groups.js), a button back to its list.
export function popoverTemplate(row, { text = null, now = Date.now(), back = null } = {}) {
  const kind = row.kind === "cmd" ? `runs every ${row.every_seconds ? `${row.every_seconds}s` : "few minutes"}` : "pushed";
  const url = hintUrl(row.hint);
  const hint = url
    ? html`<a class="ctx-pop-hint" href=${url} target=${"_blank"} rel=${"noopener noreferrer"}>${url}</a>`
    : (row.hint ? html`<div class="ctx-pop-hint">${row.hint}</div>` : nothing);
  const age = ageText(row.fetched_at, now);
  const meta = [age ? (age === "now" ? "fetched just now" : `fetched ${age} ago`) : "no text yet",
                row.unread ? "the agent hasn't read this change" : (row.has_text ? "the agent has read it" : "")]
    .filter(Boolean).join(" · ");
  const detach = row.scope === "project" ? "mute here" : "detach";
  const detachTitle = row.scope === "project"
    ? "The project's source: this session stops seeing it (chi context unmute brings it back)"
    : "Remove it from this session";
  return html`<div class="ctx-pop-head">${back === null ? nothing
    : html`<button type="button" class="ctx-back" data-act="back" aria-label=${`Back to ${back}`}>‹ ${back}</button>`
    }<strong>${row.name}</strong
    ><span class="ctx-pop-kind">${row.scope} · ${kind}</span
    ><button type="button" class="ctx-pop-close" data-act="close" aria-label="Close">×</button></div
    >${row.why ? html`<div class="ctx-pop-why">${row.why}</div>` : nothing}${hint}${
      row.summary ? html`<div class="ctx-pop-summary">${row.summary}</div>` : nothing
    }<div class="ctx-pop-meta">${meta}</div
    >${row.error ? html`<div class="ctx-pop-error">last refresh failed: ${row.error}</div>` : nothing
    }<pre class="ctx-pop-text" ?hidden=${text === null}>${text ?? ""}</pre
    ><div class="ctx-pop-actions">${row.has_text && text === null ? html`<button type="button" data-act="view">view text</button>` : nothing
    }<button type="button" class="ctx-pop-detach" data-act="detach" title=${detachTitle}>${detach}</button></div>`;
}


// The chips' kinds. The controller below asks its kinds and never branches
// on what a chip is; the strip is their chips joined end to end, in the
// kinds' order. A kind is:
// - chips(now): its chips now, in order (chipsTemplate's shape, keyed by name);
// - owns(key): whether a chip key is its own (and known now);
// - popover(key, {text, now, member}): its popover's inside (+text+: read,
//   or null; +member+: the member open in a chip that lists several, null
//   for its list);
// - label(key, {member}): the popover's aria-label;
// - shape: {width, sheet (a bottom sheet in a phone's window), className};
// - readText(key, {serial, box, member}): {name (for a failure's toast),
//   read()} for "view text", or null (nothing to read);
// - onLoad(): what a session's open also reads;
// - ticks(): whether the minute's tick redraws;
// - keyFor(name): the chip key showText/showMessage open;
// - onRead(data): GET …/context's answer read (its +sources+, its
//   +chips+); reset(): a session's open or close, or a failed read;
// - optional: hasMember(key, name), whether +name+ is a member +key+'s
//   popover can open; standsFor(key), the key of the chip drawn now for a
//   key that isn't (a source that joined a group: the group's); opens(key),
//   false for a chip that opens nothing; act(name, target, {close}), a
//   data-act of its own popover, true when it took it.
// The peer kind is peer_chip_kind.js, the bundles' own chips are
// plugin_chip_kind.js.

// The sources (GET …/context's rows) as a kind, holding the read rows.
// Two or more of one bundle with a label are one chip, a group
// (context_groups.js), keyed "group:<provider>": its popover lists them,
// and a member opens that source's popover with a way back.
function createSourceKind({ api, sessionId }) {
  let read = [];
  const rows = () => read;
  const rowOf = (name) => rows().find((r) => r.name === name) || null;
  const entries = () => groupRows(rows());
  const groupAt = (key) => entries().find((entry) => isGroup(entry) && entry.key === key) || null;
  const groupWith = (name) => entries().find((entry) => isGroup(entry) && entry.rows.some((r) => r.name === name)) || null;
  // The row +key+'s popover shows: a lone source's; a group's +member+ (null: its list, no row).
  const rowAt = (key, member = null) => {
    const group = groupAt(key);
    return group ? group.rows.find((r) => r.name === member) || null : rowOf(key);
  };
  return {
    chips: (now) => entries().map((entry) => (isGroup(entry) ? groupChipModel(entry, now) : chipModel([entry], now)[0])),
    owns: (key) => !!groupAt(key) || !!rowOf(key),
    popover(key, { text, now, member = null }) {
      const group = groupAt(key);
      if (!group) return popoverTemplate(rowOf(key), { text, now });
      const row = rowAt(key, member);
      return row ? popoverTemplate(row, { text, now, back: group.label }) : groupListTemplate(group, now);
    },
    label: (key, { member = null } = {}) => {
      const group = groupAt(key);
      return group ? rowAt(key, member)?.name || group.label : key;
    },
    shape: Object.freeze({ width: 380, sheet: false, className: null }),
    // A group's list has nothing to read; its member's text is the member's.
    readText(key, { member = null } = {}) {
      const name = groupAt(key) ? rowAt(key, member)?.name : key;
      return name ? { name, read: () => api.show(sessionId(), name) } : null;
    },
    onLoad() {},
    onRead(data) { read = data.sources || []; },
    reset() { read = []; },
    // The ages move on by themselves.
    ticks: () => rows().length > 0,
    // A grouped source opens its group.
    keyFor: (name) => groupWith(name)?.key || name,
    hasMember: (key, name) => !!groupAt(key)?.rows.some((r) => r.name === name),
    // A source that joined a group: the group; a group down to one source: that source.
    standsFor(key) {
      const group = groupAt(key) ? null : groupWith(key);
      if (group) return group.key;
      const lone = entries().filter((entry) => !isGroup(entry) && entry.provider && `group:${entry.provider}` === key);
      return lone.length === 1 ? lone[0].name : null;
    },
    rowAt,
    rows,
  };
}

// The chips for the session bar. el: #contextChips; api: {list(id),
// show(id, name), detach(id, name), command(id, line): a bundle chip's
// button (plugin_chip_kind.js)}; toast(text). Chips and popover are
// lit templates: a redraw (a refresh, the minute's tick) keeps their nodes,
// so focus stays. The
// popover behaves as every popover does (popover_modal.js): a modal dialog, its chip's
// aria-expanded, Esc closes it and focus goes back to the chip.
// A paired peer is one chip (peer_chip.js), drawn first: +peers+() the
// peers model (peer_data.js createPeers, GET …/peers: the chip's only feed;
// null: none, no peer chips), read when a session's chips load, and the
// chips redrawn on its change (peersChanged); +peerActions+: {status(name):
// the status card's command line ("/claude") when the session has it, else
// null; run(line); drawn(id): whether that send's row is in the
// conversation; jump(id): to it}. +api+ also reads a peer's message
// (message(id, name, serial)) and ends a pairing (unpair(id, name)).
// +focusAway+(): where focus goes when a detach or Unpair took the last chip
// (the composer). +onRead+(data): each read's answer, whole (its +panels+:
// plugin_panel.js); {} when a session opens or closes.
export function createContextChips({ el, api, toast = () => {}, peers = () => null, peerActions = {}, onRead = () => {},
                                     focusAway = () => doc.getElementById("prompt")?.focus?.({ preventScroll: true }),
                                     doc = document, win = window }) {
  let sessionId = null;
  // The chip whose popover is open: its key (a source's name, a group's
  // "group:<provider>", or "peer:<name>").
  let openKey = null;
  // The member its popover shows (a group's source), null for none (its list).
  let openMember = null;
  // Only the newest list read for the open session is drawn (latest.js).
  const latest = createLatest(() => sessionId);
  // The open popover's text once read (view text; a peer's: a message's).
  let text = null;
  const pop = doc.createElement("div");
  pop.id = "contextPopover";
  pop.className = "ctx-popover";
  pop.hidden = true;
  doc.body.appendChild(pop);
  const veil = createSheetVeil(pop, { doc, onTap: () => close({ refocus: true }) });
  modalDialog(pop, { isOpen: () => openKey !== null, doc });

  const peerKind = createPeerChipKind({ peers, peerActions, api, sessionId: () => sessionId });
  const sourceKind = createSourceKind({ api, sessionId: () => sessionId });
  const pluginKind = createPluginChipKind({ api, sessionId: () => sessionId, toast });
  // Peer chips first, the bundles' own last.
  const kinds = [peerKind, sourceKind, pluginKind];
  const reset = () => kinds.forEach((kind) => kind.reset?.());
  const kindOf = (key) => kinds.find((kind) => kind.owns(key)) || null;
  // A key no kind owns any more (a peer gone while its popover stays open)
  // is placed and read as a source's, as before the kinds.
  const kindAt = (key) => kindOf(key) || sourceKind;
  const popClasses = kinds.map((kind) => kind.shape.className).filter(Boolean);

  function chips(now = Date.now()) {
    return kinds.flatMap((kind) => kind.chips(now));
  }

  // The chip drawn now for +key+: its own, else the one a kind says
  // stands for it (a source that joined a group: the group's chip).
  function chipFor(key) {
    const find = (name) => [...el.querySelectorAll(".ctx-chip[data-name]")].find((chip) => chip.dataset.name === name);
    const own = find(key);
    if (own || key === null) return own || null;
    const stand = kinds.map((kind) => kind.standsFor?.(key)).find(Boolean);
    return stand ? find(stand) || null : null;
  }

  function drawChips() {
    const drawn = chips();
    const focused = doc.activeElement?.closest?.(".ctx-chip[data-name]");
    const was = focused && el.contains(focused) ? focused.dataset.name : null;
    // A source inserted before the focused chip: the focus stays on its source.
    keepFocus(el, "data-name", () => render(chipsTemplate(drawn, { open: openKey }), el));
    el.hidden = drawn.length === 0;
    // Its chip gone into a group (or a group down to one): the chip that stands for it now.
    if (was !== null && !drawn.some((chip) => chip.name === was)) chipFor(was)?.focus();
  }

  // The chips, and the open popover closed when its chip isn't drawn any more.
  function draw() {
    if (openKey && !chips().some((chip) => chip.name === openKey)) close();
    else drawChips();
  }

  // The open popover drawn again from what is known (not while it shows a
  // text); a member that left its group (detached elsewhere, muted) falls
  // back to the group's list.
  function follow() {
    if (openKey === null) return;
    const kind = kindOf(openKey);
    if (!kind) return;
    if (openMember !== null && !kind.hasMember?.(openKey, openMember)) {
      openMember = null;
      text = null;
      fill(kind);
      placeAtOpenChip();
      return;
    }
    if (text === null) fill(kind);
  }

  async function refresh({ loading = false } = {}) {
    const id = sessionId;
    if (!id) return;
    const fresh = latest.begin();
    try {
      const data = await api.list(id);
      if (!fresh()) return;
      kinds.forEach((kind) => kind.onRead?.(data || {}));
      onRead(data || {});
    } catch {
      // A session the server doesn't know (gone, or an older chi web): no chips.
      if (!fresh()) return;
      reset();
    }
    draw();
    // An open popover follows its row, but not while it shows the text.
    follow();
    // What a session's open also reads (the peers, for their chips).
    if (loading) kinds.forEach((kind) => kind.onLoad());
  }

  // Another session's open (a switch: Back/Forward, a hash link, a notification) first reads {} like clear(): the
  // last session's panels go and an open one closes (plugin_panel.js), even when the new session's rows are the same.
  // The same session's again (a reselect) keeps them.
  function load(id) {
    const switched = id !== sessionId;
    sessionId = id;
    reset();
    if (switched) onRead({});
    close();
    return refresh({ loading: true });
  }

  function clear() {
    sessionId = null;
    reset();
    onRead({});
    close();
  }

  function fill(kind) {
    pop.setAttribute("aria-label", kind.label(openKey, { member: openMember }));
    render(kind.popover(openKey, { text, now: Date.now(), member: openMember }), pop);
  }

  function redrawOpenPopover() {
    if (openKey === null) return;
    const kind = kindOf(openKey);
    if (!kind) return;
    const focused = pop.contains(doc.activeElement) ? doc.activeElement : null;
    const scroll = [pop, ...pop.querySelectorAll("*")].map((node) => [node, node.scrollTop, node.scrollLeft]);
    fill(kind);
    if (focused?.isConnected && doc.activeElement !== focused) focused.focus({ preventScroll: true });
    scroll.forEach(([node, top, left]) => {
      if (node.isConnected) {
        node.scrollTop = top;
        node.scrollLeft = left;
      }
    });
  }

  // At the chip as the session bar's chips place theirs (popoverPlace):
  // above it, or below when the room above is short; capped to the room
  // (it scrolls), inside the window with a 16px gutter. A kind's shape may
  // ask for a bottom sheet (sheetPlace) in a phone's window, as the peer's
  // scene 2 has it.
  function place(chip) {
    const shape = kindAt(openKey).shape;
    const sheet = shape.sheet && win.innerWidth < SHEET_MAX;
    pop.classList.toggle("sheet", sheet);
    veil(sheet);
    if (sheet) {
      const at = sheetPlace({ innerWidth: win.innerWidth, innerHeight: win.innerHeight });
      pop.style.width = `${at.width}px`;
      pop.style.left = `${at.left}px`;
      pop.style.top = "";
      pop.style.bottom = `calc(${at.bottom}px + var(--safe-b, 0px))`;
      pop.style.maxHeight = `${at.maxHeight}px`;
      return;
    }
    const width = Math.min(shape.width, win.innerWidth - 32);
    pop.style.width = `${width}px`;
    pop.style.maxHeight = "";
    const at = popoverPlace(chip.getBoundingClientRect(), { width, height: pop.offsetHeight,
                                                            innerWidth: win.innerWidth, innerHeight: win.innerHeight });
    pop.style.left = `${at.left}px`;
    pop.style.top = at.top === undefined ? "" : `${at.top}px`;
    pop.style.bottom = at.bottom === undefined ? "" : `${at.bottom}px`;
    if (at.maxHeight !== undefined) pop.style.maxHeight = `${at.maxHeight}px`;
  }

  function placeAtOpenChip() {
    const chip = openKey && el.querySelector(".ctx-chip.open");
    if (chip) place(chip);
  }

  function open(key, chip) {
    const kind = kindOf(key);
    if (!kind) return;
    // Another popover's nodes go, so this one starts fresh.
    render(nothing, pop);
    openKey = key;
    openMember = null;
    text = null;
    popClasses.forEach((name) => pop.classList.toggle(name, name === kind.shape.className));
    fill(kind);
    pop.hidden = false;
    place(chip);
    drawChips();
  }

  // Focus that was in it (or +refocus+: Esc) goes back to its chip.
  function close({ refocus = false } = {}) {
    const back = focusBack(pop, { refocus, doc });
    const key = openKey;
    openKey = null;
    openMember = null;
    text = null;
    pop.hidden = true;
    veil(false);
    pop.classList.remove("sheet", ...popClasses);
    render(nothing, pop);
    drawChips();
    if (key !== null) back(chipFor(key));
  }

  // A group's member +name+ (its source's popover, with a way back), or
  // its list again (null): drawn and placed, the focus on the way back or
  // on the member's row.
  function showMember(name, { focus = true } = {}) {
    const kind = kindOf(openKey);
    if (!kind) return;
    const was = openMember;
    openMember = name;
    text = null;
    // The other view's nodes go.
    render(nothing, pop);
    fill(kind);
    placeAtOpenChip();
    const to = name === null
      ? [...pop.querySelectorAll("[data-member]")].find((row) => row.dataset.member === was)
      : pop.querySelector('[data-act="back"]');
    if (focus) to?.focus();
  }

  // The open popover's text, as its kind reads it (a source's text; a
  // peer's message +serial+ in +box+, default its newest).
  async function viewText(serial = null, box = null) {
    const key = openKey;
    const member = openMember;
    if (!key) return;
    const reading = kindAt(key).readText(key, { serial, box, member });
    if (!reading) return;
    try {
      const data = await reading.read();
      if (key !== openKey || member !== openMember) return;
      const kind = kindOf(key);
      if (!kind) return;
      text = data.text || "";
      fill(kind);
      // The text makes it taller: placed again.
      placeAtOpenChip();
    } catch (e) {
      toast(cantText(`read ${reading.name}`, e));
    }
  }
  async function detach() {
    const row = sourceKind.rowAt(openKey, openMember);
    if (!row) return;
    const ask = row.scope === "project"
      ? `Mute ${row.name} for this session? It is the project's: other sessions keep it.`
      : `Detach ${row.name} from this session?`;
    if (!win.confirm(ask)) return;
    try {
      await api.detach(sessionId, row.name);
      close();
      await refresh();
      focusAfterRemoval();
    } catch (e) {
      toast(cantText(`detach ${row.name}`, e));
    }
  }

  // Unpair: one confirm, then the pairing ends (DELETE …/peers/NAME; its
  // messages stay) and the peers are read again: the chip goes.
  async function unpair() {
    const peer = peerKind.peerOf(openKey);
    if (!peer) return;
    if (!win.confirm(`Unpair ${peer.label}? chi stops sending to it; its messages stay.`)) return;
    const id = sessionId;
    close();
    try {
      await api.unpair(id, peer.name);
    } catch (e) {
      toast(cantText(`unpair ${peer.label}`, e));
    }
    await peers()?.refresh?.();
    drawChips();
    focusAfterRemoval();
  }

  // Cancel (the waiting chip's): the wait ends (DELETE …/peers/NAME, no
  // confirm: it pairs nothing), the peers are read again and the chip goes.
  async function cancelWait() {
    const peer = peerKind.peerOf(openKey);
    if (!peer) return;
    const id = sessionId;
    close();
    try {
      await api.unpair(id, peer.name);
    } catch (e) {
      toast(cantText(`stop waiting for ${peer.label}`, e));
    }
    await peers()?.refresh?.();
    drawChips();
    focusAfterRemoval();
  }

  // A chip the focus was given back to went with its source: the focus goes
  // to the strip's first chip, else to +focusAway+ (the composer).
  function focusAfterRemoval() {
    const at = doc.activeElement;
    if (at && at !== doc.body && at.isConnected) return;
    const chip = el.querySelector(".ctx-chip");
    if (chip) chip.focus();
    else focusAway();
  }

  function act(name, target) {
    // A kind's own (a bundle chip's button).
    if (name !== "close" && kindOf(openKey)?.act?.(name, target, { close })) return;
    const peer = peerKind.peerOf(openKey);
    if (name === "close") close();
    else if (name === "member") showMember(target.dataset.member);
    else if (name === "back") showMember(null);
    else if (name === "view") viewText();
    else if (name === "detach") detach();
    else if (name === "unpair") unpair();
    else if (name === "cancel") cancelWait();
    else if (name === "status" && peer) {
      const line = peerActions.status?.(peer.name);
      close();
      if (line) peerActions.run?.(line);
    } else if (name === "jump") {
      const id = target.dataset.peerId;
      close();
      if (id) peerActions.jump?.(id);
    }
  }

  el.addEventListener("click", (e) => {
    const chip = e.target.closest(".ctx-chip");
    if (!chip) return;
    // On to the document: a session-bar chip's popover closes (the close
    // below leaves clicks in +el+ alone).
    const key = chip.dataset.name;
    // A chip that opens nothing (a bundle's label-only chip) only closes another's.
    if (openKey === key || kindOf(key)?.opens?.(key) === false) close();
    else open(key, chip);
  });
  let ownClick = null;
  pop.addEventListener("click", (e) => {
    ownClick = e;
    const target = e.target.closest("[data-act]");
    if (target) act(target.dataset.act, target);
  });
  // A click the popover itself had is inside, even when its act redrew the
  // clicked button away (a group's row, back), as chip_popover.js has it.
  doc.addEventListener("click", (e) => {
    if (openKey && e !== ownClick && !pop.contains(e.target) && !el.contains(e.target)) close();
  });
  doc.addEventListener("keydown", (e) => {
    if (e.key === "Escape" && openKey) close({ refocus: true });
  });
  win.addEventListener("resize", placeAtOpenChip);
  win.addEventListener("focus", () => refresh());
  // Every minute, when a kind has a chip that moves on by itself.
  win.setInterval(() => {
    if (!kinds.some((kind) => kind.ticks())) return;
    drawChips();
    redrawOpenPopover();
  }, 60_000);

  // The popover of chip +key+ on its text (+serial+: a peer's message;
  // +member+: a group's source), at its chip. In a task of its own: the
  // click that asks would close it on its way to the document.
  function showAt(key, { serial = null, box = null, member = null } = {}) {
    setTimeout(() => {
      const chip = [...el.querySelectorAll(".ctx-chip[data-name]")].find((c) => c.dataset.name === key);
      if (!chip) return;
      chip.scrollIntoView?.({ block: "nearest", inline: "nearest" });
      if (openKey !== key) open(key, chip);
      if (openKey === key && member !== null && openMember !== member) showMember(member, { focus: false });
      if (openKey === key && text === null) viewText(serial, box);
    }, 0);
  }

  // +name+'s popover on its text: an older peer answer's "Read the full
  // answer" (peer_links.js; its context source, an ordinary chip now). A
  // source in a group opens the group on it.
  const showText = (name) => {
    const key = sourceKind.keyFor(name);
    showAt(key, { member: key === name ? null : name });
  };
  // Peer +name+'s chip on its message +serial+ (a mailbox note's "Read the
  // full answer", peer_links.js).
  const showMessage = (name, serial, box) => showAt(peerKind.keyFor(name), { serial, box });

  // A kind's model changed (another model's data, not a context read): the
  // chips, and an open popover of that kind, follow it.
  function changed(kind) {
    if (!sessionId) return;
    drawChips();
    if (kind.owns(openKey)) follow();
  }
  // The peers model read again.
  const peersChanged = () => changed(peerKind);

  return { load, clear, refresh, close, showText, showMessage, peersChanged, get rows() { return sourceKind.rows(); } };
}
