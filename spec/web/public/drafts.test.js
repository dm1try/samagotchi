// The composer's drafts (drafts.js): the one writer of the message box and
// its chips, over a happy-dom textarea and a stand-in mount.
import "./dom_shim.js";
import test from "node:test";
import assert from "node:assert/strict";
import { createDrafts } from "../../../lib/samagotchi/web/public/drafts.js";
import { watchLeaving } from "../../../lib/samagotchi/web/public/page_leaving.js";
import { unanswered } from "../../../lib/samagotchi/web/public/unanswered.js";

const KEY = (id) => `chi_composer_draft:${id}`;
const START = "chi_start_draft";
function wipe() {
  for (let i = localStorage.length - 1; i >= 0; i--) {
    const key = localStorage.key(i);
    if (key === START || /^chi_(composer_draft|draft_id|unanswered):/.test(key)) localStorage.removeItem(key);
  }
}

// +shown+: the key on view. The mount's chips as composer_mount.js keeps them.
// +show+: drafts.show(shown) at once (the page's boot); +keep+: storage left as it is.
function setup({ shown = "s1", text = "", show = true, keep = false, commands = [] } = {}) {
  if (!keep) wipe();
  const promptEl = document.createElement("textarea");
  document.body.append(promptEl);
  const log = [];
  const revoked = [];
  let list = [];
  const view = {
    chips: () => list,
    // The mount's: a chip left out frees its preview unless revoke is false.
    setChips: (next, opts) => {
      log.push(["setChips", next.map((c) => c.name), opts ?? null]);
      if (opts?.revoke !== false) for (const c of list) if (c.src && !next.includes(c)) revoked.push(c.src);
      list = next;
    },
    resetHistory: () => log.push("resetHistory"),
  };
  let key = shown;
  const win = new EventTarget();
  const armed = [];
  const drafts = createDrafts({
    promptEl, view, fit: () => log.push("fit"), shownKey: () => key, revoke: (src) => revoked.push(src), leaving: watchLeaving(win), rearm: (what) => armed.push(what), commands: () => commands,
    reveal: { openForVisit: () => log.push("openForVisit"), focusPrompt: () => log.push("focusPrompt") }, say: (words) => log.push(["say", words]),
  });
  if (show) drafts.show(shown);
  if (text) drafts.setText(shown, text);
  log.length = 0;
  // The person looks at an older prompt (↑): +own+ is what ↓ would bring back.
  let own = null;
  view.leaveHistory = () => { const was = own; own = null; return was; };
  const browse = (prompt) => { own = promptEl.value; drafts.setText(key, prompt); };
  // A switch as select / clearSelection make it: the key, then forgetSession's show.
  const switchTo = (next) => { key = next; drafts.show(next); };
  // The user typing into the box (its input event).
  const type = (value) => { promptEl.value = value; drafts.syncFromView(); };
  // The open session's commands, as its read brings them.
  const read = (list) => { commands = list; drafts.commandsRead(); };
  // The user adding an image (the mount pushes onto its list in place).
  const attach = (name) => { const chip = { name, file: {}, src: `blob:${name}` }; list.push(chip); return chip; };
  return { win, armed, drafts, promptEl, log, view, revoked, switchTo, type, browse, read, attach, chipNames: () => list.map((c) => c.name) };
}

test("setText writes the box and fits it; reveal, focus and the caret at the end on demand", () => {
  const { drafts, promptEl, log } = setup();
  drafts.setText("s1", "hello");
  assert.equal(promptEl.value, "hello");
  assert.deepEqual(log, ["fit"]);
  log.length = 0;
  drafts.setText("s1", "line one\nline two", { reveal: true, focus: true, caretEnd: true });
  assert.deepEqual(log, ["openForVisit", "fit", "focusPrompt"]);
  assert.equal(promptEl.selectionStart, "line one\nline two".length);
  assert.equal(promptEl.selectionEnd, "line one\nline two".length);
});

test("text and has read the box and the chips; clear empties the text only, the chips stay", () => {
  const { drafts, promptEl, type } = setup({ text: "draft" });
  assert.equal(drafts.text("s1"), "draft");
  assert.equal(drafts.has("s1"), true);
  drafts.putChips("s1", [{ name: "a.png" }]);
  drafts.clear("s1");
  assert.equal(promptEl.value, "");
  assert.deepEqual(drafts.chips("s1").map((c) => c.name), ["a.png"]);
  assert.equal(drafts.has("s1"), true, "a chip alone is a draft");
  drafts.putChips("s1", []);
  assert.equal(drafts.has("s1"), false);
  type("   ");
  assert.equal(drafts.has("s1"), false, "white space alone is no draft");
  assert.equal(promptEl.value, "   ");
});

test("putChips hands the list to the mount", () => {
  const { drafts, log } = setup();
  drafts.putChips("s1", [{ name: "a.png" }, { name: "b.png" }]);
  assert.deepEqual(log, [["setChips", ["a.png", "b.png"], null]]);
});


// ── One draft per session window ─────────────────────────────────────────

