// The main page booted whole with a viewer stamped on <body> (page_boot.js,
// in its own process): with every capability it makes today's calls and
// draws today's controls; with none it makes no call to an owner route
// (an App::ROUTES row only the owner's role reaches) and draws no owner control. docs/internals/
// web-frontend.md (The viewer) has the table of what gates what.
import test from "node:test";
import assert from "node:assert/strict";
import { execFile, execFileSync } from "node:child_process";
import { promisify } from "node:util";
import { fileURLToPath } from "node:url";

const BOOT = fileURLToPath(new URL("./page_boot.js", import.meta.url));
const SID = "11111111-1111-4111-8111-111111111111";
// The owner's page capabilities before privileges (Web::Privileges): the
// gate sweep below drops one at a time from these.
const ALL = ["sessions", "models", "prompt_history", "push", "context", "working_set", "working_set_items", "participants_admin", "rename", "images",
  "session_controls", "revise", "answer_cards", "render", "block_renderers", "stop_any_turn", "steer_any_turn", "pages", "send"];
// What the owner holds besides (each "any" implies its "own"): together,
// Web::Viewer::CAPABILITIES (spec/web/viewer_spec.rb pins the server's list).
const OWN = ["stop_own_turn", "steer_own_turn", "revise_own_turn", "own_prompt_history"];
// The owner's whole list, the sweep's base.
const OWNER = [...ALL, ...OWN];
// A participant's (Viewer::PARTICIPANT_CAPABILITIES, viewer_spec.rb).
const PARTICIPANT = ["send", "stop_own_turn", "steer_own_turn", "revise_own_turn", "own_prompt_history", "working_set", "images"];
// The composer's placeholder while a turn runs, when a message goes into it (composer_mode.js).
const STEERS = "Running… a message goes in at the next step · Enter to send · Alt+Enter queues";

function boot(viewer) {
  const out = execFileSync(process.execPath, [BOOT, JSON.stringify(viewer)], { encoding: "utf8", timeout: 60_000 });
  const result = JSON.parse(out.trim().split("\n").at(-1));
  assert.deepEqual(result.errors, [], "the page booted without an error");
  return result;
}

test("every capability: today's calls and controls", () => {
  const { requests, streams, controls } = boot({ kind: "owner", can: ALL });
  assert.deepEqual(requests, [
    "GET /api/block_renderers",
    "GET /api/history",
    "GET /api/models",
    "GET /api/pages",
    `GET /api/sessions/${SID}`,
    `GET /api/sessions/${SID}/context`,
    `GET /api/sessions/${SID}/participants`,
    `GET /api/sessions/${SID}/peers`,
    `GET /api/sessions/${SID}/working_set`,
    "POST /api/push/presence",
    "POST /api/render",
  ]);
  assert.deepEqual(streams, ["/api/events", `/api/sessions/${SID}/stream`]);
  assert.deepEqual(controls, {
    newBtn: "shown", scope: "shown", topStrip: "shown", stripStatus: "shown", stripGrip: "shown",
    // No Notification API here: the bell stays hidden; the model list is empty: no picker.
    notifyBtn: "hidden", titleRenameBtn: "shown", modelPick: "hidden", attachBtn: "shown",
    infoMoreBtn: "shown", infoStopBtn: "shown", infoContinueBtn: "shown", infoArchiveBtn: "shown", infoDeleteBtn: "shown",
    stopTurn: "shown", questionCard: "shown", reviseBtn: "shown", settingsChip: "shown",
    // The pages pill: one page answered.
    pagesBtn: "shown",
    // The model's name is a button only with the models list (unit: info_bar_model.test.js).
    modelSwitch: "absent",
    composer: "shown",
    // A bundle's declared text panel (GET …/context's panels) and core's Participants chip.
    panelChip: "shown", participantsChip: "shown",
  });
});

test("a bundle's participant_bar words: on a grant's page from its show, in the rules' place; never on the owner's", () => {
  assert.deepEqual(boot({ kind: "participant", can: PARTICIPANT }).barWords, ["the bundle's own words"]);
  assert.deepEqual(boot({ kind: "owner", can: ALL }).barWords, []);
});

