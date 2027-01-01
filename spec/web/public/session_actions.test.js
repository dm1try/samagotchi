// The page's whole-session actions (session_actions.js) over stand-in
// hooks: Delete, Stop, Continue, Archive and its Undo, a gone session.
// The refusals' and toasts' words are format.js' and chains.js'.
import { markupOf } from "./dom_shim.js";
import test from "node:test";
import assert from "node:assert/strict";
import { createSessionActions } from "../../../lib/samagotchi/web/public/session_actions.js";
import { STEP_LIMIT_WORDS } from "../../../lib/samagotchi/web/public/continue_line.js";
import { createSessionStore } from "../../../lib/samagotchi/web/public/session_store.js";

function failure(status, code = null, message = "boom", body = null) {
  return Object.assign(new Error(message), { status, code, body });
}

// +api+: overrides of the data.js calls (each records its call in +calls+).
// +holds+: what the worker answers GET …/holds with; +sheet+ stands in for
// stop_sheet.js' sheet (the default opens when there is something, as it does).
function harness({ list = [{ id: "s1aaaaaaaa" }], open = "s1aaaaaaaa", api = {}, confirms = true, eventsLive = true,
                  holds = [], schedules = undefined, sheet = null, deleteSheet = null, doc = null, waiting = () => false } = {}) {
  // world.state reads the page's session store (Stop writes its status there).
  const store = createSessionStore({ initial: { status: "running" } });
  const world = { selected: open, sessions: list, get state() { return store.current; } };
  const log = [];
  const calls = [];
  const toasts = [];
  const alerts = [];
  const opened = [];
  // The drafts' moves and drops (drafts.js), in order with the log's clearSelection.
  const drafts = [];
  // Each confirm's text; +confirms+ is the answer, or one per confirm in turn.
  const asked = [];
  const wrap = (name, fallback) => async (...args) => {
    calls.push([name, ...args]);
    return (api[name] || fallback)(...args);
  };
  // The bar's redraw, registered as app.js registers it (a touch for the
  // continue in-flight set).
  store.on("infoBar", () => log.push(`infoBar ${[...actions.continuing].join(",")}`));
  const actions = createSessionActions({
    selected: () => world.selected,
    store,
    sessions: () => world.sessions,
    setSessions: (next) => { world.sessions = next; },
    api: {
      deleteSession: wrap("deleteSession", async () => ({})),
      stopSession: wrap("stopSession", async () => ({})),
      continueSession: wrap("continueSession", async () => ({ id: "s2bbbbbbbb", continues: "s1aaaaaaaa" })),
      archiveSession: wrap("archiveSession", async (id) => ({ archived: [id], stopped: [] })),
      unarchiveSession: wrap("unarchiveSession", async (id) => ({ unarchived: [id] })),
      sessionHolds: wrap("sessionHolds", async () => (schedules === undefined ? { holds } : { holds, schedules })),
      stopSessionHolds: wrap("stopSessionHolds", async () => ({ status: "stopped", stopped: {} })),
      deletePlan: wrap("deletePlan", async () => ({ chained: false, link: {} })),
      deleteChain: wrap("deleteChain", async () => ({})),
    },
    eventsLive: () => eventsLive,
    refresh: () => log.push("refresh"),
    select: async (id) => { log.push(`select ${id}`); world.selected = id; },
    clearSelection: () => { log.push("clearSelection"); drafts.push("clearSelection"); world.selected = null; },
    moveDraft: (from, to) => drafts.push(["move", from, to]),
    handOverDraft: (from, to, created) => { log.push(`handOver ${from} → ${to}`); drafts.push(["handOver", from, to, created?.id ?? null]); },
    revealDraft: () => log.push("reveal"),
    dropDraft: (id) => drafts.push(["drop", id]),
    waiting,
    showNotice: (text) => log.push(`notice ${text}`),
    toast: (text, action = null, options = {}) => toasts.push({ text, action, options }),
    addCreatedSession: (created) => log.push(`created ${created.id}`),
    closeLiveStream: () => log.push("closeLiveStream"),
    workerGone: (id) => log.push(`workerGone ${id} stopping=${actions.stoppingId()}`),
    alert: (text) => alerts.push(text),
    confirm: (text) => { asked.push(text); return Array.isArray(confirms) ? confirms.shift() : confirms; },
    stopSheet: sheet ?? { open: (id, held, waiting) => {
      opened.push(waiting === undefined || (Array.isArray(waiting) && !waiting.length) ? [id, held] : [id, held, waiting]);
      return Array.isArray(held) && held.length > 0;
    } },
    deleteSheet,
    doc,
  });
  return { actions, world, log, calls, toasts, alerts, opened, asked, drafts };
}

// The 409 a delete or an archive answers while background tasks it would
// take still run (SessionManager::RunningTasks).
const TASKS = { running: [{ session_id: "s1aaaaaaaa", id: "20261120-3f9a2c1d", command: "npm run dev" },
                          { session_id: "s1aaaaaaaa", id: "20261120-0badf00d", command: "rspec" }],
                unverified: [], unreadable: [] };