test("(a) a draft typed in A is not on B: the box and the chips swap with the window, and come back", () => {
  const { drafts, promptEl, switchTo, type, attach, chipNames, log } = setup({ shown: "A" });
  type("alpha draft");
  attach("a.png");
  switchTo("B");
  assert.equal(promptEl.value, "");
  assert.deepEqual(chipNames(), []);
  assert.ok(log.includes("resetHistory"), "↑/↓ browsing ends with the swap");
  type("beta");
  switchTo("A");
  assert.equal(promptEl.value, "alpha draft");
  assert.deepEqual(chipNames(), ["a.png"]);
  assert.equal(drafts.text("B"), "beta");
});

test("a pick on B goes into B's draft (withDraft of B's text); A's stays as typed", () => {
  const { drafts, promptEl, switchTo, type } = setup({ shown: "A" });
  type("alpha draft");
  switchTo("B");
  type("beta");
  drafts.setText("B", `${drafts.text("B")}\n1: fix now`, { reveal: true, focus: true, caretEnd: true });
  assert.equal(promptEl.value, "beta\n1: fix now");
  assert.equal(drafts.text("A"), "alpha draft");
});

test("a swap frees no preview: A's chips keep their blob URLs; a draft's × and send free them", () => {
  const { drafts, switchTo, attach, revoked, log } = setup({ shown: "A" });
  const a = attach("a.png");
  attach("b.png");
  switchTo("B");
  switchTo("A");
  assert.deepEqual(revoked, []);
  assert.ok(log.some((c) => c[0] === "setChips" && c[2]?.revoke === false));
  drafts.putChips("A", [a]);
  assert.deepEqual(revoked, ["blob:b.png"]);
});

test("a write for a window not on view goes into its draft, never the box", () => {
  const { drafts, promptEl, switchTo, type } = setup({ shown: "A" });
  type("for A");
  switchTo("B");
  type("for B");
  drafts.setText("A", "A again", { reveal: true, focus: true });
  drafts.putChips("A", [{ name: "r.png" }]);
  assert.equal(promptEl.value, "for B");
  assert.equal(drafts.text("A"), "A again");
  assert.deepEqual(drafts.chips("A").map((c) => c.name), ["r.png"]);
  assert.equal(drafts.has("A"), true);
  drafts.clear("A");
  assert.equal(drafts.text("A"), "");
  assert.equal(promptEl.value, "for B");
});

test("move into an empty draft: the text and chips as they are; from emptied, its saved copy gone", () => {
  const { drafts, promptEl, switchTo, type, attach, chipNames, revoked } = setup({ shown: "" });
  type("start text");
  attach("s.png");
  assert.equal(localStorage.getItem(START), "start text");
  drafts.move("", "n1");
  assert.equal(promptEl.value, "");
  assert.deepEqual(chipNames(), []);
  assert.ok(localStorage.getItem(START) === null);
  assert.equal(localStorage.getItem(KEY("n1")), "start text");
  switchTo("n1");
  assert.equal(promptEl.value, "start text");
  assert.deepEqual(chipNames(), ["s.png"]);
  assert.deepEqual(revoked, [], "the moved chips keep their previews");
});

test("move into a draft with text: the moved text goes under it, the chips after its own", () => {
  const { drafts, promptEl, switchTo, type, attach, chipNames } = setup({ shown: "A" });
  type("from A");
  attach("a.png");
  switchTo("B");
  type("in B\n");
  attach("b.png");
  drafts.move("A", "B");
  assert.equal(promptEl.value, "in B\n\nfrom A", "the caret's empty line stays its own");
  assert.deepEqual(chipNames(), ["b.png", "a.png"]);
  assert.equal(drafts.text("A"), "");
  assert.ok(localStorage.getItem(KEY("A")) === null);
  assert.equal(localStorage.getItem(KEY("B")), "in B\n\nfrom A");
  drafts.move("A", "B");
  assert.equal(promptEl.value, "in B\n\nfrom A", "an empty draft moves nothing");
});

test("saved in this browser: a session's text under chi_composer_draft:<id>, read back by a fresh page; chips never", () => {
  const first = setup({ shown: "A" });
  first.type("kept over a reload");
  first.attach("lost.png");
  assert.equal(localStorage.getItem(KEY("A")), "kept over a reload");
  const again = setup({ shown: "A", keep: true });
  assert.equal(again.promptEl.value, "kept over a reload");
  assert.deepEqual(again.chipNames(), []);
  assert.equal(again.drafts.text("A"), "kept over a reload");
});

test("an emptied draft removes its key, never stores an empty string; the start page's own key", () => {
  const { switchTo, type } = setup({ shown: "A" });
  type("x");
  type("  ");
  assert.ok(localStorage.getItem(KEY("A")) === null);
  switchTo("");
  type("start");
  assert.equal(localStorage.getItem(START), "start");
  assert.ok(localStorage.getItem(KEY("")) === null);
  const again = setup({ shown: "", keep: true });
  assert.equal(again.promptEl.value, "start");
});

test("show of the window on view changes nothing; show paints over a value the browser restored", () => {
  const { drafts, promptEl, type, log } = setup({ shown: "A" });
  type("mine");
  drafts.show("A");
  assert.deepEqual(log, []);
  assert.equal(promptEl.value, "mine");
  wipe();
  localStorage.setItem(KEY("B"), "B's");
  const fresh = setup({ shown: "B", show: false, keep: true });
  fresh.promptEl.value = "form-restored text";
  fresh.drafts.show("B");
  assert.equal(fresh.promptEl.value, "B's");
});

