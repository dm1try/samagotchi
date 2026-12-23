// A typed command's answer is seen from its top line (typed_answer.js), as
// the page draws it: bubbles.js, stream_handlers.js and the hand-off over a
// small layout (happy-dom has none): a bubble is 20 px a line, a box as tall
// as its rows up to its data-max.
import { livePage } from "./live_page.js";
import test from "node:test";
import assert from "node:assert/strict";
import { createBubbles } from "../../../lib/samagotchi/web/public/bubbles.js";

const ROW = 20;
const text = (n) => Array.from({ length: n }, (_, i) => `row ${i}`).join("\n");

function content(el) {
  if (el.matches(".bubble")) return ROW * [...el.children].reduce((n, c) => n + c.textContent.split("\n").length, 0);
  return [...el.children].reduce((n, c) => n + height(c), 0);
}
const height = (el) => Math.min(content(el), Number(el.dataset.max || Infinity));
function topOf(el) {
  if (!el.parentElement || el.parentElement === document.body) return 0;
  let top = topOf(el.parentElement) - (el.parentElement.scrollTop || 0);
  for (let x = el.previousElementSibling; x; x = x.previousElementSibling) top += height(x);
  return top;
}

// The layout for +run+ only: `npm test` runs every file in one process.
async function laidOut(run) {
  const proto = window.HTMLElement.prototype;
  const scrolls = new WeakMap();
  const fakes = {
    clientHeight: { get() { return height(this); } },
    offsetHeight: { get() { return height(this); } },
    scrollHeight: { get() { return content(this); } },
    offsetTop: { get() { return topOf(this) + (this.parentElement?.scrollTop || 0); } },
    scrollTop: {
      get() { return scrolls.get(this) || 0; },
      set(v) { scrolls.set(this, Math.max(0, Math.min(v, content(this) - height(this)))); },
    },
    getBoundingClientRect: { value() { const top = topOf(this); return { top, bottom: top + height(this), height: height(this) }; } },
  };
  const was = Object.keys(fakes).map((k) => [k, Object.getOwnPropertyDescriptor(proto, k)]);
  for (const [k, d] of Object.entries(fakes)) Object.defineProperty(proto, k, { configurable: true, ...d });
  try {
    await run();
  } finally {
    for (const [k, d] of was) {
      if (d) Object.defineProperty(proto, k, d);
      else delete proto[k];
    }
  }
}

// The history (200 px) and, with +stage+, the stage's rows (100 px, their own
// scroll, stick to the end as stage_place.js) in its scroller (160 px).
function page({ stage = false } = {}) {
  document.body.innerHTML = '<div id="history" data-max="200"></div><div class="ts-scroll" data-max="160"><div class="ts-prompt" data-max="80">'
    + `<div class="bubble"><p>${text(4)}</p></div></div><div class="ts-extras" data-max="100"></div></div>`;
  const historyEl = document.getElementById("history");
  const slot = document.querySelector(".ts-extras");
  const near = () => !stage && historyEl.scrollHeight - historyEl.scrollTop - historyEl.clientHeight <= 64;
  const bubbles = createBubbles({
    historyEl,
    appendToHistory: (el) => {
      if (!stage) return historyEl.appendChild(el);
      const stick = slot.scrollHeight - slot.scrollTop - slot.clientHeight < 24;
      slot.appendChild(el);
      if (stick) slot.scrollTop = slot.scrollHeight;
      return el;
    },
    isNearBottom: near, turnDom: { holds: () => stage, steer: () => false, settleFold() {} },
    findInTurnRoots: () => [], shownTexts: {}, liveTurn: { timing: { el: null } }, selected: () => "s1", clientId: "me",
  });
  const add = (n, view = {}) => {
    bubbles.addCommandBubble({ label: null, line: "/stats", text: text(n), ...view });
    return [...document.querySelectorAll(".bubble.command")].at(-1);
  };
  return { historyEl, slot, scroller: document.querySelector(".ts-scroll"), bubbles, add };
}

const seenAt = (el, box) => el.getBoundingClientRect().top - box.getBoundingClientRect().top;

test("in the stage a long answer shows from its top, in the rows' scroll and in the stage's", () => laidOut(() => {
  const p = page({ stage: true });
  const el = p.add(30);
  assert.equal(seenAt(el, p.slot), 0);
  // The rows' box is whole in the stage's scroller (180 px of content in 160).
  assert.equal(p.scroller.scrollTop, 20);
}));

test("in the stage the next answer shows, whatever was read in the one before", () => laidOut(() => {
  const p = page({ stage: true });
  p.add(30);
  assert.equal(seenAt(p.add(30), p.slot), 0);
  // A short one shows whole, no higher than it must.
  const short = p.add(1);
  assert.equal(seenAt(short, p.slot), 100 - 2 * ROW);
}));

test("in the stage other clients' commands, reminders and replayed ones keep the plain follow", () => laidOut(() => {
  for (const view of [{ own: false, label: "tui" }, { own: true, replayed: true }]) {
    const p = page({ stage: true });
    p.add(30, view);
    assert.equal(p.slot.scrollTop, p.slot.scrollHeight - p.slot.clientHeight);
    p.slot.scrollTop = 40;
    p.add(30, view);
    assert.equal(p.slot.scrollTop, 40);
  }
}));