test("the owner's whole list: the participant's own names change no call, stream or control", () => {
  const today = boot({ kind: "owner", can: ALL });
  const owner = boot({ kind: "owner", can: [...ALL, ...OWN] });
  assert.deepEqual(owner.requests, today.requests);
  assert.deepEqual(owner.streams, today.streams);
  assert.deepEqual(owner.controls, today.controls);
});

test("no capability: no owner route is called and no owner control is drawn", () => {
  const { requests, streams, controls } = boot({ kind: "participant", can: [] });
  // The show and its stream are a participant's routes; nothing else goes out.
  assert.deepEqual(requests, [`GET /api/sessions/${SID}`]);
  assert.deepEqual(streams, [`/api/sessions/${SID}/stream`]);
  for (const [name, state] of Object.entries(controls)) assert.notEqual(state, "shown", `${name} is drawn`);
  // Drawn per turn: none made (the stage's Stop turn is its row's, kept hidden with no onCancel).
  for (const name of ["questionCard", "reviseBtn", "settingsChip"]) assert.equal(controls[name], "absent", `${name} exists`);
});

test("a participant: their show and the working set, their stream, the image button; no owner control, and no Stop turn on the owner's running turn", () => {
  const { requests, streams, controls } = boot({ kind: "participant", can: ["send", "stop_own_turn", "steer_own_turn", "working_set", "images"] });
  assert.deepEqual(requests, [`GET /api/sessions/${SID}`, `GET /api/sessions/${SID}/working_set`]);
  assert.deepEqual(streams, [`/api/sessions/${SID}/stream`]);
  assert.equal(controls.attachBtn, "shown");
  assert.equal(controls.composer, "shown");
  for (const [name, state] of Object.entries(controls)) if (!["attachBtn", "composer"].includes(name)) assert.notEqual(state, "shown", `${name} is drawn`);
});

test("a participant with own_prompt_history: ↑ reads their own list for the session, never the owner's /api/history", () => {
  const { requests } = boot({ kind: "participant", can: ["send", "own_prompt_history"] });
  assert.deepEqual(requests, [`GET /api/sessions/${SID}`, `GET /api/sessions/${SID}/prompt_history`]);
  assert.ok(!requests.includes("GET /api/history"));
});

// What each capability gates on this page (docs/internals/web-frontend.md,
// The viewer): without it alone, from the owner's whole list, those calls,
// streams and controls go (+adds+: the calls its "own" fallback makes
// instead; +placeholder+: the composer's then), and the rest of the page stays.
const GATES = {
  sessions: { requests: [], streams: ["/api/events"],
              controls: ["newBtn", "scope", "topStrip", "stripStatus", "stripGrip", "infoContinueBtn"] },
  models: { requests: ["GET /api/models"] },
  prompt_history: { requests: ["GET /api/history"], adds: [`GET /api/sessions/${SID}/prompt_history`] },
  // The bundles' session_bar panels ride the context read: a text panel's chip, and the participants bundle's view
  // panel's chip.
  context: { requests: [`GET /api/sessions/${SID}/context`, `GET /api/sessions/${SID}/peers`], controls: ["panelChip", "participantsChip"] },
  working_set: { requests: [`GET /api/sessions/${SID}/working_set`] },
  participants_admin: { requests: [`GET /api/sessions/${SID}/participants`] },
  render: { requests: ["POST /api/render"] },
  block_renderers: { requests: ["GET /api/block_renderers"] },
  rename: { controls: ["titleRenameBtn"] },
  images: { controls: ["attachBtn"] },
  session_controls: { controls: ["infoMoreBtn", "infoStopBtn", "infoContinueBtn", "infoArchiveBtn", "infoDeleteBtn", "settingsChip"] },
  stop_any_turn: { controls: ["stopTurn"] },
  answer_cards: { controls: ["questionCard"] },
  revise: { controls: ["reviseBtn"] },
  pages: { requests: ["GET /api/pages"], controls: ["pagesBtn"] },
  // The composer (#composer, the delivery line inside it, the image button with it).
  send: { controls: ["composer", "attachBtn"] },
  // The owner's running turn isn't theirs: no "own" steer takes its place.
  steer_any_turn: { placeholder: "Message chi…" },
};
// The page privileges with nothing of their own to see at boot, and why.
const NO_BOOT_READER = {
  working_set_items: "read on a tap only (the ▸ peek, the reader)",
  stop_own_turn: "the owner's stop_any_turn covers it; the participant sweep drops it",
  steer_own_turn: "the owner's steer_any_turn covers it; the participant sweep drops it",
  revise_own_turn: "the owner's revise covers it; the participant sweep drops it",
  own_prompt_history: "the owner's prompt_history covers it; the participant sweep drops it",
  push: "the bell (none without the Notification API); the page's presence goes with sessions too (below)",
};