test("drop forgets a draft, here and saved, and frees its previews; the draft on view empties and a swap doesn't save it again", () => {
  const { drafts, promptEl, switchTo, type, attach, revoked } = setup({ shown: "A" });
  type("doomed");
  attach("d.png");
  drafts.drop("A");
  assert.equal(promptEl.value, "");
  assert.deepEqual(revoked, ["blob:d.png"]);
  switchTo("");
  assert.ok(localStorage.getItem(KEY("A")) === null);
  assert.equal(drafts.text("A"), "");
});

test("a line in flight: the saved copy leaves it out, text typed since stays; settled, the draft is saved as it is", () => {
  const { drafts, type } = setup({ shown: "A" });
  type("send me");
  drafts.sending("A", "send me");
  assert.ok(localStorage.getItem(KEY("A")) === null, "a reload right after Send brings back nothing");
  type("send me\nand more");
  assert.equal(localStorage.getItem(KEY("A")), "send me\nand more");
  type("send me");
  drafts.settle("A", "another line");
  assert.ok(localStorage.getItem(KEY("A")) === null, "another send's settle leaves it");
  drafts.settle("A", "send me");
  assert.equal(localStorage.getItem(KEY("A")), "send me", "a failed send: the line is the draft again");
});

const CUT = new TypeError("Failed to fetch");

const PAGE_ENDS = [["beforeunload", "cut", "pagehide"], ["beforeunload", "pagehide", "cut"], ["pagehide", "cut"]];

test("a send cut by the page's end, in either browser's order: written down with its id, out of the saved copy", () => {
  for (const order of PAGE_ENDS) {
    const { drafts, type, win } = setup({ shown: "A" });
    type("send me");
    const id = drafts.sending("A", "send me");
    for (const step of order) {
      if (step === "cut") { drafts.settle("A", "send me", CUT); drafts.settle("A", "send me", CUT); } else win.dispatchEvent(new Event(step));
    }
    assert.ok(localStorage.getItem(KEY("A")) === null, `${order}: the next load's box is empty`);
    assert.deepEqual(unanswered().map((e) => [e.id, e.session, e.kind, e.send, e.line]), [[id, "A", "turn", "send me", "send me"]]);

    win.dispatchEvent(new Event("pageshow"));
    type("send me!");
    assert.equal(localStorage.getItem(KEY("A")), "send me!");
    assert.deepEqual(unanswered(), [], "edited on a page that stayed: the person has it");
  }
});

test("a send that failed on a page that stays is the saved draft at once, its id beside it: a reload's Enter is the same send", () => {
  const { drafts, type } = setup({ shown: "A" });
  type("send me");
  const id = drafts.sending("A", "send me");
  assert.equal(unanswered().length, 1);
  drafts.settle("A", "send me", CUT);
  assert.deepEqual([localStorage.getItem(KEY("A")), unanswered()], ["send me", []]);
  const next = setup({ shown: "A", keep: true });
  assert.equal(next.drafts.sending("A", "send me"), id);
  next.drafts.settle("A", "send me");
  assert.notEqual(next.drafts.sending("A", "send me"), id, "answered: the same words are a new line");
});

test("the id goes with an edit, a move and another text to send; a refusal as another line's gives a new one", () => {
  const refusal = Object.assign(new Error("no"), { status: 409 });
  const failedOnce = (error = refusal) => {
    const h = setup({ shown: "A" });
    h.type("line");
    const id = h.drafts.sending("A", "line");
    h.drafts.settle("A", "line", error);
    return { ...h, id };
  };
  const same = failedOnce();
  assert.equal(same.drafts.sending("A", "line"), same.id);
  const edited = failedOnce();
  edited.type("line 2");
  edited.type("line");
  assert.notEqual(edited.drafts.sending("A", "line"), edited.id);
  const moved = failedOnce();
  moved.drafts.move("A", "B");
  assert.notEqual(moved.drafts.sending("B", "line"), moved.id);
  const command = failedOnce();
  assert.notEqual(command.drafts.sending("A", "line", { send: "other" }), command.id);
  const conflict = failedOnce(Object.assign(new Error("no"), { status: 409, code: "enqueued_id_conflict" }));
  assert.notEqual(conflict.drafts.sending("A", "line"), conflict.id);
});

test("edited while it is on its way: its answer or a cut still finds it; the box keeps what was typed", () => {
  const { drafts, type, win } = setup({ shown: "A" });
  type("one");
  drafts.sending("A", "one");
  type("one two");
  assert.equal(unanswered().length, 1);
  win.dispatchEvent(new Event("pagehide"));
  drafts.settle("A", "one", CUT);
  assert.deepEqual([unanswered().length, localStorage.getItem(KEY("A"))], [1, "one two"]);
});

