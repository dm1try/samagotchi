// Running now's popover (running_now.js): what it draws from the shared
// answers, and that a redraw keeps the nodes the user is on.
import "./dom_shim.js";
import test from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { createRunningNow } from "../../../lib/samagotchi/web/public/running_now.js";

const { answers } = JSON.parse(readFileSync(new URL("../../shared/running_now.json", import.meta.url), "utf8"));
const waiting = answers["a turn waits for a task"];

function list({ innerWidth = 1000 } = {}) {
  const el = document.createElement("div");
  el.innerHTML = '<button class="status idle" aria-expanded="false"><span>idle</span></button>';
  document.body.append(el);
  const page = { state: { answer: null, at: 0, failed: false }, opens: true, session: "s1", stopped: [], events: [], stopping: new Set(), places: 0 };
  const ctl = createRunningNow({
    el, session: () => page.session, opens: () => page.opens, state: () => page.state, stopping: (job) => page.stopping.has(job.id),
    onOpen: () => page.events.push("open"), onClose: () => page.events.push("close"), onStop: (job) => page.stopped.push(job.id),
    win: { innerWidth, innerHeight: 800 },
  });
  Object.defineProperty(ctl.pop, "offsetHeight", { get: () => { page.places += 1; return 100; }, configurable: true });
  const answer = (value, over = {}) => { page.state = { answer: value, at: Date.now(), failed: false, ...over }; ctl.draw(); };
  const q = (sel) => ctl.pop.querySelector(sel);
  return { page, ctl, el, chip: el.querySelector(".status"), answer, q, text: (sel) => q(sel)?.textContent ?? null,
           done: () => { ctl.close(); el.remove(); ctl.pop.remove(); } };
}

test("the chip opens it: Loading… until the first answer, then the rows, their count and the fold", () => {
  const h = list();
  h.chip.click();
  assert.deepEqual([h.ctl.isOpen(), h.page.events, h.text(".rn-say"), h.text(".rn-head strong")], [true, ["open"], "Loading…", "Running now"]);
  assert.equal(h.ctl.pop.style.width, "520px");
  h.answer(waiting);
  assert.ok(h.q(".rn-say") === null);
  assert.equal(h.text(".rn-count"), "2");
  const drawn = [...h.ctl.pop.querySelectorAll(".rn-row")].map((row) => [row.className, row.querySelector("b").className, row.querySelector("b").textContent,
    row.querySelector("small").textContent, row.querySelector(".rn-time").textContent, row.querySelector(".rn-stop").textContent]);
  assert.deepEqual(drawn, [
    ["rn-row wait", "", "Turn: fix the flaky spec", "waits for task npm test", "3:12", "Stop"],
    ["rn-row run", "code", "npm test", "task, started by the model", "3:10", "Stop"],
  ]);
  h.done();
  assert.deepEqual(h.page.events, ["open", "close"]);
});

test("a step sits inside its turn with no Stop; a delegate's wait links to its session", () => {
  const h = list();
  h.chip.click();
  h.answer(answers["a turn runs a step"]);
  const step = h.ctl.pop.querySelectorAll(".rn-row")[1];
  assert.equal(step.className, "rn-row run in");
  assert.ok(step.querySelector(".rn-stop") === null);
  const [turn] = waiting.jobs;
  h.answer({ ...waiting, jobs: [{ ...turn, detail: "waits for delegate 89abcdef", link_session_id: "89abcdef-1" }] });
  const link = h.q("small a");
  assert.deepEqual([link.getAttribute("href"), link.textContent], ["#/s/89abcdef-1", "waits for delegate 89abcdef"]);
  h.done();
});

test("nothing runs, and a failed read: over the last rows with their Stops off, cleared by the next answer", () => {
  const h = list();
  h.chip.click();
  h.answer({ ...waiting, jobs: [], other_threads: [] });
  assert.deepEqual([h.text(".rn-say"), h.text(".rn-count"), h.text(".rn-fold")], ["Nothing is running.", "0", null]);
  h.answer(null, { failed: true });
  assert.deepEqual([h.text(".rn-say"), h.text(".rn-count")], ["Could not read what is running.", null]);
  h.answer(waiting, { failed: true });
  assert.equal(h.text(".rn-say"), "Could not read what is running.");
  assert.deepEqual([...h.ctl.pop.querySelectorAll(".rn-stop")].map((b) => b.disabled), [true, true]);
  h.answer(waiting);
  assert.ok(h.q(".rn-say") === null);
  assert.deepEqual([...h.ctl.pop.querySelectorAll(".rn-stop")].map((b) => b.disabled), [false, false]);
  h.done();
});

