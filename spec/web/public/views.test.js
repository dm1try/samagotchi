// The page's views by hash (views.js): All sessions at #/sessions opened,
// closed and left, the session's own hash, and what a hash change selects.
// Moved out of app.js as it was: these pin its behaviour with stand-ins.
import "./dom_shim.js";
import test from "node:test";
import assert from "node:assert/strict";
import { createViews } from "../../../lib/samagotchi/web/public/views.js";

const ID = "d4c5c3af-a814-48dd-a59c-fffa4bc0b094";
const OTHER = "0a1b2c3d-1111-2222-3333-444455556666";

function harness({ hash = "", pinnedSession = null, canSessions = true, selected = null, events = true, pages = undefined, list = false } = {}) {
  const calls = [];
  const listeners = {};
  const location = { pathname: "/", search: "?dir=x", hash };
  const win = {
    location,
    history: {
      state: null,
      back: () => calls.push(["back"]),
      pushState: (state, _t, url) => {
        calls.push(["push", url]);
        win.history.state = state;
        location.hash = url.slice(url.indexOf("#") >= 0 ? url.indexOf("#") : url.length);
      },
      replaceState: (state, _t, url) => {
        calls.push(["replace", url]);
        win.history.state = state;
        location.hash = url.slice(url.indexOf("#") >= 0 ? url.indexOf("#") : url.length);
      },
    },
    addEventListener: (name, fn) => { listeners[name] = fn; },
  };
  document.body.className = "";
  document.body.innerHTML = '<button id="stripStatus"></button><button id="pagesBtn"></button><input id="filter"><div id="topStrip"></div>';
  const store = {
    selected,
    sessions: [{ id: "b", updated_at: "1" }, { id: "a", updated_at: "2" }],
    update: (fields) => { calls.push(["update", fields]); Object.assign(store, fields); },
  };
  const lists = {
    selecting: { on: false, running: false },
    leaveSelect: () => calls.push(["leaveSelect"]),
    chainPop: { close: () => calls.push(["chainPop.close"]) },
    familyPop: { close: () => calls.push(["familyPop.close"]) },
  };
  const pageCalls = [];
  const pageView = pages === null ? null : {
    open: (name) => pageCalls.push(["open", name]), close: () => pageCalls.push(["close"]),
  };
  const listCalls = [];
  const pagesList = list ? { open: () => listCalls.push("open"), close: () => listCalls.push("close") } : null;
  const claims = { pending: (c) => calls.push(["claim.pending", c]), showPending: () => calls.push(["claim.show"]) };
  const views = createViews({
    win, doc: document, pinnedSession, canSessions, store, lists,
    topStripEl: document.querySelector("#topStrip"),
    pictures: { close: () => calls.push(["pictures.close"]) },
    eventsLive: () => events,
    refresh: () => calls.push(["refresh"]),
    updateSessionTitle: () => calls.push(["title"]),
    select: async (id) => { calls.push(["select", id]); store.selected = id; },
    clearSelection: () => calls.push(["clear"]),
    ownerClaim: () => claims,
    pages: pageView,
    pagesList,
    opened: (id) => calls.push(["opened", id]), showAnswer: (id) => calls.push(["answer", id]),
  });
  return { views, calls, location, listeners, store, lists, pageCalls, listCalls };
}

test("All sessions is open at #/sessions, only with the sessions privilege", () => {
  assert.equal(harness({ hash: "#/sessions" }).views.allViewOpen(), true);
  assert.equal(harness({ hash: `#/s/${ID}` }).views.allViewOpen(), false);
  assert.equal(harness({ hash: "#/sessions", canSessions: false }).views.allViewOpen(), false);
  // A pinned page (a participant's) holds no sessions: no All sessions.
  assert.equal(harness({ hash: "#/sessions", pinnedSession: ID, canSessions: false }).views.allViewOpen(), false);
});

test("opening pushes the hash; closing then goes back", () => {
  const { views, calls, location } = harness({ hash: `#/s/${ID}`, selected: ID });
  views.openAllView();
  assert.equal(location.hash, "#/sessions");
  views.closeAllView();
  assert.deepEqual(calls.at(-1), ["back"]);
});