test("a private command's line is never written down, nor saved while it is on its way", (t) => {
  document.body.dataset.privateCommands = "/callback";
  t.after(() => { delete document.body.dataset.privateCommands; });
  const { drafts, type } = setup({ shown: "A", commands: [{ name: "/secret", private: true }] });
  for (const line of ["/callback http://x?code=1", "/secret word", "/queue /secret word"]) {
    type(line);
    drafts.sending("A", line);
    assert.deepEqual([unanswered(), localStorage.getItem(KEY("A"))], [[], null], line);
    drafts.settle("A", line);
  }
});

test("a private command's line leaves no saved id: refused, saved again, sent by a button, or its session's commands not read yet", (t) => {
  document.body.dataset.privateCommands = "/callback";
  t.after(() => { delete document.body.dataset.privateCommands; });
  const known = [{ name: "/secret", private: true }];
  const refused = Object.assign(new Error("no"), { status: 400 });
  const leaks = () => Object.entries({ ...localStorage }).filter(([key, value]) => key !== KEY("A") && value.includes("TOP")).map(([key]) => key);
  for (const [line, send, commands] of [["/callback TOP", "/callback TOP", known], ["/secret TOP", "/secret TOP", known],
    ["TOP", "/secret TOP", known], ["/secret TOP", "/secret TOP", []], ["/secret TOP", "/secret TOP", null]]) {
    localStorage.clear();
    const { drafts, type } = setup({ shown: "A", commands });
    type(line);
    const id = drafts.sending("A", line, { kind: "command", send });
    assert.deepEqual(leaks(), [], `${send}: on its way`);
    drafts.settle("A", line, refused);
    assert.deepEqual(leaks(), [], `${send}: refused`);
    drafts.syncFromView();
    assert.deepEqual(leaks(), [], `${send}: saved again`);
    assert.equal(drafts.sending("A", line, { kind: "command", send }), id, "on this page Enter is still the same send");
  }
});

test("a line the browser can't write down stays in the saved copy", (t) => {
  const { drafts, type } = setup({ shown: "A" });
  type("big");
  const store = globalThis.localStorage;
  t.after(() => { globalThis.localStorage = store; });
  globalThis.localStorage = new Proxy(store, { get: (target, name) => (name === "setItem"
    ? (key, value) => { if (key.startsWith("chi_unanswered:")) throw new Error("quota"); target.setItem(key, value); }
    : typeof target[name] === "function" ? target[name].bind(target) : target[name]) });
  drafts.sending("A", "big");
  assert.equal(localStorage.getItem(KEY("A")), "big");
});

test("giveBack: into an empty draft with its id and what was armed; under a typed text as a new line", () => {
  const verify = { turn_id: "t1", quote: "q" };
  const revise = { turn_id: "t2", label: "L" };
  const h = setup({ shown: "A" });
  h.type("check");
  h.drafts.sending("A", "check", { request: { verify }, revise: null });
  h.win.dispatchEvent(new Event("pagehide"));
  h.drafts.settle("A", "check", CUT);
  const [entry] = unanswered();
  const next = setup({ shown: "A", keep: true });
  next.drafts.giveBack("A", entry);
  assert.deepEqual([next.promptEl.value, next.armed, unanswered()], ["check", [{ verify, revise: null }], []]);
  assert.equal(next.drafts.sending("A", "check", { request: { verify } }), entry.id);
  next.drafts.settle("A", "check", CUT);
  // A reload: armed again as its draft shows, once.
  const third = setup({ shown: "B", keep: true });
  assert.deepEqual(third.armed, []);
  third.switchTo("A");
  third.switchTo("B");
  third.switchTo("A");
  assert.deepEqual(third.armed, [{ verify, revise: null }]);

  const typed = setup({ shown: "A", text: "mine" });
  typed.drafts.giveBack("A", { ...entry, request: { revises: { turn_id: "t2" }, revise } });
  assert.deepEqual([typed.promptEl.value, typed.armed], ["mine\ncheck", []]);
  const renewed = setup({ shown: "A" });
  renewed.drafts.giveBack("A", entry, [], { renew: true });
  assert.notEqual(renewed.drafts.sending("A", "check", { request: { verify } }), entry.id);
  const gone = setup({ shown: "" });
  gone.drafts.giveBack("", entry);
  assert.deepEqual([gone.promptEl.value, gone.armed], ["check", []]);
});

test("waiting: while a line is on its way, also another tab's; not once it failed, nor a cut one after a minute", (t) => {
  const { drafts, type, win } = setup({ shown: "A" });
  assert.equal(drafts.waiting("A"), false);
  type("x");
  drafts.sending("A", "x");
  assert.deepEqual([drafts.waiting("A"), drafts.waiting("B")], [true, false]);
  const two = setup({ shown: "B", keep: true });
  assert.equal(two.drafts.waiting("A"), true);
  drafts.settle("A", "x", CUT);
  assert.equal(drafts.waiting("A"), false);
  drafts.sending("A", "x");
  win.dispatchEvent(new Event("pagehide"));
  drafts.settle("A", "x", CUT);
  assert.equal(drafts.waiting("A"), true);
  const now = Date.now();
  t.mock.method(Date, "now", () => now + 61_000);
  assert.equal(drafts.waiting("A"), false);
});