test("the page's presence goes with the away list or the pushes; without both, none; with both it is one", () => {
  assert.equal(boot({ kind: "owner", can: OWNER }).pages, 1);
  const without = (...names) => boot({ kind: "owner", can: OWNER.filter((n) => !names.includes(n)) }).requests.includes("POST /api/push/presence");
  assert.deepEqual([without("push"), without("sessions"), without("push", "sessions")], [true, true, false]);
});

test("every page privilege has a row: what it gates at boot, or why nothing", () => {
  const rows = [...Object.keys(GATES), ...Object.keys(NO_BOOT_READER)].sort();
  assert.deepEqual(rows, [...OWNER].sort());
  assert.equal(new Set(rows).size, rows.length, "a privilege in both tables");
});

// Each name of +base+ dropped alone: +rows+[name] says what goes (a row
// with nothing listed: nothing changes).
async function sweep(base, rows, extra = {}) {
  const run = promisify(execFile);
  const full = boot({ ...extra, can: base });
  const names = Object.keys(rows);
  const outs = await Promise.all(names.map((name) => run(process.execPath,
    [BOOT, JSON.stringify({ ...extra, can: base.filter((n) => n !== name) })], { encoding: "utf8", timeout: 60_000 })));
  outs.forEach(({ stdout }, i) => {
    const name = names[i];
    const gate = rows[name] || {};
    const got = JSON.parse(stdout.trim().split("\n").at(-1));
    assert.deepEqual(got.errors, [], `${name}: booted without an error`);
    const want = [...full.requests.filter((r) => !(gate.requests || []).includes(r)), ...(gate.adds || [])].sort();
    assert.deepEqual(got.requests, want, `${name}: its calls only`);
    assert.deepEqual(got.streams, full.streams.filter((r) => !(gate.streams || []).includes(r)), `${name}: its streams only`);
    assert.equal(got.placeholder, gate.placeholder ?? full.placeholder, `${name}: the composer's placeholder`);
    for (const [control, state] of Object.entries(full.controls)) {
      const wanted = (gate.controls || []).includes(control) ? (state === "shown" ? "not shown" : state) : state;
      if (wanted === "not shown") assert.notEqual(got.controls[control], "shown", `${name}: ${control} drawn`);
      else assert.equal(got.controls[control], wanted, `${name}: ${control} changed`);
    }
    for (const control of gate.controls || []) assert.equal(full.controls[control], "shown", `${name}: ${control} is drawn with it`);
  });
}

test("each capability gates its own calls and controls, and nothing else", async () => {
  const rows = { ...GATES, ...Object.fromEntries(Object.keys(NO_BOOT_READER).map((name) => [name, {}])) };
  await sweep(OWNER, rows, { kind: "owner" });
});