test("closing a view the page didn't push replaces it with the session's hash", () => {
  const { views, calls, location } = harness({ hash: "#/sessions", selected: ID });
  views.closeAllView();
  assert.deepEqual(calls.find((c) => c[0] === "replace"), ["replace", `/?dir=x#/s/${ID}`]);
  assert.equal(location.hash, `#/s/${ID}`);
  assert.equal(document.body.classList.contains("all-view"), false);
});

test("the session's hash is replaced, and not written while All sessions is open", () => {
  const open = harness({ hash: "#/sessions" });
  open.views.setSessionHash(ID);
  assert.equal(open.calls.some((c) => c[0] === "replace"), false);

  const { views, calls } = harness({ hash: `#/s/${OTHER}` });
  views.setSessionHash(ID);
  assert.deepEqual(calls, [["replace", `/?dir=x#/s/${ID}`]]);
  views.setSessionHash(ID);
  assert.equal(calls.length, 1); // the same hash: no write
});

test("keepSessionHash: writes the session's hash from a session view; an already-right hash is alone", () => {
  const { views, calls, location } = harness({ hash: `#/s/${OTHER}`, selected: ID });
  views.keepSessionHash(ID);
  assert.deepEqual(calls.filter(([kind]) => kind === "replace"), [["replace", `/?dir=x#/s/${ID}`]]);
  assert.equal(location.hash, `#/s/${ID}`);

  const same = harness({ hash: `#/s/${ID}`, selected: ID });
  same.views.keepSessionHash(ID);
  assert.deepEqual(same.calls.filter(([kind]) => kind === "replace"), []);
});

test("keepSessionHash: an empty id, All sessions, and a pages view own the URL: no write", () => {
  const empty = harness({ hash: "", selected: ID });
  empty.views.keepSessionHash("");
  assert.deepEqual(empty.calls.filter(([kind]) => kind === "replace"), []);

  const open = harness({ hash: "#/sessions", selected: ID });
  open.views.keepSessionHash(ID);
  assert.deepEqual(open.calls.filter(([kind]) => kind === "replace"), []);
  assert.equal(open.location.hash, "#/sessions");

  const list = harness({ hash: "#/pages", selected: ID, list: true });
  list.views.keepSessionHash(ID);
  assert.deepEqual(list.calls.filter(([kind]) => kind === "replace"), []);
  assert.equal(list.location.hash, "#/pages");

  const page = harness({ hash: "#/p/usage", selected: ID });
  page.views.keepSessionHash(ID);
  assert.deepEqual(page.calls.filter(([kind]) => kind === "replace"), []);
  assert.equal(page.location.hash, "#/p/usage");
});

test("applyView at #/sessions shows the view in the server's order and refreshes without the stream", () => {
  const { views, calls, store } = harness({ hash: "#/sessions", events: false });
  views.applyView();
  assert.equal(document.body.classList.contains("all-view"), true);
  assert.equal(document.querySelector("#stripStatus").getAttribute("aria-pressed"), "true");
  assert.deepEqual(store.sessions.map((s) => s.id), ["a", "b"]);
  assert.ok(calls.some((c) => c[0] === "refresh"));
  assert.ok(calls.some((c) => c[0] === "pictures.close"));
});

test("leaving the view ends select mode unless a batch runs", () => {
  const { views, calls, lists } = harness({ hash: "" });
  lists.selecting.on = true;
  views.applyView();
  assert.ok(calls.some((c) => c[0] === "leaveSelect"));
  assert.equal(document.querySelector("#stripStatus").getAttribute("aria-pressed"), "false");
});

test("a hash change applies the view and selects the session it names", () => {
  const { calls, location, listeners } = harness({ hash: "", selected: OTHER });
  location.hash = `#/s/${ID}`;
  listeners.hashchange();
  assert.ok(calls.some((c) => c[0] === "title"));
  assert.deepEqual(calls.filter((c) => c[0] === "select"), [["select", ID]]);
});