test("services: a part of their own under the rows, with no Stop and out of the list's number", () => {
  const h = list();
  const beside = answers["a service beside a task"];
  h.chip.click();
  h.answer(beside);
  const parts = () => [...h.ctl.pop.children].map((el) => [el.className, el.querySelector("b")?.textContent ?? el.textContent]);
  assert.deepEqual(parts(), [["rn-head", "Running now1"], ["rn-row run", "npm run build"], ["rn-sec", "Services"], ["rn-row service", "chrome"],
    ["rn-fold", "▸ 2 other chi threads"]]);
  const chrome = h.ctl.pop.querySelectorAll(".rn-row")[1];
  assert.deepEqual([chrome.querySelector("small").textContent, chrome.querySelector(".rn-time").textContent], ["service, started by the mcp bundle", "1 h 12 min"]);
  assert.ok(chrome.querySelector(".rn-stop") === null);
  h.answer(beside, { failed: true });
  assert.deepEqual(parts().map(([name]) => name), ["rn-head", "rn-say", "rn-row run", "rn-sec", "rn-row service", "rn-fold"]);

  h.answer({ ...beside, jobs: [] });
  assert.deepEqual([h.text(".rn-say"), h.text(".rn-count"), h.text(".rn-row b")], ["Nothing is running.", "0", "chrome"]);
  const placed = h.page.places;
  const { services: _none, ...older } = { ...beside, jobs: [] };
  h.answer(older);
  assert.deepEqual(parts().map(([name]) => name), ["rn-head", "rn-say", "rn-fold"], "a worker from before services");
  assert.equal(h.page.places, placed + 1, "a service that goes places the list again");
  h.done();
});

test("a focused Stop stays the same job's when a row above leaves; it is placed again only when the rows or the fold change", () => {
  const h = list();
  h.chip.click();
  h.answer(waiting);
  const stop = h.ctl.pop.querySelectorAll(".rn-stop")[1];
  stop.focus();
  const placed = h.page.places;
  h.answer({ ...waiting, jobs: waiting.jobs.map((job) => ({ ...job, elapsed_ms: job.elapsed_ms + 2000 })) });
  assert.equal(h.page.places, placed, "a time alone moves nothing");
  h.answer({ ...waiting, jobs: [waiting.jobs[1]] });
  assert.ok(h.q(".rn-stop") === stop);
  assert.ok(document.activeElement === stop);
  assert.equal(h.page.places, placed + 1);
  stop.click();
  assert.deepEqual(h.page.stopped, [waiting.jobs[1].id]);
  h.q(".rn-fold").click();
  assert.equal(h.page.places, placed + 2);
  h.done();
});

test("the fold opens in place and is closed again at each opening", () => {
  const h = list();
  h.chip.click();
  h.answer(waiting);
  const fold = () => [h.text(".rn-fold"), h.q(".rn-fold").getAttribute("aria-expanded")];
  assert.deepEqual(fold(), ["▸ 3 other chi threads", "false"]);
  h.q(".rn-fold").click();
  assert.deepEqual(fold(), ["▾ chi’s own: attached context, bridge, heartbeat", "true"]);
  h.chip.click();
  h.chip.click();
  assert.deepEqual(fold(), ["▸ 3 other chi threads", "false"]);
  h.done();
});

test("the times go on each second while it is open", (t) => {
  t.mock.timers.enable({ apis: ["setInterval", "Date"], now: 1_000_000 });
  const h = list();
  h.chip.click();
  h.answer(waiting);
  t.mock.timers.tick(3000);
  assert.equal(h.text(".rn-time"), "3:15");
  h.done();
  t.mock.timers.tick(3000);
  assert.ok(h.q(".rn-time") === null, "closed: nothing is drawn");
});

test("a sheet on a phone; another session, or a chip that no longer opens it, closes it", () => {
  const h = list({ innerWidth: 390 });
  h.chip.click();
  assert.ok(h.ctl.pop.classList.contains("sheet"));
  h.page.session = "s2";
  h.ctl.refresh();
  assert.equal(h.ctl.isOpen(), false);
  h.chip.click();
  h.page.opens = false;
  h.ctl.refresh();
  assert.equal(h.ctl.isOpen(), false);
  h.chip.click();
  assert.equal(h.ctl.isOpen(), false);
  h.done();
});