const tasksRunning = (op) => failure(409, "tasks_running", "background tasks it started are still running: npm run dev, rspec",
                                      { error: "tasks_running", op, tasks: TASKS });
const tick = () => new Promise((resolve) => setTimeout(resolve, 0));
const STOPPED = { tasks_stopped: TASKS.running, tasks_not_stopped: [] };

// The delete sheet's shell, as delete_sheet.js createDeleteSheet's: each
// host it hands out records what it showed and where it was anchored.
function fakeSheet() {
  const sheet = { hosts: [] };
  sheet.host = (anchor, id) => {
    const host = { anchor, id, back: false, shown: [], closed: 0, flow: null };
    host.show = (tpl) => host.shown.push(markupOf(tpl));
    host.close = () => { host.closed += 1; };
    host.wire = (flow) => { host.flow = flow; };
    sheet.hosts.push(host);
    return host;
  };
  return sheet;
}

// A document with ⋯ and the cards' archive buttons (+cards+: their ids; a
// box unless listed in +hidden+).
function fakeDoc({ cards = [], hidden = [] } = {}) {
  const more = { id: "infoMoreBtn", getClientRects: () => [1] };
  const arch = cards.map((id) => ({ dataset: { arch: id }, getClientRects: () => (hidden.includes(id) ? [] : [1]) }));
  return {
    more, arch,
    querySelector: (sel) => (sel === "#infoMoreBtn" ? more : null),
    querySelectorAll: (sel) => arch.filter((el) => sel === `[data-arch="${el.dataset.arch}"]`),
  };
}

const plan = (link = {}) => ({ chained: false, session_id: "s1aaaaaaaa",
  link: { digest: "d0", delegates: { delete: [], leave: [] }, tasks: { running: [], unverified: [], unreadable: [] }, worker: null,
          refusal: null, ...link } });

test("confirmDelete: no browser confirm: the sheet opens at the card's ✕ (else ⋯), and its tap deletes; the list drops it", async () => {
  const sheet = fakeSheet();
  const doc = fakeDoc();
  const h = harness({ list: [{ id: "s1aaaaaaaa" }, { id: "s2bbbbbbbb" }], sheet: undefined, deleteSheet: sheet, doc,
                      api: { deletePlan: async () => plan(), deleteSession: async () => ({ deleted: ["s1aaaaaaaa"] }) } });
  const card = { card: true };
  h.actions.confirmDelete("s1aaaaaaaa", { anchor: card });
  h.actions.confirmDelete("s2bbbbbbbb");
  assert.deepEqual(sheet.hosts.map((x) => x.anchor), [card, doc.more]);
  await tick();
  sheet.hosts[0].flow.act("this");
  await tick();
  assert.deepEqual(h.calls.filter(([n]) => n === "deleteSession"), [["deleteSession", "s1aaaaaaaa", { expect: "d0" }]]);
  assert.deepEqual(h.world.sessions.map((s) => s.id), ["s2bbbbbbbb"]);
  assert.deepEqual(h.log, ["clearSelection"]);
  assert.deepEqual(h.toasts.map((t) => t.text), ["Deleted s1aaaaaa"]);
  assert.deepEqual([h.asked, h.alerts], [[], []]);
});

test("confirmDelete: running tasks are one sheet and one tap: the named ids go with the delete, the toast says what stopped", async () => {
  const sheet = fakeSheet();
  const h = harness({ deleteSheet: sheet, doc: fakeDoc(),
                      api: { deletePlan: async () => plan({ tasks: TASKS }), deleteSession: async () => ({ deleted: ["s1aaaaaaaa"], ...STOPPED }) } });
  h.actions.confirmDelete("s1aaaaaaaa");
  await tick();
  assert.match(sheet.hosts[0].shown.at(-1), />Stop them and delete</);
  sheet.hosts[0].flow.act("this");
  await tick();
  assert.deepEqual(h.calls.at(-1), ["deleteSession", "s1aaaaaaaa",
                                    { expect: "d0", stopTasks: true, tasks: ["20261120-3f9a2c1d", "20261120-0badf00d"] }]);
  assert.deepEqual(h.toasts.map((t) => t.text), ["Deleted s1aaaaaa · stopped 2 background tasks"]);
  assert.deepEqual([h.asked, h.alerts], [[], []]);
});