test("an address that changed opens its session, the page's own as it loads opens nothing anew", () => {
  const opens = (calls) => calls.filter(([name]) => name === "opened" || name === "select");
  const load = harness({ hash: `#/s/${ID}` });
  load.views.selectFromHash({ load: true });
  assert.deepEqual(opens(load.calls), [["select", ID]]);
  const later = harness({ hash: `#/s/${ID}`, selected: OTHER });
  later.listeners.hashchange();
  assert.deepEqual(opens(later.calls), [["opened", ID], ["select", ID]]);
  const same = harness({ hash: `#/s/${ID}`, selected: ID });
  same.listeners.hashchange();
  assert.deepEqual(opens(same.calls), []);
});

test("an address from a push or the away list is an open, on a load too; it is read once and leaves the address", async () => {
  const seen = (calls) => calls.filter(([name]) => ["opened", "select", "answer", "replace"].includes(name));
  const load = harness({ hash: `#/s/${ID}?from=push` });
  load.views.selectFromHash({ load: true });
  assert.deepEqual(seen(load.calls), [["replace", `/?dir=x#/s/${ID}`], ["opened", ID], ["select", ID]]);
  load.views.selectFromHash({ load: true });
  assert.equal(seen(load.calls).length, 3, "a reload is no open");

  const answer = harness({ hash: `#/s/${ID}?from=away&at=answer` });
  answer.views.selectFromHash({ load: true });
  await new Promise((r) => setImmediate(r));
  assert.deepEqual(seen(answer.calls).slice(1), [["opened", ID], ["select", ID], ["answer", ID]]);

  const same = harness({ hash: `#/s/${ID}?from=push`, selected: ID });
  same.listeners.hashchange();
  assert.deepEqual(seen(same.calls), [["replace", `/?dir=x#/s/${ID}`], ["opened", ID]], "on view already: said, not loaded again");

  const own = harness({ hash: `#/s/${ID}?from=push`, pinnedSession: ID, canSessions: false });
  own.views.selectFromHash({ load: true });
  assert.deepEqual(seen(own.calls), [["select", ID]], "a participant's page has no list");
});

test("a claim link keeps its own words", () => {
  const link = harness({ hash: `#/s/${ID}?t=1a2b3c4d&q=x` });
  link.views.selectFromHash({ load: true });
  assert.ok(!link.calls.some(([name]) => name === "replace"));
  assert.ok(link.calls.some(([name]) => name === "claim.pending"));
});

test("the start page's hash with a session open clears it; a pinned page keeps its one session", () => {
  const start = harness({ hash: "#/", selected: ID });
  start.views.selectFromHash();
  assert.ok(start.calls.some((c) => c[0] === "clear"));

  const own = harness({ hash: `#/s/${OTHER}`, pinnedSession: ID, canSessions: false });
  own.views.selectFromHash();
  assert.deepEqual(own.calls.filter((c) => c[0] === "select"), [["select", ID]]);
});

test("a page hash opens the page view in place of the session area, and selects nothing", () => {
  const { views, calls, pageCalls, location, listeners } = harness({ hash: "", selected: ID });
  location.hash = "#/p/usage";
  listeners.hashchange();
  assert.equal(document.body.classList.contains("page-view"), true);
  assert.equal(document.body.classList.contains("all-view"), false);
  assert.deepEqual(pageCalls, [["open", "usage"]]);
  assert.equal(views.pageOpen(), "usage");
  assert.equal(calls.some((c) => c[0] === "select" || c[0] === "clear"), false);
  location.hash = `#/s/${ID}`;
  listeners.hashchange();
  assert.equal(document.body.classList.contains("page-view"), false);
  assert.deepEqual(pageCalls.at(-1), ["close"]);
});

// What a session's link on a page does (page_table.js): the browser changes
// the hash, and Back changes it again.
test("a session's link on a page closes the page and selects the session, one already selected just shows; Back opens the page again", () => {
  for (const [selected, selects] of [[OTHER, [["select", ID]]], [ID, []]]) {
    const { calls, pageCalls, location, listeners } = harness({ hash: "", selected });
    location.hash = "#/p/usage";
    listeners.hashchange();
    location.hash = `#/s/${ID}`;
    listeners.hashchange();
    assert.equal(document.body.classList.contains("page-view"), false);
    assert.deepEqual(calls.filter((c) => c[0] === "select" || c[0] === "clear"), selects);
    assert.equal(calls.some((c) => c[0] === "replace"), false, "the page keeps its history entry");
    location.hash = "#/p/usage";
    listeners.hashchange();
    assert.equal(document.body.classList.contains("page-view"), true);
    assert.deepEqual(pageCalls, [["open", "usage"], ["close"], ["open", "usage"]]);
  }
});