test("follow leaves a line on its way in the session it was sent to", () => {
  const { drafts, type, switchTo } = setup({ shown: "A" });
  type("x");
  drafts.sending("A", "x");
  switchTo("B");
  drafts.follow("A", "A2");
  assert.deepEqual([drafts.text("A"), drafts.text("A2")], ["x", ""]);
  drafts.settle("A", "x", CUT);
  drafts.follow("A", "A2");
  assert.equal(drafts.text("A2"), "x");
});

test("putBack: into an empty draft only: on view it opens and takes the focus, else it is stored", () => {
  const { drafts, promptEl, switchTo, type, log } = setup({ shown: "A" });
  assert.equal(drafts.putBack("A", "back"), "shown");
  assert.equal(promptEl.value, "back");
  assert.ok(log.includes("openForVisit") && log.includes("focusPrompt"));
  assert.equal(drafts.putBack("A", "again"), false);
  switchTo("B");
  type("mine");
  assert.equal(drafts.putBack("A", "x"), false);
  drafts.clear("A");
  assert.equal(drafts.putBack("A", "into A"), "stored");
  assert.equal(drafts.text("A"), "into A");
  assert.equal(promptEl.value, "mine");
});

// ── Continue → hands the draft to the next link (Phase B) ────────────────

test("handOver: a draft with text moves to the next link (the previous one's saved copy gone), the link's saved", () => {
  const { drafts, switchTo, type, attach } = setup({ shown: "A" });
  type("plan X");
  attach("x.png");
  switchTo("B");
  drafts.handOver("A", "A2", "Continue where we left off.");
  assert.equal(drafts.text("A2"), "plan X");
  assert.deepEqual(drafts.chips("A2").map((c) => c.name), ["x.png"]);
  assert.equal(drafts.text("A"), "");
  assert.ok(localStorage.getItem(KEY("A")) === null);
  assert.equal(localStorage.getItem(KEY("A2")), "plan X");
});

test("handOver and follow: a /continue line in the draft moves as its task alone, or not at all when it has none", () => {
  const { drafts, type, attach } = setup({ shown: "A" });
  type("/continue fix it\n  and the test");
  attach("a.png");
  drafts.handOver("A", "A2", null);
  assert.equal(drafts.text("A2"), "fix it\n  and the test");
  assert.deepEqual(drafts.chips("A2").map((c) => c.name), ["a.png"]);

  const bare = setup({ shown: "C" });
  bare.type("/continue");
  bare.drafts.handOver("C", "C2", "Continue where we left off.");
  assert.deepEqual([bare.drafts.text("C"), bare.drafts.text("C2")], ["", "Continue where we left off."]);

  // Another tab, whose own copy is the line this one sent.
  const one = setup({ shown: "D" });
  one.type("/continue fix it");
  const two = setup({ shown: "B", keep: true });
  two.drafts.follow("D", "D2");
  assert.equal(two.drafts.text("D2"), "fix it");
});

test("handOver: an empty draft leaves the next link the opener; a chips-only draft moves, no opener", () => {
  const { drafts, switchTo, attach } = setup({ shown: "A" });
  drafts.handOver("A", "A2", "Continue where we left off.");
  assert.equal(drafts.text("A2"), "Continue where we left off.");
  switchTo("C");
  attach("c.png");
  drafts.handOver("C", "C2", "Continue where we left off.");
  assert.equal(drafts.text("C2"), "");
  assert.deepEqual(drafts.chips("C2").map((c) => c.name), ["c.png"]);
});

test("handOver: a link with a draft of its own keeps it (continued already); no opener over it", () => {
  const { drafts, switchTo, type } = setup({ shown: "N" });
  type("the next link's own");
  switchTo("A");
  type("A's");
  drafts.handOver("A", "N", null);
  assert.equal(drafts.text("N"), "the next link's own");
  assert.equal(drafts.text("A"), "A's");
  drafts.clear("N");
  drafts.handOver("A", "N", null);
  assert.equal(drafts.text("N"), "A's");
});

// ── Two tabs on one browser's storage: a switch writes nothing it didn't change ─

test("two tabs: a tab that only switches away from the start page leaves the other tab's start draft saved", () => {
  const one = setup({ shown: "" });
  const two = setup({ shown: "", keep: true });
  two.type("idea");
  assert.equal(localStorage.getItem(START), "idea");
  one.switchTo("A");
  assert.equal(localStorage.getItem(START), "idea", "a pure switch writes no storage");
  const reloaded = setup({ shown: "", keep: true });
  assert.equal(reloaded.promptEl.value, "idea");
});

test("two tabs: a tab that only switches away from A doesn't put back A's older text", () => {
  wipe();
  localStorage.setItem(KEY("A"), "old");
  const one = setup({ shown: "A", keep: true });
  const two = setup({ shown: "A", keep: true });
  assert.equal(one.promptEl.value, "old");
  two.type("old and more");
  one.switchTo("B");
  assert.equal(localStorage.getItem(KEY("A")), "old and more");
  // What this tab did type is still saved at the switch.
  one.switchTo("A");
  one.promptEl.value = "typed without an input event";
  one.switchTo("B");
  assert.equal(localStorage.getItem(KEY("A")), "typed without an input event");
});

