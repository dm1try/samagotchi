// The page's views by hash: All sessions, its own view at #/sessions so the
// browser's back button leaves it, and the open session's #/s/<id>, so a
// reload or a copied link opens it again. A hash typed, pasted or reached by
// back selects what it names (hashIntent). Opened from the page, All sessions
// closes with history.back(). A page, #/p/NAME (page_view.js), and the Pages
// list, #/pages (pages_list.js), are read here before the session intent
// (hashIntent calls them "keep"): they show in place of the session area,
// and the session's hash isn't written while one is open. app.js makes this
// once its pieces exist and hands the functions on (lazily to anything made
// before it).
//
// +win+ / +doc+: the window (location, history, the hashchange listener) and
// the document. +pinnedSession+: the page's one session (a grant's page:
// <body data-session>), or null. +canSessions+: the viewer may see the
// sessions (All sessions). +store+: the session store (selected, sessions,
// update). +lists+: lists_view.js (selecting, leaveSelect, chainPop,
// familyPop). +topStripEl+: #topStrip. +pictures+: the picture viewer.
// +eventsLive()+: the hub's stream is open. +refresh()+, +updateSessionTitle()+,
// +select(id)+, +clearSelection()+: the page's. +ownerClaim()+: owner_claim.js's
// (made after this, so a getter). +pages+: page_view.js's view, or null
// without the pages capability (then no hash is a page). +pagesList+:
// pages_list.js's view, or null without the capability. +allViewOpened()+: All sessions just
// opened (the page's list of pages is read again then). +opened(id)+: the
// address names another session than the one on view, or is one to be opened
// (open_address.js); +showAnswer(id)+: that session, just opened, at its last
// answer (away_wiring.js).
import { openAddress } from "./open_address.js";
import { ALL_SESSIONS_HASH, sessionHash } from "./route.js";
import { hashIntent } from "./hash_intent.js";
import { claimFromHash } from "./claim_link.js";
import { sortedByUpdated } from "./sessions_list.js";
import { openPageName, pageHash } from "./page_route.js";
import { PAGES_HASH, pagesListOpen } from "./pages_list.js";