test("no page without the capability, whatever else the page is", () => {
  const none = harness({ hash: "#/p/usage", pages: null });
  none.views.applyView();
  assert.equal(none.views.pageOpen(), null);
  assert.equal(document.body.classList.contains("page-view"), false);

  // A pinned page (a participant's): no pages view, so no page.
  const own = harness({ hash: "#/p/usage", pinnedSession: ID, canSessions: false, pages: null });
  own.views.applyView();
  assert.equal(own.views.pageOpen(), null);
  // The pages view decides, not the pinned session.
  const pinned = harness({ hash: "#/p/usage", pinnedSession: ID });
  pinned.views.applyView();
  assert.equal(pinned.views.pageOpen(), "usage");
});

test("while a page is open the session's hash isn't written; a session picked leaves the page for it", () => {
  const { views, calls, location } = harness({ hash: "#/p/usage", selected: ID });
  views.setSessionHash(null);
  assert.equal(calls.some((c) => c[0] === "replace"), false);
  views.setSessionHash(OTHER);
  assert.deepEqual(calls.find((c) => c[0] === "replace"), ["replace", `/?dir=x#/s/${OTHER}`]);
  assert.equal(location.hash, `#/s/${OTHER}`);
});

test("Back without the Pages capability: history.back() when this page opened it, else All sessions in its entry; the label says where", () => {
  const pushed = harness({ hash: `#/s/${ID}`, selected: ID });
  pushed.views.openPage("usage");
  assert.equal(pushed.location.hash, "#/p/usage");
  assert.equal(pushed.views.pageBackLabel(), "Back");
  pushed.views.closePage();
  assert.deepEqual(pushed.calls.at(-1), ["back"]);

  const fromAll = harness({ hash: "#/sessions" });
  fromAll.views.openPage("usage");
  assert.equal(fromAll.views.pageBackLabel(), "Sessions");

  const loaded = harness({ hash: "#/p/usage" });
  assert.equal(loaded.views.pageBackLabel(), "Sessions");
  loaded.views.closePage();
  assert.deepEqual(loaded.calls.find((c) => c[0] === "replace"), ["replace", "/?dir=x#/sessions"]);
  assert.equal(loaded.location.hash, "#/sessions");

  const gone = harness({ hash: "#/p/usage" });
  gone.views.leavePage();
  assert.equal(gone.location.hash, "#/sessions");
});

test("Back from a page returns to All sessions; Esc then goes back to the session", () => {
  const { views, calls, location, listeners } = harness({ hash: `#/s/${ID}`, selected: ID });
  views.openAllView();
  location.hash = "#/sessions";
  listeners.hashchange();
  views.openPage("usage");
  location.hash = "#/p/usage";
  listeners.hashchange();
  views.closePage();
  location.hash = "#/sessions";
  listeners.hashchange();
  views.closeAllView();
  assert.deepEqual(calls.filter(([kind]) => kind === "back"), [["back"], ["back"]]);
});

// The Pages list, #/pages (the pages pill).
const pressed = () => document.querySelector("#pagesBtn").getAttribute("aria-pressed");
const go = (h, hash) => { h.location.hash = hash; h.listeners.hashchange(); };

test("#/pages opens the list in place of the session area, selects nothing, and presses the pages pill", () => {
  const h = harness({ hash: "", selected: ID, list: true });
  go(h, "#/pages");
  assert.equal(h.views.listOpen(), true);
  assert.equal(document.body.classList.contains("pages-list"), true);
  assert.equal(document.body.classList.contains("page-view"), false);
  assert.deepEqual(h.listCalls, ["open"]);
  assert.equal(pressed(), "true");
  assert.equal(h.calls.some((c) => c[0] === "select" || c[0] === "clear"), false);
  go(h, `#/s/${ID}`);
  assert.equal(document.body.classList.contains("pages-list"), false);
  assert.equal(h.listCalls.at(-1), "close");
  assert.equal(pressed(), "false");
});