// ── A continue made elsewhere (draft_follow.js): drafts.follow, and two tabs ─

test("follow: a background tab moves the text storage holds now, not the copy it read when it last saw the session", () => {
  const one = setup({ shown: "A" });
  one.type("old");
  const two = setup({ shown: "B", keep: true });
  assert.ok(two.drafts.has("A"), "tab two read A once: \"old\"");
  one.type("new");
  two.drafts.follow("A", "A2");
  assert.equal(two.drafts.text("A2"), "new");
  assert.equal(localStorage.getItem(KEY("A2")), "new");
  assert.ok(localStorage.getItem(KEY("A")) === null);
});

test("follow: nothing stored any more (another tab moved it): nothing moves; a text stored since by another tab is the one", () => {
  const one = setup({ shown: "A" });
  one.type("plan");
  const two = setup({ shown: "B", keep: true });
  assert.ok(two.drafts.has("A"));
  localStorage.removeItem(KEY("A"));
  two.drafts.follow("A", "A2");
  assert.equal(two.drafts.text("A2"), "");
  assert.ok(localStorage.getItem(KEY("A2")) === null);
  // This tab saved C, another tab wrote it since: the stored text moves.
  two.drafts.setText("C", "mine");
  localStorage.setItem(KEY("C"), "someone else's");
  two.drafts.follow("C", "C2");
  assert.equal(two.drafts.text("C2"), "someone else's");
});

test("handOver: another tab's follow moved the text first: this tab's own Continue → still brings its images, A empties", () => {
  const one = setup({ shown: "A" });
  one.type("plan X");
  one.attach("x.png");
  // Another tab's follow, first: the stored text to A2, A's saved copy gone.
  localStorage.setItem(KEY("A2"), "plan X");
  localStorage.removeItem(KEY("A"));
  one.drafts.handOver("A", "A2", "Continue where we left off.");
  assert.equal(one.drafts.text("A2"), "plan X");
  assert.deepEqual(one.drafts.chips("A2").map((c) => c.name), ["x.png"]);
  assert.equal(one.drafts.text("A"), "");
  assert.deepEqual(one.chipNames(), []);
  assert.deepEqual(one.revoked, [], "moved, not freed");
  // A next link with a draft of its own still keeps it, A's too.
  one.type("other");
  one.attach("y.png");
  one.drafts.handOver("A", "A2", null);
  assert.equal(one.drafts.text("A"), "other");
  assert.deepEqual(one.chipNames(), ["y.png"]);
});

// ── A failed line is never lost ───────────────────────────────────────────

const DOWN = Object.assign(new Error("down"), { status: 502 });

test("a failed line whose box holds other text goes under it, as a new line for chi; the caret stays", () => {
  const { drafts, type, promptEl } = setup({ shown: "A" });
  type("one");
  const id = drafts.sending("A", "one");
  type("two words");
  promptEl.setSelectionRange(3, 5);
  assert.equal(drafts.settle("A", "one", DOWN), "under");
  assert.deepEqual([promptEl.value, promptEl.selectionStart, promptEl.selectionEnd], ["two words\none", 3, 5]);
  assert.deepEqual([localStorage.getItem(KEY("A")), unanswered()], ["two words\none", []]);
  assert.equal(drafts.settle("A", "one", DOWN), "gone", "the finally's second call");
  assert.equal(promptEl.value, "two words\none");
  assert.notEqual(drafts.sending("A", "two words\none"), id);
});

test("held already: the text begins with the line, or has it on lines of its own; elsewhere in a sentence it goes back", () => {
  const box = (line, now) => {
    const { drafts, type, promptEl } = setup({ shown: "A" });
    type(line);
    drafts.sending("A", line);
    type(now);
    return [drafts.settle("A", line, DOWN), promptEl.value];
  };
  assert.deepEqual(box("fix it", "fix it please"), ["held", "fix it please"]);
  assert.deepEqual(box("fix it", "first this\n  fix it\nthen that"), ["held", "first this\n  fix it\nthen that"]);
  assert.deepEqual(box("yes", "next: say yes to the other one"), ["under", "next: say yes to the other one\nyes"]);
  assert.deepEqual(box("ok", "look at this"), ["under", "look at this\nok"]);
  assert.deepEqual(box("да", "дай"), ["under", "дай\nда"]);
  assert.deepEqual(box("one", "one"), ["alone", "one"]);
});

test("a failed line back in an empty box: the same send, armed again; one not on view as its draft shows", () => {
  const verify = { turn_id: "t1", quote: "q" };
  const what = { request: { verify } };
  const h = setup({ shown: "A" });
  h.type("check");
  const id = h.drafts.sending("A", "check", what);
  h.type("");
  assert.equal(h.drafts.settle("A", "check", DOWN), "alone");
  assert.deepEqual([h.promptEl.value, h.armed], ["check", [{ verify, revise: null }]]);
  assert.equal(h.drafts.sending("A", "check", what), id);
  h.type("");
  h.switchTo("B");
  h.armed.length = 0;
  assert.equal(h.drafts.settle("A", "check", DOWN), "alone");
  assert.deepEqual([h.promptEl.value, h.armed], ["", []]);
  h.switchTo("A");
  assert.deepEqual([h.promptEl.value, h.armed], ["check", [{ verify, revise: null }]]);
  assert.equal(h.drafts.sending("A", "check", what), id);
});