export function createViews({
  win = globalThis, doc = globalThis.document, pinnedSession = null, canSessions = false, store, lists, topStripEl, pictures, eventsLive,
  refresh, updateSessionTitle, select, clearSelection, ownerClaim, pages = null, pagesList = null,
  allViewOpened = () => {}, opened = () => {}, showAnswer = () => {},
}) {
  const { location, history } = win;
  const $ = (sel) => doc.querySelector(sel);
  let allViewPushed = false;
  // A page or the Pages list this page opened itself is pushed with where it
  // was opened from in its history entry (history.state.from: "pages",
  // "sessions" or "back" for a page, "pill" for the list), so Back and its
  // label stay right when Back or Forward comes to that entry again. An
  // entry with no state (typed, reloaded, replaced) wasn't pushed by us.
  const openedFrom = () => history.state?.from ?? null;
  // Where a page goes when it has nowhere to go back to, or went.
  const pagesHome = () => (pagesList ? PAGES_HASH : ALL_SESSIONS_HASH);
  // Push +hash+ with +from+, and show it (pushState fires no hashchange).
  function push(hash, from) {
    history.pushState({ from }, "", location.pathname + location.search + hash);
    applyView();
  }

  // The page the hash opens, or null.
  function pageOpen() {
    return openPageName(location.hash, { canPages: !!pages });
  }
  function openPage(name) {
    if (pageOpen() === name) return;
    push(pageHash(name), listOpen() ? "pages" : allViewOpen() ? "sessions" : "back");
  }
  // Back: where the page was opened from, else the Pages list (in the
  // page's own entry, so that list's Back leaves for the session's hash).
  function closePage() {
    if (!pageOpen()) return;
    if (openedFrom()) history.back();
    else leaveAllView(pagesHome());
  }
  // The page went (deleted, or no such page on Refresh): back to the list it
  // was opened from, else the Pages list in its history entry.
  function leavePage() {
    if (!pageOpen()) return;
    if (openedFrom() === "pages") history.back();
    else leaveAllView(pagesHome());
  }
  function pageBackLabel() {
    const from = openedFrom();
    if (from === "back") return "Back";
    if (from === "sessions" || !pagesList) return "Sessions";
    return "Pages";
  }

  // The Pages list (the pill): opened from anywhere, pushed; already open,
  // nothing; from a page opened from the list, back to that list's entry.
  // Back: history.back() when pushed, else the session's own hash.
  function listOpen() {
    return pagesListOpen(location.hash, { canPages: !!pagesList });
  }
  function openPagesList() {
    if (listOpen()) return;
    if (pageOpen() && openedFrom() === "pages") {
      history.back();
      return;
    }
    push(PAGES_HASH, "pill");
  }
  function closePagesList() {
    if (!listOpen()) return;
    if (openedFrom()) history.back();
    else leaveAllView(sessionHash(store.selected));
  }
  // A page or the Pages list is open: the session's hash isn't written.
  function pagesAreaOpen() {
    return !!pageOpen() || listOpen();
  }

  function allViewOpen() {
    return canSessions && location.hash === ALL_SESSIONS_HASH;
  }
  function openAllView() {
    if (allViewOpen()) return;
    allViewPushed = true;
    location.hash = ALL_SESSIONS_HASH;
  }
  function closeAllView() {
    if (!allViewOpen()) return;
    if (allViewPushed) {
      history.back();
    } else {
      leaveAllView(sessionHash(store.selected));
    }
  }
  // Leave all sessions, or a page, for a place of our own (a picked session,
  // a new session, All sessions after a page's Delete): replace its history
  // entry, since history.back() would come back later with the session the
  // view was opened from.
  function leaveAllView(hash) {
    history.replaceState(null, "", location.pathname + location.search + hash);
    allViewPushed = false;
    applyView();
  }
  // The session's hash in the URL, kept without a view's action: the URL
  // names what the page shows, and All sessions or a pages view own it
  // instead (theirs is never replaced). The session's own hash when the
  // page shows the session.
  function keepSessionHash(id) {
    if (!id) return;
    if (allViewOpen() || pagesAreaOpen()) return;
    const hash = sessionHash(id);
    if (location.hash === hash) return;
    history.replaceState(null, "", location.pathname + location.search + hash);
  }
  // The open session in the URL, so a reload or a copied link opens it again.
  // Switching sessions replaces the entry; only all sessions pushes one.
  // A page open: a session picked (a continue, a created session) leaves the
  // page for it; the selection cleared under it (a gone session) doesn't.
  function setSessionHash(id) {
    if (allViewOpen()) return;
    if (pagesAreaOpen()) {
      if (id) leaveAllView(sessionHash(id));
      return;
    }
    const hash = sessionHash(id);
    if (location.hash === hash || (!hash && !location.hash)) return;
    history.replaceState(null, "", location.pathname + location.search + hash);
  }
  // A #/s/<id> typed or pasted into the address bar, or reached by back.
  // A claim link (claim_link.js; #/s/<id>?t=…&q=…, or the participant's
  // #s=<id>&t=… opened in this browser) opens its session and, once drawn,
  // shows the claim. The start page's own hash ("#/", or none) while one is
  // open is the start page: the same clear the + button does, so the page and
  // the composer stop addressing the session the URL has left behind.
  // +load+: the page's own address as it loads, which opens nothing anew.
  // @return select's promise when it opens a session
  function selectFromHash({ load = false } = {}) {
    const made = pinnedSession ? null : openAddress(location.hash);
    if (made) history.replaceState(history.state, "", location.pathname + location.search + made.hash);
    const claim = claimFromHash(location.hash);
    if (claim) ownerClaim().pending(claim);
    // A pinned page (a grant's) has one session, whatever the hash names.
    const intent = pinnedSession ? { kind: "session", id: pinnedSession } : hashIntent(location.hash, { selected: store.selected, claim });
    const other = intent.kind === "session" && intent.id !== store.selected;
    if (made || (other && !load)) opened(intent.id);
    if (other) {
      const shown = select(intent.id);
      if (made?.answer) shown?.then?.(() => showAnswer(intent.id));
      return shown;
    }
    if (made?.answer) showAnswer(intent.id);
    else if (claim) ownerClaim().showPending();
    else if (intent.kind === "start") clearSelection();
    return null;
  }
  function applyView() {
    const open = allViewOpen();
    const page = pageOpen();
    const list = listOpen();
    doc.body.classList.toggle("page-view", !!page);
    doc.body.classList.toggle("pages-list", list);
    if (list) {
      pictures.close(); // #center is hidden there too
      pagesList.open();
    } else {
      pagesList?.close();
    }
    if (page) {
      pictures.close(); // #center, the picture viewer's parent, is hidden there
      pages.open(page);
    } else {
      pages?.close();
    }
    if (!open && !page && !list) {
      allViewPushed = false;
    }
    if (!open) {
      // A running batch ends on its own and clears the picks then.
      if (lists.selecting.on && !lists.selecting.running) lists.leaveSelect();
      topStripEl.scrollLeft = 0; // a phone's strip scrolls sideways to the tile
    }
    doc.body.classList.toggle("all-view", open);
    // The sessions pill is the view's button there: pressed while it is open.
    $("#stripStatus").setAttribute("aria-pressed", String(open));
    // The pages pill: pressed on the Pages list and on a page.
    $("#pagesBtn")?.setAttribute("aria-pressed", String(!!page || list));
    updateSessionTitle();
    // Its chip was in the list just hidden (the strip, or all sessions).
    lists.chainPop.close();
    if (open) {
      lists.familyPop.close(); pictures.close(); // the strip and #center (the picture viewer's parent) are hidden there
      // The list is live; only its order can lag (upserts keep cards in
      // place), so the all view opens in the server's order.
      // A new list: the lists' redraw draws the all view (lists.render).
      store.update({ sessions: sortedByUpdated(store.sessions) });
      if (!eventsLive()) refresh();
      allViewOpened();
      $("#filter").select();
    }
  }
  win.addEventListener("hashchange", () => {
    applyView();
    selectFromHash();
  });

  return {
    allViewOpen, openAllView, closeAllView, leaveAllView, setSessionHash, keepSessionHash, selectFromHash, applyView,
    pageOpen, openPage, closePage, leavePage, pageBackLabel,
    listOpen, openPagesList, closePagesList, pagesAreaOpen,
  };
}
