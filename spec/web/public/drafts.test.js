// The composer's drafts (drafts.js): the one writer of the message box and
// its chips, over a happy-dom textarea and a stand-in mount.
import "./dom_shim.js";
import test from "node:test";
import assert from "node:assert/strict";
import { createDrafts } from "../../../lib/samagotchi/web/public/drafts.js";
import { watchLeaving } from "../../../lib/samagotchi/web/public/page_leaving.js";
import { withSent } from "../../../lib/samagotchi/web/public/sent_lines.js";

const KEY = (id) => `chi_composer_draft:${id}`;
const START = "chi_start_draft";
function wipe() {
  for (let i = localStorage.length - 1; i >= 0; i--) {
    const key = localStorage.key(i);
    if (key === START || key?.startsWith("chi_composer_draft:") || key?.startsWith("chi_sent_lines:")) localStorage.removeItem(key);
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
  // The page's clock: wait() is CUT_WAIT_MS gone by.
  const timers = [];
  const wait = () => timers.splice(0).forEach((fn) => fn());
  const drafts = createDrafts({
    promptEl, view, fit: () => log.push("fit"), shownKey: () => key, revoke: (src) => revoked.push(src), leaving: watchLeaving(win), setTimer: (fn) => timers.push(fn), commands: () => commands,
    reveal: { openForVisit: () => log.push("openForVisit"), focusPrompt: () => log.push("focusPrompt") },
  });
  if (show) drafts.show(shown);
  if (text) drafts.setText(shown, text);
  log.length = 0;
  // A switch as select / clearSelection make it: the key, then forgetSession's show.
  const switchTo = (next) => { key = next; drafts.show(next); };
  // The user typing into the box (its input event).
  const type = (value) => { promptEl.value = value; drafts.syncFromView(); };
  // The user adding an image (the mount pushes onto its list in place).
  const attach = (name) => { const chip = { name, file: {}, src: `blob:${name}` }; list.push(chip); return chip; };
  return { win, wait, drafts, promptEl, log, view, revoked, switchTo, type, attach, chipNames: () => list.map((c) => c.name) };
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
  assert.equal(promptEl.value, "in B\nfrom A");
  assert.deepEqual(chipNames(), ["b.png", "a.png"]);
  assert.equal(drafts.text("A"), "");
  assert.ok(localStorage.getItem(KEY("A")) === null);
  assert.equal(localStorage.getItem(KEY("B")), "in B\nfrom A");
  drafts.move("A", "B");
  assert.equal(promptEl.value, "in B\nfrom A", "an empty draft moves nothing");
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

test("a send cut by the page's end isn't saved as unsent, in either browser's order, and ↑ offers it; back again, the draft is as before", () => {
  const cut = "cut";
  for (const order of [["beforeunload", cut, "pagehide"], ["beforeunload", "pagehide", cut], ["pagehide", cut]]) {
    const { drafts, type, win, wait } = setup({ shown: "A" });
    type("send me");
    drafts.sending("A", "send me");
    for (const step of order) {
      if (step === cut) { drafts.settle("A", "send me", CUT); drafts.settle("A", "send me", CUT); } else win.dispatchEvent(new Event(step));
    }
    wait();
    assert.ok(localStorage.getItem(KEY("A")) === null, `${order}: the next load's box is empty`);
    assert.deepEqual(withSent("A", ["old"]), ["old", "send me"], "it finds the line with ↑");

    win.dispatchEvent(new Event("pageshow"));
    assert.equal(localStorage.getItem(KEY("A")), "send me");
    type("send me!");
    assert.equal(localStorage.getItem(KEY("A")), "send me!");
    assert.deepEqual(withSent("A", ["old"]), ["old"]);
  }
});

test("a send that failed on a page that stays (chi web down, no network) is the saved draft at once, also for a reload right after", () => {
  const { drafts, type, win } = setup({ shown: "A" });
  type("send me");
  drafts.sending("A", "send me");
  drafts.settle("A", "send me", CUT);
  assert.equal(localStorage.getItem(KEY("A")), "send me");
  win.dispatchEvent(new Event("beforeunload"));
  win.dispatchEvent(new Event("pagehide"));
  assert.equal(localStorage.getItem(KEY("A")), "send me", "the next load has it");
  assert.deepEqual(withSent("A", []), []);
});

test("a send cut as the page was asked to go, but stayed (a leave called off, a download): saved a moment later; a refusal at once", () => {
  const { drafts, type, win, wait } = setup({ shown: "A" });
  type("send me");
  drafts.sending("A", "send me");
  win.dispatchEvent(new Event("beforeunload"));
  drafts.settle("A", "send me", CUT);
  assert.ok(localStorage.getItem(KEY("A")) === null);
  wait();
  assert.equal(localStorage.getItem(KEY("A")), "send me");

  drafts.sending("A", "send me");
  drafts.settle("A", "send me", Object.assign(new Error("no"), { status: 409 }));
  assert.equal(localStorage.getItem(KEY("A")), "send me");
});

test("a cut send tried again is in flight again: the first one's wait doesn't settle it; its draft moved, it is saved there", () => {
  const { drafts, type, win, wait } = setup({ shown: "A" });
  type("send me");
  drafts.sending("A", "send me");
  win.dispatchEvent(new Event("beforeunload"));
  drafts.settle("A", "send me", CUT);
  drafts.sending("A", "send me");
  wait();
  assert.ok(localStorage.getItem(KEY("A")) === null, "a reload now brings back no line on its way");
  drafts.settle("A", "send me", CUT);
  drafts.move("A", "B");
  assert.equal(localStorage.getItem(KEY("B")), "send me");
});

test("another session's day-old line goes from the browser as the page loads", () => {
  localStorage.setItem("chi_sent_lines:gone", JSON.stringify([{ line: "old", at: Date.now() - 25 * 3600 * 1000 }]));
  setup({ shown: "A", keep: true });
  assert.ok(localStorage.getItem("chi_sent_lines:gone") === null);
});

test("a private command's line in flight isn't kept for ↑", (t) => {
  document.body.dataset.privateCommands = "/callback";
  t.after(() => { delete document.body.dataset.privateCommands; });
  const { drafts } = setup({ shown: "A", commands: [{ name: "/secret", private: true }] });
  for (const line of ["/callback http://x?code=1", "/secret word"]) {
    drafts.sending("A", line);
    assert.ok(localStorage.getItem("chi_sent_lines:A") === null, line);
  }
});

test("the placeholders of images alone aren't kept for ↑", () => {
  const { drafts } = setup({ shown: "A" });
  drafts.sending("A", "[image: a.png]", { typed: false });
  assert.deepEqual(withSent("A", []), []);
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