test("images alone that failed bring no placeholder text", () => {
  const { drafts, type, promptEl } = setup({ shown: "A" });
  drafts.sending("A", "[Image #1]", { typed: false });
  assert.equal(drafts.settle("A", "[Image #1]", DOWN), "alone");
  drafts.sending("A", "[Image #1]", { typed: false });
  type("since");
  assert.equal(drafts.settle("A", "[Image #1]", DOWN), "held");
  assert.equal(promptEl.value, "since");
});

test("a failed line waits while the box is another line on its way: that one's ack still empties the box, and a reload has both", () => {
  const start = () => {
    const h = setup({ shown: "A" });
    h.type("first");
    h.drafts.sending("A", "first");
    h.type("second");
    h.drafts.sending("A", "second");
    assert.equal(h.drafts.settle("A", "first", DOWN), "later");
    assert.equal(h.promptEl.value, "second");
    assert.deepEqual([unanswered().map((e) => e.line).sort(), h.drafts.waiting("A")], [["first", "second"], true]);
    return h;
  };
  const answered = start();
  answered.drafts.clear("A");
  answered.drafts.settle("A", "second");
  assert.deepEqual([answered.promptEl.value, unanswered()], ["first", []]);
  const both = start();
  assert.equal(both.drafts.settle("A", "second", DOWN), "held");
  assert.deepEqual([both.promptEl.value, unanswered()], ["second\nfirst", []]);
  // Typed and sent again meanwhile: that send, which nothing brings back.
  const again = start();
  const first = unanswered().find((e) => e.line === "first").id;
  again.type("first");
  assert.equal(again.drafts.sending("A", "first"), first);
  again.drafts.clear("A");
  again.drafts.settle("A", "first");
  again.drafts.settle("A", "second");
  assert.deepEqual([again.promptEl.value, unanswered(), again.drafts.waiting("A")], ["", [], false]);
});

test("the lines of a session whose draft moved end up in that draft, once, also when they fail without its 404", () => {
  const { drafts, type, switchTo, promptEl } = setup({ shown: "A" });
  for (const line of ["first", "second", "third"]) {
    type(line);
    drafts.sending("A", line);
  }
  type("typed since");
  drafts.settle("A", "first", DOWN);
  type("third");
  assert.equal(drafts.settle("A", "second", DOWN), "later");
  drafts.move("A", "");
  switchTo("");
  assert.equal(promptEl.value, "third\nsecond");
  assert.equal(drafts.settle("A", "third", DOWN), "carried");
  assert.deepEqual([promptEl.value, drafts.has("A"), unanswered()], ["third\nsecond", false, []]);
});

test("an older prompt on view (↑) isn't the draft: a failed line, a given back one, a move and a switch keep the person's own", () => {
  const h = setup({ shown: "A" });
  h.type("line");
  h.drafts.sending("A", "line");
  h.type("a long draft");
  h.browse("old prompt");
  assert.equal(h.drafts.settle("A", "line", DOWN), "under");
  assert.equal(h.promptEl.value, "a long draft\nline");
  h.browse("old prompt");
  h.drafts.giveBack("A", { id: "x", session: "A", send: "cut", line: "cut" });
  assert.equal(h.promptEl.value, "a long draft\nline\ncut");
  h.browse("old prompt");
  h.drafts.move("A", "B");
  assert.equal(h.drafts.text("B"), "a long draft\nline\ncut");
  h.type("mine");
  h.browse("old prompt");
  h.switchTo("B");
  assert.deepEqual([h.drafts.text("A"), localStorage.getItem(KEY("A"))], ["mine", "mine"]);
  h.type("");
  h.browse("picked prompt");
  h.drafts.move("B", "C");
  assert.equal(h.drafts.text("C"), "picked prompt", "with no text of their own, what they picked is it");
});

test("a line that moved with its draft doesn't come back where it was; one typed over goes along once", () => {
  const gone = Object.assign(new Error("no"), { status: 404, code: "not_found" });
  const { drafts, type } = setup({ shown: "A" });
  type("line");
  drafts.sending("A", "line");
  drafts.move("A", "");
  assert.equal(drafts.settle("A", "line", gone), "carried");
  drafts.move("A", "");
  assert.deepEqual([drafts.text("A"), drafts.text("")], ["", "line"]);
  const over = setup({ shown: "A" });
  over.type("line");
  over.drafts.sending("A", "line");
  over.type("other");
  over.drafts.move("A", "");
  assert.equal(over.drafts.settle("A", "line", gone), "carried");
  over.drafts.move("A", "");
  assert.deepEqual([over.drafts.text("A"), over.drafts.text("")], ["", "other\nline"]);
});

test("a dropped draft stays dropped: a late failure writes nothing", () => {
  const { drafts, type } = setup({ shown: "A" });
  type("line");
  drafts.sending("A", "line");
  drafts.drop("A");
  assert.equal(drafts.settle("A", "line", DOWN), "gone");
  assert.deepEqual([localStorage.getItem(KEY("A")), unanswered(), drafts.has("A")], [null, [], false]);
});