test("confirmDelete: a terminal's one-turn run is the plan's refusal in the sheet: no alert, no delete", async () => {
  const sheet = fakeSheet();
  const h = harness({ list: [{ id: "s1aaaaaaaa", owner: "tui" }], deleteSheet: sheet, doc: fakeDoc(),
                      api: { deletePlan: async () => plan({ refusal: { reason: "owned_by_tui", message: "session s1aaaaaaaa is busy; let it finish first" } }) } });
  h.actions.confirmDelete("s1aaaaaaaa");
  await tick();
  assert.match(sheet.hosts[0].shown.at(-1), /Can't delete s1aaaaaa now/);
  assert.deepEqual(h.calls.map(([n]) => n), ["deletePlan"]);
  assert.deepEqual(h.alerts, []);
});

test("confirmDelete: the sheet closed while its tap runs: a refusal that comes after is a sticky toast", async () => {
  const sheet = fakeSheet();
  let reject;
  const h = harness({ deleteSheet: sheet, doc: fakeDoc(),
                      api: { deletePlan: async () => plan(), deleteSession: () => new Promise((_resolve, no) => { reject = no; }) } });
  h.actions.confirmDelete("s1aaaaaaaa");
  await tick();
  const host = sheet.hosts[0];
  host.live = () => host.closed === 0;
  host.flow.act("this");
  host.close();
  reject(failure(409, "tui_owned", "a terminal chi has it open"));
  await tick();
  assert.deepEqual(h.toasts.map((t) => [t.text, t.options.sticky]), [["Can't delete s1aaaaaa: a terminal chi has it open", true]]);
  assert.deepEqual(h.world.sessions, [{ id: "s1aaaaaaaa" }]);
});

test("confirmDelete: a chain delete that kept a link part-way is a sticky toast", async () => {
  const sheet = fakeSheet();
  const chained = { chained: true, session_id: "s2bbbbbbbb", position: 2, size: 2, cut_off: false,
                    link: { digest: "dl", previous_id: "s1aaaaaaaa", delegates: { delete: [], leave: [] } },
                    chain: { digest: "dc", links: 2, delegates: { delete: [], leave: [] } } };
  const h = harness({ list: [{ id: "s1aaaaaaaa", archived: true }, { id: "s2bbbbbbbb", continues: "s1aaaaaaaa" }], deleteSheet: sheet,
                      doc: fakeDoc(), api: { deletePlan: async () => chained,
                                             deleteChain: async () => ({ deleted: ["s2bbbbbbbb"], left: ["s1aaaaaaaa"], refusal: "a terminal chi has it open" }) } });
  h.actions.confirmDelete("s2bbbbbbbb");
  await tick();
  sheet.hosts[0].flow.act("chain");
  await tick();
  assert.deepEqual(h.toasts.map((t) => [t.text, t.options?.sticky]),
                   [["Deleted the chain: 1 session. 1 link kept: a terminal chi has it open", true]]);
});

test("confirmDelete: undoing a continue hands the draft that followed it to the link that comes back", async () => {
  const sheet = fakeSheet();
  const chained = { chained: true, session_id: "s2bbbbbbbb", position: 2, size: 2, cut_off: false,
                    link: { digest: "dl", previous_id: "s1aaaaaaaa", moved: 1, notes: 0, unarchived: 1, delegates: { delete: [], leave: [] } },
                    chain: { digest: "dc", links: 2, delegates: { delete: [], leave: [] } } };
  const h = harness({ list: [{ id: "s1aaaaaaaa", archived: true }, { id: "s2bbbbbbbb", continues: "s1aaaaaaaa" }],
                      open: "s2bbbbbbbb", deleteSheet: sheet, doc: fakeDoc(),
                      api: { deletePlan: async () => chained,
                             deleteSession: async () => ({ deleted: ["s2bbbbbbbb"], unarchived: ["s1aaaaaaaa"], moved_back: [] }) } });
  h.actions.confirmDelete("s2bbbbbbbb");
  await tick();
  sheet.hosts[0].flow.act("this");
  await tick();
  assert.deepEqual(h.drafts.filter(([kind]) => kind === "move"), [["move", "s2bbbbbbbb", "s1aaaaaaaa"]]);
  assert.deepEqual(h.drafts.filter(([kind]) => kind === "drop"), []);
});

test("confirmDelete: a delete that brings nothing back drops the deleted id's draft", async () => {
  const sheet = fakeSheet();
  const h = harness({ list: [{ id: "s1aaaaaaaa" }], deleteSheet: sheet, doc: fakeDoc(),
                      api: { deletePlan: async () => plan(), deleteSession: async () => ({ deleted: ["s1aaaaaaaa"] }) } });
  h.actions.confirmDelete("s1aaaaaaaa");
  await tick();
  sheet.hosts[0].flow.act("this");
  await tick();
  assert.deepEqual(h.drafts.filter(([kind]) => kind === "move"), []);
  assert.deepEqual(h.drafts.filter(([kind]) => kind === "drop"), [["drop", "s1aaaaaaaa"]]);
});

test("deleteIn: the More panel's Delete always takes the panel as its host, for any session", async () => {
  const h = harness({ api: { deletePlan: async () => plan() } });
  const host = fakeSheet().host(null, "s1aaaaaaaa");
  assert.equal(h.actions.deleteIn("s1aaaaaaaa", host), true);
  assert.equal(h.actions.deleteIn("not-in-the-list", fakeSheet().host(null, "x")), true);
  await tick();
  assert.match(host.shown.at(-1), /data-act="del:this">Delete</);
});

test("setArchived: nothing in the way is one tap, no sheet, the Undo toast", async () => {
  const sheet = fakeSheet();
  const h = harness({ deleteSheet: sheet, doc: fakeDoc({ cards: ["s1aaaaaaaa"] }) });
  await h.actions.setArchived("s1aaaaaaaa", true);
  assert.deepEqual(sheet.hosts, []);
  assert.deepEqual(h.toasts.map((t) => [t.text, t.action?.label]), [["Archived s1aaaaaa", "Undo"]]);
});

test("setArchived: a 409 tasks_running opens the sheet at the card's archive button; its tap archives with the named ids, then Undo", async () => {
  let first = true;
  const sheet = fakeSheet();
  const doc = fakeDoc({ cards: ["s1aaaaaaaa", "s1aaaaaaaa"], hidden: [] });
  doc.arch[0].getClientRects = () => []; // the strip's, hidden
  const h = harness({ deleteSheet: sheet, doc, api: { archiveSession: async (id) => {
    if (first) { first = false; throw tasksRunning("archive"); }
    return { archived: [id], stopped: [], ...STOPPED, tasks_not_stopped: [{ session_id: "s1aaaaaaaa", id: "x-0badf00d", command: "rspec" }] };
  } } });
  await h.actions.setArchived("s1aaaaaaaa", true);
  assert.equal(sheet.hosts[0].anchor, doc.arch[1]);
  assert.match(sheet.hosts[0].shown.at(-1), />Stop them and archive</);
  assert.deepEqual(h.toasts, []);
  sheet.hosts[0].flow.act("archive");
  await tick();
  assert.deepEqual(h.calls, [["archiveSession", "s1aaaaaaaa"],
                             ["archiveSession", "s1aaaaaaaa", { stopTasks: true, tasks: ["20261120-3f9a2c1d", "20261120-0badf00d"] }]]);
  assert.deepEqual(h.toasts.map((t) => t.text), ["Archived s1aaaaaa · stopped 2 background tasks · 1 not stopped: rspec"]);
  assert.equal(h.toasts[0].action.label, "Undo");
  assert.deepEqual([h.asked, h.alerts], [[], []]);
});

test("setArchived: a late 409 never takes a sheet opened since for another session: it is a sticky toast", async () => {
  const sheet = fakeSheet();
  let shownFor = null;
  sheet.openFor = () => shownFor;
  sheet.isOpen = () => shownFor !== null;
  let reject;
  const h = harness({ list: [{ id: "s1aaaaaaaa" }, { id: "s2bbbbbbbb" }], deleteSheet: sheet, doc: fakeDoc({ cards: ["s1aaaaaaaa"] }),
                      api: { archiveSession: () => new Promise((_resolve, no) => { reject = no; }) } });
  const asked = h.actions.setArchived("s1aaaaaaaa", true);
  shownFor = "s2bbbbbbbb"; // a card's ✕ on another session meanwhile
  reject(tasksRunning("archive"));
  await asked;
  assert.deepEqual(sheet.hosts, []);
  assert.deepEqual(h.toasts.map((t) => [t.text, t.options.sticky]),
                   [["Can't archive s1aaaaaa: background tasks it started are still running: npm run dev, rspec", true]]);
});

test("toggleArchiveSelected: the open session's archive sheet opens at ⋯", async () => {
  const sheet = fakeSheet();
  const doc = fakeDoc({ cards: ["s1aaaaaaaa"] });
  const h = harness({ deleteSheet: sheet, doc, api: { archiveSession: async () => { throw tasksRunning("archive"); } } });
  h.actions.toggleArchiveSelected();
  await tick();
  assert.equal(sheet.hosts[0].anchor, doc.more);
});

test("setArchived: any other refusal is the sheet's Can't archive; with no sheet, a sticky toast (never an alert)", async () => {
  const sheet = fakeSheet();
  const busy = failure(409, "busy", "a prompt is queued, which a resume would run; let it run first", { reason: "queued" });
  const h = harness({ deleteSheet: sheet, doc: fakeDoc(), api: { archiveSession: async () => { throw busy; } } });
  await h.actions.setArchived("s1aaaaaaaa", true);
  assert.match(sheet.hosts[0].shown.at(-1), /Can't archive s1aaaaaa now/);
  const bare = harness({ api: { archiveSession: async () => { throw failure(500, null, "disk full"); } } });
  await bare.actions.setArchived("s1aaaaaaaa", true);
  assert.deepEqual(bare.toasts.map((t) => [t.text, t.options.sticky]), [["Can't archive s1aaaaaa: disk full", true]]);
  assert.deepEqual([h.alerts, bare.alerts], [[], []]);
});

test("archiveOne: a batch's archive never retries; the 409 is its answer", async () => {
  const h = harness({ api: { archiveSession: async () => { throw tasksRunning("archive"); } } });
  const answer = await h.actions.archiveOne("s1aaaaaaaa", true);

  assert.equal(answer.ok, false);
  assert.equal(answer.error.code, "tasks_running");
  assert.deepEqual(h.calls, [["archiveSession", "s1aaaaaaaa"]]);
  assert.deepEqual(h.asked, []);
});

test("leaveGoneSession: only the open session goes back to the start page, with its notice", () => {
  const h = harness();
  h.actions.leaveGoneSession("other", "deleted");
  assert.deepEqual(h.log, []);
  h.actions.leaveGoneSession("s1aaaaaaaa", "deleted");
  assert.equal(h.log[0], "clearSelection");
  assert.match(h.log[1], /^notice .*s1aaaaaa/);
});

test("stopSelected: the stream's end is a stop while the request runs; the open session's worker is gone at once", async () => {
  let release;
  const h = harness({ eventsLive: false, api: { stopSession: () => new Promise((resolve) => { release = resolve; }) } });
  const stopping = h.actions.stopSelected();
  await new Promise((resolve) => setImmediate(resolve)); // the holds check comes first
  assert.equal(h.actions.stoppingId(), "s1aaaaaaaa");
  release({});
  await stopping;
  assert.equal(h.world.state.status, "stopped");
  // The status redraws the bar (the store); workerGone (the page's) the rest.
  assert.deepEqual(h.log, ["closeLiveStream", "infoBar ", "workerGone s1aaaaaaaa stopping=s1aaaaaaaa", "refresh"]);
  assert.equal(h.actions.stoppingId(), null);
});

test("Stop asks the worker what still runs first; with nothing it is the confirm and one stop", async () => {
  const h = harness();
  await h.actions.stopSelected();

  assert.deepEqual(h.calls, [["sessionHolds", "s1aaaaaaaa"], ["stopSession", "s1aaaaaaaa"]]);
  assert.deepEqual(h.opened, [["s1aaaaaaaa", []]]);
});

test("a second Stop while the holds read is under way asks nothing more: one confirm, one stop", async () => {
  let answer;
  const pending = new Promise((resolve) => { answer = resolve; });
  const h = harness({ api: { sessionHolds: () => pending } });
  const first = h.actions.stopSelected();
  const second = h.actions.stopSelected();
  answer({ holds: [] });
  await Promise.all([first, second]);

  assert.deepEqual(h.calls, [["sessionHolds", "s1aaaaaaaa"], ["stopSession", "s1aaaaaaaa"]]);
  assert.deepEqual(h.opened, [["s1aaaaaaaa", []]], "one sheet-or-confirm");
  await h.actions.stopSelected();
  assert.equal(h.calls.filter(([name]) => name === "sessionHolds").length, 2, "a later Stop asks again");
});

test("the open session changes while the holds read is under way: no sheet, no confirm, nothing stopped", async () => {
  let answer;
  const pending = new Promise((resolve) => { answer = resolve; });
  const held = [{ kind: "background_tasks", items: [{ id: "t1", label: "npm test", detail: "3m" }] }];
  const h = harness({ api: { sessionHolds: () => pending } });
  const stopping = h.actions.stopSelected();
  await new Promise((resolve) => setImmediate(resolve)); // the holds read is out
  h.world.selected = "s2bbbbbbbb"; // the page moved on while it was out
  answer({ holds: held });
  await stopping;

  assert.deepEqual(h.calls, [["sessionHolds", "s1aaaaaaaa"]], "no sheet, no confirm, no stop for the stale one");
  assert.deepEqual(h.opened, []);
  assert.deepEqual(h.asked, []);
});

test("with something stoppable the sheet decides: no confirm, nothing stopped yet", async () => {
  const held = [{ kind: "background_tasks", items: [{ id: "t1", label: "npm test", detail: "3m" }] }];
  const h = harness({ holds: held });
  await h.actions.stopSelected();

  assert.deepEqual(h.calls, [["sessionHolds", "s1aaaaaaaa"]]);
  assert.deepEqual(h.opened, [["s1aaaaaaaa", held]]);
});

test("a worker that can't answer what it holds is today's one-tap stop", async () => {
  const h = harness({ api: { sessionHolds: async () => { throw failure(503, "not_live", "no live bridge"); } } });
  await h.actions.stopSelected();

  assert.deepEqual(h.calls, [["sessionHolds", "s1aaaaaaaa"], ["stopSession", "s1aaaaaaaa"]]);
  assert.deepEqual(h.toasts, []);
});

// The schedules the stop leaves waiting (GET …/holds' +schedules+): said in
// the plain confirm, handed to the sheet beside the holds. An answer without
// the key (a chi web from before it) or a failed read says nothing more.
test("Stop with a schedule on the session: the confirm says it, and the stop goes on", async () => {
  const h = harness({ schedules: [{ id: "ab12cd34ef567890", title: "reflect samagotchi" }] });
  await h.actions.stopSelected();

  assert.equal(h.asked.length, 1);
  assert.equal(h.asked[0], 'Stop session s1aaaaaaaa?\n\nSchedule "reflect samagotchi" runs on this session. '
    + "It is skipped while the session is stopped, and turns itself off after enough skips. Your message starts it again.");
  assert.deepEqual(h.calls, [["sessionHolds", "s1aaaaaaaa"], ["stopSession", "s1aaaaaaaa"]]);
});

test("Stop's confirm is as it was with no schedules, an answer without the key, or a failed read", async () => {
  for (const options of [{ schedules: [] }, {}, { api: { sessionHolds: async () => { throw failure(503, "not_live", "x"); } } }]) {
    const h = harness(options);
    await h.actions.stopSelected();
    assert.deepEqual(h.asked, ["Stop session s1aaaaaaaa?"], JSON.stringify(options));
  }
});

test("with something to stop, the sheet gets the schedules beside the holds", async () => {
  const held = [{ kind: "reminders", items: [{ id: "r1", label: "standup" }] }];
  const waiting = [{ id: "ab12cd34ef567890", title: "reflect" }];
  const h = harness({ holds: held, schedules: waiting });
  await h.actions.stopSelected();

  assert.deepEqual(h.opened, [["s1aaaaaaaa", held, waiting]]);
  assert.deepEqual(h.asked, []);
});

// The sheet's "Stop session only" (app.js wires it as { asked: true }): the
// sheet already asked, so no second holds read, no sheet, no confirm: one stop.
test("the sheet's Stop session only: one stop, no second holds read, no sheet, no confirm", async () => {
  const held = [{ kind: "reminders", items: [{ id: "r1", label: "standup", detail: "every 1d" }] }];
  const h = harness({ holds: held, confirms: false });
  await h.actions.stopSelected("s1aaaaaaaa", { asked: true });

  assert.deepEqual(h.calls, [["stopSession", "s1aaaaaaaa"]]);
  assert.deepEqual(h.opened, []);
  assert.deepEqual(h.asked, []);
});

test("the sheet's Stop all: the worker's stop-all step, then the stop; a failed step is a sticky toast and stops anyway", async () => {
  const h = harness();
  await h.actions.stopSelected("s1aaaaaaaa", { stopHolds: true });
  assert.deepEqual(h.calls, [["stopSessionHolds", "s1aaaaaaaa"], ["stopSession", "s1aaaaaaaa"]]);

  const failed = harness({ api: { stopSessionHolds: async () => { throw failure(502, "bridge_error", "the worker refused"); } } });
  await failed.actions.stopSelected("s1aaaaaaaa", { stopHolds: true });
  assert.deepEqual(failed.calls, [["stopSessionHolds", "s1aaaaaaaa"], ["stopSession", "s1aaaaaaaa"]]);
  assert.match(failed.toasts[0].text, /Can't stop what the session runs: the worker refused — stopping the session anyway/);
  assert.equal(failed.toasts[0].options.sticky, true);
});

// 409 stop_held: a continue, a delete or an archive holds the session
// (SessionTransition::Busy's stop words); a continue's new link is offered.
test("stopSelected: a held stop's toast is the holder's words, with Open on a continue's new link", async () => {
  const held = (body) => failure(409, "stop_held", body.message, { error: "stop_held", ...body });
  const continued = harness({ api: { stopSession: async () => {
    throw held({ kind: "continue", successor_id: "s2bbbbbbbb", message: "session s1aaaaaa is being continued as s2bbbbbbbb: stop that one" });
  } } });
  await continued.actions.stopSelected();
  assert.equal(continued.toasts.length, 1);
  assert.equal(continued.toasts[0].text, "Session s1aaaaaa is being continued as s2bbbbbbbb: stop that one");
  assert.equal(continued.toasts[0].options.sticky, true);
  assert.equal(continued.toasts[0].action.label, "Open s2bbbbbb");
  await continued.toasts[0].action.run();
  assert.ok(continued.log.includes("select s2bbbbbbbb"));

  const deleted = harness({ api: { stopSession: async () => {
    throw held({ kind: "delete", message: "session s1aaaaaa is being deleted" });
  } } });
  await deleted.actions.stopSelected();
  assert.equal(deleted.toasts[0].text, "Session s1aaaaaa is being deleted");
  assert.equal(deleted.toasts[0].action, null);
  assert.equal(deleted.toasts[0].options.sticky, true);
});

test("stopSelected: a refusal is a sticky toast; a switch meanwhile leaves the other session alone", async () => {
  const refused = harness({ api: { stopSession: async () => { throw failure(409, "owned_by_tui", "a terminal holds it"); } } });
  await refused.actions.stopSelected();
  assert.equal(refused.toasts.length, 1);
  assert.match(refused.toasts[0].text, /stop s1aaaaaa/);
  assert.equal(refused.toasts[0].options.sticky, true);
  assert.equal(refused.actions.stoppingId(), null);
  const switched = harness({ api: { stopSession: async () => { switched.world.selected = "s9"; return {}; } } });
  await switched.actions.stopSelected();
  assert.deepEqual(switched.log, []);
});

test("continueSelected: the previous link's draft (or the opener) goes to the next link, which opens and shows it; the previous one is marked archived", async () => {
  const h = harness();
  await h.actions.continueSelected();
  assert.deepEqual(h.calls, [["continueSession", "s1aaaaaaaa"]]);
  assert.equal(h.world.sessions[0].archived, true);
  assert.deepEqual(h.log, [
    "infoBar s1aaaaaaaa", "created s2bbbbbbbb", "handOver s1aaaaaaaa → s2bbbbbbbb", "select s2bbbbbbbb", "reveal", "infoBar ",
  ]);
  assert.deepEqual(h.drafts, [["handOver", "s1aaaaaaaa", "s2bbbbbbbb", "s2bbbbbbbb"]]);
  assert.equal(h.toasts.length, 1);
  assert.equal(h.toasts[0].action, null);
  assert.equal(h.toasts[0].options.sticky, false);
});

test("continueSelected: not while a line of the session has no answer: a toast says why; then it goes", async () => {
  let onItsWay = true;
  const h = harness({ waiting: (id) => id === "s1aaaaaaaa" && onItsWay });
  await h.actions.continueSelected();
  assert.deepEqual([h.calls, h.log, h.toasts.map((t) => t.text)], [[], [], ["Your message is still on its way. Continue once it is through."]]);
  onItsWay = false;
  await h.actions.continueSelected();
  assert.equal(h.calls.length, 1);
});

test("continueSelected: no Restore draft anywhere; on another session at the answer the draft is handed over all the same, the toast's Open shows it", async () => {
  let release;
  const h = harness({ api: { continueSession: () => new Promise((resolve) => { release = resolve; }) } });
  const going = h.actions.continueSelected();
  h.world.selected = "other";
  release({ id: "s2bbbbbbbb", continues: "s1aaaaaaaa" });
  await going;
  assert.deepEqual(h.drafts, [["handOver", "s1aaaaaaaa", "s2bbbbbbbb", "s2bbbbbbbb"]]);
  assert.ok(!h.log.includes("select s2bbbbbbbb") && !h.log.includes("reveal"));
  assert.equal(h.toasts.length, 1);
  assert.equal(h.toasts[0].action.label, "Open");
  assert.equal(h.toasts[0].options.sticky, false);
  assert.ok(!h.toasts.some((t) => t.action?.label === "Restore draft"));
});

test("continueSelected: a model fallback's warning stays sticky with no draft displaced", async () => {
  const h = harness({ api: { continueSession: async () => ({ id: "s2bbbbbbbb", continues: "s1aaaaaaaa", model_warning: "fell back" }) } });
  await h.actions.continueSelected();
  assert.equal(h.toasts[0].action, null);
  assert.equal(h.toasts[0].options.sticky, true);
});

test("continueSelected: a switch meanwhile offers Open instead; one continue per session at a time", async () => {
  let release;
  const h = harness({ api: { continueSession: () => new Promise((resolve) => { release = resolve; }) } });
  const first = h.actions.continueSelected();
  await h.actions.continueSelected(); // the same session: nothing
  assert.equal(h.calls.length, 1);
  h.world.selected = "other";
  release({ id: "s2bbbbbbbb", model_warning: "fell back" });
  await first;
  assert.equal(h.toasts[0].action.label, "Open");
  assert.equal(h.toasts[0].options.sticky, true);
  assert.ok(!h.log.includes("select s2bbbbbbbb"));
  await h.toasts[0].action.run();
  assert.equal(h.world.selected, "s2bbbbbbbb");
});

test("continueSelected: continued already opens that next link; other refusals are sticky toasts", async () => {
  const already = harness({
    api: { continueSession: async () => { throw failure(409, "continued", "continued", { next_id: "s3cccccccc" }); } },
  });
  await already.actions.continueSelected();
  assert.equal(already.world.selected, "s3cccccccc");
  assert.equal(already.toasts[0].text, "s1aaaaaa is continued already: opened s3cccccc");
  // The draft goes to the link that continues it (only into an empty one: drafts.js handOver), no opener.
  assert.deepEqual(already.drafts, [["handOver", "s1aaaaaaaa", "s3cccccccc", null]]);
  const other = harness({ api: { continueSession: async () => { throw failure(500, null, "boom"); } } });
  await other.actions.continueSelected();
  assert.match(other.toasts[0].text, /^Can't continue s1aaaaaa: /);
  assert.equal(other.toasts[0].options.sticky, true);
  assert.equal(other.actions.continuing.size, 0);
});

test("continueSelected with a task: the draft goes without the opener, the new link's id is the answer; refused, null and the words", async () => {
  const h = harness();
  assert.equal(await h.actions.continueSelected({ id: "s1aaaaaaaa", task: "fix it" }), "s2bbbbbbbb");
  assert.deepEqual(h.drafts, [["handOver", "s1aaaaaaaa", "s2bbbbbbbb", null]]);
  const bare = harness();
  await bare.actions.continueSelected({ id: "s1aaaaaaaa", task: "" });
  assert.deepEqual(bare.drafts, [["handOver", "s1aaaaaaaa", "s2bbbbbbbb", "s2bbbbbbbb"]], "alone: the button's opener");

  const offer = { continueSession: async () => { throw failure(409, "busy", "answer Continue or Stop first", { reason: "offer" }); } };
  const limited = harness({ api: offer });
  assert.equal(await limited.actions.continueSelected({ id: "s1aaaaaaaa", task: "" }), null);
  assert.equal(limited.toasts[0].text, `Can't continue s1aaaaaa: ${STEP_LIMIT_WORDS}`);
  const button = harness({ api: offer });
  await button.actions.continueSelected();
  assert.equal(button.toasts[0].text, "Can't continue s1aaaaaa: answer Continue or Stop first");
  assert.deepEqual(button.drafts, []);
});

test("setArchived: the ids flip at once, a toast offers Undo, and Undo's own toast offers none", async () => {
  const h = harness({ list: [{ id: "s1aaaaaaaa" }, { id: "kid" }],
                      api: { archiveSession: async () => ({ archived: ["s1aaaaaaaa", "kid"], stopped: [] }) } });
  await h.actions.setArchived("s1aaaaaaaa", true);
  assert.deepEqual(h.world.sessions.map((s) => s.archived), [true, true]);
  assert.equal(h.toasts[0].text, "Archived s1aaaaaa");
  assert.equal(h.toasts[0].action.label, "Undo");
  await h.toasts[0].action.run();
  assert.deepEqual(h.calls.at(-1), ["unarchiveSession", "s1aaaaaaaa"]);
  assert.equal(h.toasts[1].text, "Unarchived s1aaaaaa");
  assert.equal(h.toasts[1].action, null);
});

test("archiveOne: archiving a tree that holds the open session is a stop for its stream when the server stopped it", async () => {
  const list = [{ id: "parent" }, { id: "s1aaaaaaaa", parent_id: "parent" }];
  const h = harness({ list, api: { archiveSession: async () => ({ archived: ["parent", "s1aaaaaaaa"], stopped: ["s1aaaaaaaa"] }) } });
  const answer = await h.actions.archiveOne("parent", true);
  assert.equal(answer.ok, true);
  assert.deepEqual(h.log, ["closeLiveStream", "infoBar ", "workerGone s1aaaaaaaa stopping=s1aaaaaaaa"]);
  assert.equal(h.actions.stoppingId(), null);
  const failed = harness({ api: { unarchiveSession: async () => { throw failure(404); } } });
  const refused = await failed.actions.archiveOne("s1aaaaaaaa", false);
  assert.equal(refused.ok, false);
  assert.equal(refused.error.status, 404);
});

test("toggleArchiveSelected: archives the open session, or unarchives an archived one", async () => {
  const h = harness({ list: [{ id: "s1aaaaaaaa", archived: true }] });
  h.actions.toggleArchiveSelected();
  await new Promise((resolve) => setImmediate(resolve));
  assert.deepEqual(h.calls, [["unarchiveSession", "s1aaaaaaaa"]]);
  const none = harness({ open: null });
  none.actions.toggleArchiveSelected();
  assert.deepEqual(none.calls, []);
});


// ── The drafts of gone and deleted sessions (C3) ───────────────────────────

test("leaveGoneSession: the open session's draft goes to the start page's before it opens; another's is left to the sweep", () => {
  const h = harness();
  h.actions.leaveGoneSession("other", "deleted");
  assert.deepEqual(h.drafts, []);
  h.actions.leaveGoneSession("s1aaaaaaaa", "not_found");
  assert.deepEqual(h.drafts, [["move", "s1aaaaaaaa", ""], "clearSelection"]);
});

test("a delete from the sheet drops the deleted sessions' drafts after the start page opens; a session_gone meanwhile moves nothing", async () => {
  const sheet = fakeSheet();
  let gone;
  const h = harness({ list: [{ id: "s1aaaaaaaa" }, { id: "s2bbbbbbbb" }], deleteSheet: sheet, doc: fakeDoc(),
                      api: { deletePlan: async () => plan(), deleteSession: async () => {
                        // The hub's session_gone can come before the delete's answer.
                        gone = h.actions.leaveGoneSession("s1aaaaaaaa", "deleted");
                        return { deleted: ["s1aaaaaaaa"] };
                      } } });
  h.actions.confirmDelete("s1aaaaaaaa");
  await tick();
  sheet.hosts[0].flow.act("this");
  await tick();
  assert.equal(gone, undefined);
  assert.deepEqual(h.drafts, ["clearSelection", ["drop", "s1aaaaaaaa"]]);
  // Once over, a gone session is moved again.
  h.world.selected = "s2bbbbbbbb";
  h.actions.leaveGoneSession("s2bbbbbbbb", "deleted");
  assert.deepEqual(h.drafts.at(-2), ["move", "s2bbbbbbbb", ""]);
});

test("a chain delete counts the open link as deliberate too", async () => {
  const sheet = fakeSheet();
  const h = harness({ list: [{ id: "s1aaaaaaaa" }, { id: "s2bbbbbbbb", continues: "s1aaaaaaaa" }], open: "s2bbbbbbbb", deleteSheet: sheet, doc: fakeDoc(),
                      api: { deletePlan: async () => ({ chained: true, position: 1, size: 2, link: { digest: "d0" }, chain: { links: 2, digest: "c0" } }),
                             deleteChain: async () => {
                               h.actions.leaveGoneSession("s2bbbbbbbb", "deleted");
                               return { deleted: ["s1aaaaaaaa", "s2bbbbbbbb"] };
                             } } });
  h.actions.confirmDelete("s1aaaaaaaa");
  await tick();
  sheet.hosts[0].flow.act("chain");
  await tick();
  assert.ok(!h.drafts.some((d) => d[0] === "move"), JSON.stringify(h.drafts));
  assert.deepEqual(h.drafts.filter((d) => d[0] === "drop"), [["drop", "s1aaaaaaaa"], ["drop", "s2bbbbbbbb"]]);
});