test("no list without the capability, whatever else the page is", () => {
  const none = harness({ hash: "#/pages", list: false });
  none.views.applyView();
  assert.equal(none.views.listOpen(), false);
  assert.equal(document.body.classList.contains("pages-list"), false);
  const own = harness({ hash: "#/pages", pinnedSession: ID, canSessions: false, list: false });
  own.views.applyView();
  assert.equal(own.views.listOpen(), false);
  const pinned = harness({ hash: "#/pages", pinnedSession: ID, list: true });
  pinned.views.applyView();
  assert.equal(pinned.views.listOpen(), true);
});

test("the pill: from a session pushes #/pages; on the list already, nothing; a page is pressed too", () => {
  const h = harness({ hash: `#/s/${ID}`, selected: ID, list: true });
  h.views.openPagesList();
  assert.equal(h.location.hash, "#/pages");
  h.listeners.hashchange();
  h.views.openPagesList();
  assert.equal(h.calls.some((c) => c[0] === "replace" || c[0] === "back"), false);
  h.views.openPage("usage");
  go(h, "#/p/usage");
  assert.equal(pressed(), "true");
  assert.equal(h.views.pageBackLabel(), "Pages");
});

test("a list or page with nowhere to go back to: the list leaves for the session's hash, a page for the list", () => {
  const list = harness({ hash: "#/pages", selected: ID, list: true });
  list.views.applyView();
  list.views.closePagesList();
  assert.deepEqual(list.calls.find((c) => c[0] === "replace"), ["replace", `/?dir=x#/s/${ID}`]);

  const loaded = harness({ hash: "#/p/usage", list: true });
  assert.equal(loaded.views.pageBackLabel(), "Pages");
  loaded.views.closePage();
  assert.equal(loaded.location.hash, "#/pages");

  const gone = harness({ hash: "#/p/usage", list: true });
  gone.views.leavePage();
  assert.equal(gone.location.hash, "#/pages");

  const fromAnswer = harness({ hash: `#/s/${ID}`, selected: ID, list: true });
  fromAnswer.views.openPage("usage");
  assert.equal(fromAnswer.views.pageBackLabel(), "Back");
});

test("while the list is open the session's hash isn't written; a session picked leaves the list for it", () => {
  const h = harness({ hash: "#/pages", selected: ID, list: true });
  h.views.setSessionHash(null);
  assert.equal(h.calls.some((c) => c[0] === "replace"), false);
  assert.equal(h.location.hash, "#/pages");
  assert.equal(h.views.pagesAreaOpen(), true);
  h.views.setSessionHash(OTHER);
  assert.equal(h.location.hash, `#/s/${OTHER}`);
  assert.equal(h.views.pagesAreaOpen(), false);
});

// A browser's history as a stack: push, back, forward, replace, each entry
// with its own state (history.state); a hash change by back or forward calls
// the hashchange listener, as the browser does (pushState fires none).
function stack(start, { selected = ID } = {}) {
  const entries = [{ hash: start, state: null }];
  let at = 0;
  const listeners = {};
  const location = {
    pathname: "/", search: "",
    get hash() { return entries[at].hash; },
    set hash(h) {
      if (h === entries[at].hash) return;
      entries.splice(at + 1, Infinity, { hash: h, state: null });
      at += 1;
      listeners.hashchange?.();
    },
  };
  const urlHash = (url) => (url.indexOf("#") >= 0 ? url.slice(url.indexOf("#")) : "");
  const move = (to) => {
    if (to < 0 || to >= entries.length) return;
    const before = entries[at].hash;
    at = to;
    if (entries[at].hash !== before) listeners.hashchange?.();
  };
  const history = {
    get state() { return entries[at].state; },
    pushState: (state, _t, url) => { entries.splice(at + 1, Infinity, { hash: urlHash(url), state }); at += 1; },
    replaceState: (state, _t, url) => { entries[at] = { hash: urlHash(url), state }; },
    back: () => move(at - 1),
    forward: () => move(at + 1),
  };
  const win = { location, history, addEventListener: (name, fn) => { listeners[name] = fn; } };
  document.body.innerHTML = '<button id="stripStatus"></button><button id="pagesBtn"></button><input id="filter"><div id="topStrip"></div>';
  const store = { selected, sessions: [], update() {} };
  const lists = { selecting: { on: false }, leaveSelect() {}, chainPop: { close() {} }, familyPop: { close() {} } };
  const views = createViews({
    win, doc: document, pinnedSession: null, canSessions: true, store, lists, topStripEl: document.querySelector("#topStrip"),
    pictures: { close() {} }, eventsLive: () => true, refresh() {}, updateSessionTitle() {}, select() {}, clearSelection() {},
    ownerClaim: () => ({}), pages: { open() {}, close() {} }, pagesList: { open() {}, close() {} },
  });
  return { views, history, hashes: () => entries.map((e) => e.hash), at: () => at };
}
const S = `#/s/${ID}`;