test("in the history: a tall answer from its top, then the next one; a short one at the end", () => laidOut(() => {
  const p = page();
  p.bubbles.addNoteBubble({ label: "n", content: text(30) });
  p.historyEl.scrollTop = p.historyEl.scrollHeight;
  assert.equal(seenAt(p.add(30), p.historyEl), 0);
  assert.equal(seenAt(p.add(30), p.historyEl), 0);
  p.add(2);
  assert.equal(p.historyEl.scrollTop, p.historyEl.scrollHeight - 200);
}));

test("in the history a reader scrolled up isn't moved, nor by another client's command", () => laidOut(() => {
  const p = page();
  p.add(30);
  p.add(30);
  p.historyEl.scrollTop = 100;
  p.add(30);
  assert.equal(p.historyEl.scrollTop, 100);
  p.historyEl.scrollTop = p.historyEl.scrollHeight;
  p.add(30, { own: false, label: "tui" });
  assert.equal(p.historyEl.scrollTop, p.historyEl.scrollHeight - 200);
}));

// The worker's commands through the page's own handlers: queued, then filled in.
test("an answer that fills its bubble in place shows from its top; another client's keeps a reader at the end there", () => laidOut(async () => {
  for (const [client, typed] of [["web:me", true], ["web:other", false]]) {
    const { handlers } = livePage();
    const historyEl = document.getElementById("history");
    historyEl.dataset.max = "200";
    handlers.context_added({ label: "n", text: text(30) });
    historyEl.scrollTop = historyEl.scrollHeight;
    handlers.command_queued({ anytime: true, line: "/help", command_id: "c1", client_id: client });
    historyEl.scrollTop = historyEl.scrollHeight;
    await handlers.command_ran({ anytime: true, line: "/help", command_id: "c1", client_id: client, output: text(30) });
    const el = historyEl.querySelector(".bubble.command");
    if (typed) assert.equal(seenAt(el, historyEl), 0);
    else assert.equal(historyEl.scrollTop, historyEl.scrollHeight - 200);
  }
}));

test("another client's answer filled in place doesn't move a reader scrolled up, nor does a replayed one", () => laidOut(async () => {
  const { handlers } = livePage();
  const historyEl = document.getElementById("history");
  historyEl.dataset.max = "200";
  handlers.context_added({ label: "n", text: text(30) });
  handlers.command_queued({ anytime: true, line: "/help", command_id: "c1", client_id: "web:other" });
  historyEl.scrollTop = 100;
  await handlers.command_ran({ anytime: true, line: "/help", command_id: "c1", client_id: "web:other", output: text(30) });
  assert.equal(historyEl.scrollTop, 100);
  handlers.command_queued({ waits: "command_end", line: "!ls", command_id: "c2", client_id: "web:other" });
  historyEl.scrollTop = historyEl.scrollHeight;
  const end = historyEl.scrollTop;
  handlers.command_started({ line: "!ls", command_id: "c2", client_id: "web:other", replayed: true });
  assert.equal(historyEl.scrollTop, end);
}));

test("in the stage's rows another client's answer filled in place follows the same way", () => laidOut(async () => {
  for (const atEnd of [true, false]) {
    const { handlers } = livePage();
    handlers.turn_started({ turn_id: "t1", prompt: "go" });
    handlers.command_queued({ anytime: true, line: "/stats", command_id: "c0", client_id: "web:other" });
    const box = document.querySelector(".ts-extras");
    box.dataset.max = "100";
    await handlers.command_ran({ anytime: true, line: "/stats", command_id: "c0", client_id: "web:other", output: text(30) });
    assert.equal(box.scrollTop, box.scrollHeight - 100);
    handlers.command_queued({ anytime: true, line: "/help", command_id: "c1", client_id: "web:other" });
    box.scrollTop = atEnd ? box.scrollHeight : 40;
    await handlers.command_ran({ anytime: true, line: "/help", command_id: "c1", client_id: "web:other", output: text(30) });
    assert.equal(box.scrollTop, atEnd ? box.scrollHeight - 100 : 40);
  }
}));

test("a tall answer typed after the turn's end still shows from its top once the stage handed the turn off", () => laidOut(async () => {
  for (const [client, top] of [["web:me", true], ["web:other", false]]) {
    const { handlers, turnDom, bubbles } = livePage({ atEnd: true });
    const historyEl = document.getElementById("history");
    historyEl.dataset.max = "200";
    handlers.context_added({ label: "n", text: text(3) });
    handlers.turn_started({ turn_id: "t1", prompt: "go" });
    turnDom.turnEnded({ kind: "completed", turnId: "t1" });
    bubbles.addCommandBubble({ own: client === "web:me", label: null, line: "/help", text: text(30) });
    assert.ok(historyEl.querySelector(".bubble.command") === null);
    turnDom.handOff({ immediate: true });
    const seen = seenAt(historyEl.querySelector(".bubble.command"), historyEl);
    if (top) assert.equal(seen, 8);
    else assert.equal(historyEl.scrollTop, historyEl.scrollHeight - 200);
  }
}));