test("a line another tab dealt with isn't put back", () => {
  const { drafts, type, promptEl } = setup({ shown: "A" });
  type("line");
  const id = drafts.sending("A", "line");
  type("since");
  localStorage.removeItem(`chi_unanswered:${id}`);
  assert.equal(drafts.settle("A", "line", DOWN), "taken");
  assert.equal(promptEl.value, "since");
});

test("a private line that failed: back into an empty box, never under other text", () => {
  const { drafts, type, promptEl } = setup({ shown: "A", commands: [{ name: "/secret", private: true }] });
  type("/secret word");
  drafts.sending("A", "/secret word");
  type("");
  assert.equal(drafts.settle("A", "/secret word", DOWN), "alone");
  assert.equal(promptEl.value, "/secret word");
  drafts.sending("A", "/secret word");
  type("since");
  assert.equal(drafts.settle("A", "/secret word", DOWN), "lost");
  assert.equal(promptEl.value, "since");
});

test("a /line sent before its session's commands were read: private until they are, then by their names", () => {
  const under = (line, list) => {
    const h = setup({ shown: "A" });
    h.type(line);
    h.drafts.sending("A", line);
    h.type("since");
    h.read(list);
    return h.drafts.settle("A", line, DOWN);
  };
  const names = [{ name: "/model" }, { name: "/secret", private: true }];
  assert.deepEqual([under("/model x", []), under("/model x", names), under("/secret x", names)], ["lost", "under", "lost"]);
});

test("an answer that it didn't get through, and an upload that failed, bring the line back too", () => {
  const { drafts, type, promptEl } = setup({ shown: "A" });
  type("line");
  const id = drafts.sending("A", "line");
  type("");
  assert.equal(drafts.settle("A", "line", null, { back: true }), "alone");
  assert.equal(promptEl.value, "line");
  assert.notEqual(drafts.sending("A", "line"), id, "a new send");
  drafts.settle("A", "line");
  drafts.uploading("A", "line");
  type("since");
  assert.deepEqual([drafts.settle("A", "line", new Error("too large")), promptEl.value], ["under", "since\nline"]);
});

// ── A private command's text is never saved ───────────────────────────────

const SECRET = [{ name: "/secret", private: true }, { name: "/plain" }];
const saved = (word) => Object.entries({ ...localStorage }).filter(([, value]) => value.includes(word)).map(([key]) => key);

test("a private command's text is in the box only: typed, switched away, moved, handed over; an ordinary one is saved", (t) => {
  document.body.dataset.privateCommands = "/callback";
  t.after(() => { delete document.body.dataset.privateCommands; });
  const { drafts, type, switchTo, promptEl } = setup({ shown: "", commands: SECRET });
  for (const line of ["/callback TOP", "/secret TOP", "/queue /secret TOP"]) {
    type(line);
    assert.deepEqual(saved("TOP"), [], line);
  }
  switchTo("A");
  assert.deepEqual([promptEl.value, saved("TOP")], ["", []]);
  switchTo("");
  assert.equal(promptEl.value, "/queue /secret TOP", "a switch keeps it");
  drafts.move("", "A");
  assert.equal(drafts.text("A"), "/queue /secret TOP");
  switchTo("B");
  drafts.follow("A", "A2");
  assert.deepEqual([drafts.text("A2"), saved("TOP")], ["/queue /secret TOP", []]);
  type("/plain TOP");
  assert.deepEqual(saved("TOP"), [KEY("B")]);
});

test("a private command's text never moves under another's: it is dropped, with a notice; its images go along", () => {
  const { drafts, type, attach, switchTo, log, chipNames } = setup({ shown: "A", commands: SECRET });
  type("/secret TOP");
  attach("a.png");
  switchTo("B");
  type("mine");
  log.length = 0;
  assert.equal(drafts.move("A", "B"), "lost");
  assert.deepEqual([drafts.text("A"), drafts.text("B"), chipNames(), saved("TOP")], ["", "mine", ["a.png"], []]);
  assert.match(log.find(([name]) => name === "say")[1], /isn't kept/);
});

test("a name read later: the saved copy goes, the box keeps the text; the name holds in a session without it", () => {
  const h = setup({ shown: "A" });
  h.type("/secret TOP");
  h.switchTo("B");
  h.type("/plain TOP");
  assert.deepEqual(saved("TOP").sort(), [KEY("A"), KEY("B")]);
  h.read(SECRET);
  assert.deepEqual(saved("TOP"), [KEY("B")]);
  h.read([]);
  h.switchTo("A");
  assert.equal(h.promptEl.value, "/secret TOP");
  h.type("/secret TOP2");
  assert.deepEqual(saved("TOP2"), []);
});

test("a copy an older page saved goes at its first read", (t) => {
  wipe();
  localStorage.setItem(KEY("A"), "/callback TOP");
  localStorage.setItem(START, "/callback TOP");
  document.body.dataset.privateCommands = "/callback";
  t.after(() => { delete document.body.dataset.privateCommands; });
  const { switchTo } = setup({ shown: "", keep: true });
  switchTo("A");
  assert.deepEqual(saved("TOP"), []);
});