test("history: pill -> list -> card -> Back -> list Back: two backs, back on the session, no entry added", () => {
  const h = stack(S);
  h.views.openPagesList();
  h.views.openPage("usage");
  assert.equal(h.views.pageBackLabel(), "Pages");
  h.views.closePage();
  assert.equal(h.views.listOpen(), true);
  h.views.closePagesList();
  assert.deepEqual(h.hashes(), [S, "#/pages", "#/p/usage"]);
  assert.equal(h.at(), 0);
});

test("history: an answer's link -> page -> pill -> list Back -> page Back: the page keeps \"Back\" and goes to the session", () => {
  const h = stack(S);
  h.views.openPage("usage");
  assert.equal(h.views.pageBackLabel(), "Back");
  h.views.openPagesList();
  h.views.closePagesList();
  assert.equal(h.views.pageOpen(), "usage");
  assert.equal(h.views.pageBackLabel(), "Back", "the label survives the trip to the list");
  h.views.closePage();
  assert.equal(h.at(), 0);
  assert.deepEqual(h.hashes(), [S, "#/p/usage", "#/pages"], "no duplicate entry");
});

test("history: list -> sessions pill -> All sessions' Back -> list Back: back on the session, no duplicate", () => {
  const h = stack(S);
  h.views.openPagesList();
  h.views.openAllView();
  h.views.closeAllView();
  assert.equal(h.views.listOpen(), true);
  h.views.closePagesList();
  assert.equal(h.at(), 0);
  assert.deepEqual(h.hashes(), [S, "#/pages", "#/sessions"]);
});

test("history: list -> card -> browser Back -> Forward -> pill -> list Back -> page Back: no stale entries pile up", () => {
  const h = stack(S);
  h.views.openPagesList();
  h.views.openPage("usage");
  h.history.back();
  h.history.forward();
  assert.equal(h.views.pageOpen(), "usage");
  assert.equal(h.views.pageBackLabel(), "Pages");
  h.views.openPagesList(); // the page came from the list: back to it
  assert.equal(h.views.listOpen(), true);
  assert.equal(h.at(), 1);
  h.views.closePagesList();
  assert.equal(h.at(), 0);
  assert.deepEqual(h.hashes(), [S, "#/pages", "#/p/usage"]);
});

test("history: a page gone (Delete) after it was opened from the list goes back to that list, no second #/pages", () => {
  const h = stack(S);
  h.views.openPagesList();
  h.views.openPage("usage");
  h.views.leavePage();
  assert.equal(h.views.listOpen(), true);
  assert.equal(h.at(), 1);
  h.views.closePagesList();
  assert.equal(h.at(), 0);
  assert.deepEqual(h.hashes(), [S, "#/pages", "#/p/usage"]);
});

test("history: a page typed in (no state): Back and a Delete put the list in its entry, whose Back leaves for the session", () => {
  for (const leave of ["closePage", "leavePage"]) {
    const h = stack(S);
    h.views.openPagesList();
    // A typed hash: a new entry with no state.
    h.history.pushState(null, "", "/#/p/usage");
    h.views.applyView();
    assert.equal(h.views.pageBackLabel(), "Pages");
    h.views[leave]();
    assert.deepEqual(h.hashes(), [S, "#/pages", "#/pages"], leave);
    h.views.closePagesList();
    assert.deepEqual(h.hashes(), [S, "#/pages", S], leave);
  }
});