test("a participant's own names, each dropped alone on their own running turn: its control or call goes", async () => {
  await sweep(PARTICIPANT, {
    send: { controls: ["composer", "attachBtn"] },
    stop_own_turn: { controls: ["stopTurn"] },
    steer_own_turn: { placeholder: "Message chi…" },
    revise_own_turn: { controls: ["reviseBtn"] },
    own_prompt_history: { requests: [`GET /api/sessions/${SID}/prompt_history`] },
    working_set: { requests: [`GET /api/sessions/${SID}/working_set`] },
    images: { controls: ["attachBtn"] },
  }, { kind: "participant", mine: true });
});

test("a participant's own running turn: Stop turn, a message steers it, Revise on their answer; someone else's: none of them", () => {
  const own = boot({ kind: "participant", can: PARTICIPANT, mine: true });
  assert.equal(own.controls.stopTurn, "shown");
  assert.equal(own.controls.reviseBtn, "shown");
  assert.equal(own.placeholder, STEERS);
  const other = boot({ kind: "participant", can: PARTICIPANT });
  assert.notEqual(other.controls.stopTurn, "shown");
  assert.equal(other.placeholder, "Message chi…");
});

// The page decides by privileges and data present, never by the kind's word:
// the same can and stamp with either kind give the same page.
function sameWithEitherKind(viewer) {
  const owner = boot({ ...viewer, kind: "owner" });
  const participant = boot({ ...viewer, kind: "participant" });
  for (const key of ["requests", "streams", "controls", "placeholder"]) assert.deepEqual(participant[key], owner[key], `${key}`);
}

test("the kind flips alone: the owner's page (their whole list, no grant stamp) is the same page", () => {
  sameWithEitherKind({ can: OWNER, pinned: false });
});

test("the kind flips alone: a participant's page (their list, the grant's stamp) is the same page, on their turn or another's", () => {
  sameWithEitherKind({ can: PARTICIPANT, pinned: true });
  sameWithEitherKind({ can: PARTICIPANT, pinned: true, mine: true });
});

test("the kind flips alone on the crossed stamps no principal gets (the owner's list pinned, a participant's unpinned)", () => {
  sameWithEitherKind({ can: OWNER, pinned: true });
  sameWithEitherKind({ can: PARTICIPANT, pinned: false });
});

test("a page hash: the owner with pages reads that page and nothing of a session; without pages, no page call", () => {
  const owner = boot({ kind: "owner", can: ALL, hash: "#/p/usage" });
  assert.ok(owner.requests.includes("GET /api/pages/usage"), owner.requests.join(", "));
  assert.ok(!owner.requests.some((r) => r.startsWith(`GET /api/sessions/${SID}`)), "no session read");
  const without = boot({ kind: "owner", can: ALL.filter((n) => n !== "pages"), hash: "#/p/usage" });
  assert.ok(!without.requests.some((r) => r.includes("/api/pages")), without.requests.join(", "));
});

test("a participant at #/p/x: their session as always, and no page call", () => {
  const { requests } = boot({ kind: "participant", can: ["send"], hash: "#/p/x" });
  assert.deepEqual(requests, [`GET /api/sessions/${SID}`]);
});

test("the Pages list at #/pages: the owner with pages reads the list and the pill shows; without pages, no page call and no pill", () => {
  const owner = boot({ kind: "owner", can: ALL, hash: "#/pages" });
  assert.ok(owner.requests.includes("GET /api/pages"), owner.requests.join(", "));
  assert.equal(owner.controls.pagesBtn, "shown");
  const without = boot({ kind: "owner", can: ALL.filter((n) => n !== "pages"), hash: "#/pages" });
  assert.ok(!without.requests.some((r) => r.includes("/api/pages")), without.requests.join(", "));
  assert.notEqual(without.controls.pagesBtn, "shown");
});

test("All sessions at #/sessions: the owner with pages reads the list of pages; without pages, no page call", () => {
  const owner = boot({ kind: "owner", can: ALL, hash: "#/sessions" });
  assert.ok(owner.requests.includes("GET /api/pages"), owner.requests.join(", "));
  const without = boot({ kind: "owner", can: ALL.filter((n) => n !== "pages"), hash: "#/sessions" });
  assert.ok(!without.requests.some((r) => r.includes("/api/pages")), without.requests.join(", "));
});
