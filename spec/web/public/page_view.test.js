// The page view (page_view.js) over a stand-in api: what each state draws
// (a page as stored, never ran, a failed run keeping its result, the script
// changed, no such page), Refresh and its answers, Delete asked once (none
// for a bundle's page), the params' choices (a tap is a run, Refresh keeps
// the shown values, disabled and pending while a run goes, the failure
// naming what was asked), and an answer for a page no longer open dropped.
import "./dom_shim.js";
import test from "node:test";
import assert from "node:assert/strict";
import { createPageView } from "../../../lib/samagotchi/web/public/page_view.js";

const NOW = Date.parse("2026-11-23T12:00:00Z");
const ago = (minutes) => new Date(NOW - minutes * 60_000).toISOString();
const tick = () => new Promise((resolve) => setTimeout(resolve, 0));

function page(fields = {}) {
  return {
    name: "usage", title: "Usage, last 7 days", state: "ok", ran_at: ago(2), duration_ms: 812, changed: false,
    changed_after_failure: false, script_changed_at: ago(60), error: null,
    blocks: [{ type: "text", text: "Stored cost\nper model." }], ...fields,
  };
}

function apiError(code, message, status) {
  return Object.assign(new Error(message), { code, status });
}

function harness(answers = {}, { phone = false } = {}) {
  const root = document.createElement("section");
  document.body.replaceChildren(root);
  const calls = [];
  // Each request as [key, opts]: the exact options a run posts.
  const requests = [];
  const toasts = [];
  const events = [];
  const pending = new Map();
  let narrow = phone;
  let mediaChange;
  const api = (path, opts = {}) => {
    const key = `${opts.method || "GET"} ${path}`;
    calls.push(key);
    requests.push([key, opts]);
    const answer = answers[key];
    if (answer === "hold") return new Promise((resolve, reject) => pending.set(key, { resolve, reject }));
    if (answer instanceof Error) return Promise.reject(answer);
    return Promise.resolve(typeof answer === "function" ? answer() : answer);
  };
  const view = createPageView({
    root, api, toast: (text) => toasts.push(text), copyText: async (text) => { events.push(["copy", text]); return true; },
    back: () => events.push(["back"]), gone: () => events.push(["gone"]), now: () => NOW,
    phone: () => narrow,
    win: { matchMedia: () => ({ addEventListener: (_name, fn) => { mediaChange = fn; } }) }, doc: document,
  });
  const $ = (sel) => root.querySelector(sel);
  const text = (sel) => $(sel)?.textContent.replace(/\s+/g, " ").trim() ?? null;
  return {
    root, view, calls, requests, toasts, events, pending, $, text,
    setPhone: (value) => { narrow = value; mediaChange(); },
  };
}

test("opening draws the stored page at once: Back, the title, when it ran, Refresh, ⋯, the blocks", async () => {
  const h = harness({ "GET /api/pages/usage": page() });
  h.view.open("usage");
  assert.equal(h.text(".pg-note"), "Loading…");
  await tick();
  assert.deepEqual(h.calls, ["GET /api/pages/usage"]);
  assert.equal(h.text(".pg-back"), "← Sessions");
  assert.equal(h.text(".pg-title"), "Usage, last 7 days");
  assert.equal(h.text(".pg-meta"), "ran 2 min ago · 0.8 s");
  assert.equal(h.text(".pg-refresh"), "Refresh");
  assert.ok(h.$(".pg-menu-btn"));
  // Plain text, its line break kept (no Markdown html in the answer).
  assert.equal(h.$(".pg-text.pg-plain").textContent, "Stored cost\nper model.");
  assert.ok(h.$(".pg-line") === null);
  assert.ok(h.$(".pg-kept") === null);
});

test("what a script wrote is text, never markup; the server's html is the one markup", async () => {
  const h = harness({ "GET /api/pages/x": page({ name: "x", title: "<b>t</b>", blocks: [
    { type: "text", text: "<img src=x onerror=alert(1)>" },
    { type: "text", text: "**a**", html: "<p><strong>a</strong></p>" },
    { type: "future", rows: [] },
  ] }) });
  h.view.open("x");
  await tick();
  assert.equal(h.text(".pg-title"), "<b>t</b>");
  assert.ok(h.root.querySelector("img") === null);
  assert.equal(h.$(".pg-plain").textContent, "<img src=x onerror=alert(1)>");
  assert.equal(h.$(".pg-text.markdown strong").textContent, "a");
  assert.equal(h.text(".pg-unknown"), "A future block this chi web doesn't draw.");
});

test("under the choices, a line links the sessions that expect one; none without them, or without choices", async () => {
  const params = [{ name: "days", label: "Period", value: "7", choices: [{ value: "7", label: "7 days" }] }];
  const [a, b] = ["aaaaaaaa-1111-4111-8111-111111111111", "bbbbbbbb-1111-4111-8111-111111111111"];
  const drawn = async (fields) => {
    const h = harness({ "GET /api/pages/usage": page(fields) });
    h.view.open("usage");
    await tick();
    return h;
  };
  const one = await drawn({ params, expecting: [{ id: a, title: "<b>Usage</b> up" }] });
  assert.equal(one.text(".pg-expecting"), "chi sees your choice here: <b>Usage</b> up");
  assert.equal(one.$(".pg-expecting a").getAttribute("href"), `#/s/${a}`);
  assert.ok(one.$(".pg-params").nextElementSibling === one.$(".pg-expecting"));

  const two = await drawn({ params, expecting: [{ id: a, title: "Usage up" }, { id: b, title: "" }] });
  assert.equal(two.text(".pg-expecting"), "chi sees your choice here: Usage up, bbbbbbbb");
  assert.equal(two.root.querySelectorAll(".pg-expecting a").length, 2);

  for (const fields of [{ params, expecting: [] }, { params }, { params: [], expecting: [{ id: a, title: "x" }] }]) {
    const none = await drawn(fields);
    assert.ok(none.$(".pg-expecting") === null);
  }
});

test("a failed run keeps the last result, dimmed, under the line naming the script's line; Copy the error", async () => {
  const failed = page({ state: "failed", ran_at: "2026-11-21T14:02:00", error: { message: "undefined method 'fetch' for nil", line: 9, at: ago(1) } });
  const h = harness({ "GET /api/pages/usage": failed });
  h.view.open("usage");
  await tick();
  assert.ok(h.$(".pg-meta") === null);
  assert.match(h.text(".pg-failed"), /^The script failed at line 9: undefined method 'fetch' for nil\. Showing the result from 21 Nov, 14:02\. Copy the error$/);
  assert.equal(h.$(".pg-failed code").textContent, "undefined method 'fetch' for nil");
  assert.ok(h.$(".pg-blocks.pg-kept"));
  h.$(".pg-copy").click();
  await tick();
  assert.deepEqual(h.events, [["copy", "line 9: undefined method 'fetch' for nil"]]);
  assert.deepEqual(h.toasts, ["Copied the error"]);
});

test("a first run that failed: the line alone and no result yet", async () => {
  const h = harness({ "GET /api/pages/usage": page({ state: "failed", ran_at: null, blocks: [], error: { message: "boom", line: 2, at: ago(1) } }) });
  h.view.open("usage");
  await tick();
  assert.match(h.text(".pg-failed"), /^The script failed at line 2: boom\. Copy the error$/);
  assert.equal(h.text(".pg-note"), "No result yet.");
});

test("never ran: no result yet, and Refresh", async () => {
  const h = harness({ "GET /api/pages/usage": page({ state: "never_ran", ran_at: null, blocks: [], duration_ms: null }) });
  h.view.open("usage");
  await tick();
  assert.equal(h.text(".pg-meta"), "never ran");
  assert.equal(h.text(".pg-note"), "No result yet: Refresh runs the script.");
  assert.ok(h.$(".pg-refresh"));
});

test("the script changed since the result: a line says so, and nothing ran", async () => {
  const h = harness({ "GET /api/pages/usage": page({ ran_at: ago(180), changed: true, script_changed_at: ago(12) }) });
  h.view.open("usage");
  await tick();
  assert.equal(h.text(".pg-changed"), "The script changed 12 min ago. This is the result of the earlier version; Refresh runs the new one.");
  assert.deepEqual(h.calls, ["GET /api/pages/usage"]);
});

test("no such page: shows the answer's words, with Back and no Refresh", async () => {
  const words = "no page nope: bundle kit isn't installed: chi bundle install kit";
  const h = harness({ "GET /api/pages/nope": apiError("page_missing", words, 404) });
  h.view.open("nope");
  await tick();
  assert.equal(h.text(".pg-note"), words);
  assert.ok(h.$(".pg-back"));
  assert.ok(h.$(".pg-refresh") === null);
});

test("invalid page names show the missing state without fetching", () => {
  const h = harness();
  for (const name of ["..", ".", "A b"]) {
    const calls = h.calls.length;
    h.view.open(name);
    assert.equal(h.text(".pg-note"), `There is no page called ${name}.`);
    assert.equal(h.calls.length, calls);
  }
});

test("Refresh runs once while it runs, then redraws from the answer, with the script's last words for Copy", async () => {
  const h = harness({ "GET /api/pages/usage": page(), "POST /api/pages/usage/run": "hold" });
  h.view.open("usage");
  await tick();
  h.$(".pg-refresh").click();
  assert.equal(h.text(".pg-refresh"), "Running…");
  assert.equal(h.$(".pg-refresh").disabled, true);
  h.view.refresh(); // a second press is no second run
  assert.deepEqual(h.calls.filter((c) => c.startsWith("POST")), ["POST /api/pages/usage/run"]);
  h.pending.get("POST /api/pages/usage/run").resolve(page({ state: "failed", error: { message: "boom", line: 4, at: ago(0) }, stderr: "last words\n" }));
  await tick();
  assert.equal(h.text(".pg-refresh"), "Refresh");
  assert.ok(h.$(".pg-kept"));
  h.$(".pg-copy").click();
  await tick();
  assert.deepEqual(h.events, [["copy", "line 4: boom\n\nlast words"]]);
});

test("reopening a refreshing page stays running and ignores a GET older than the run answer", async () => {
  let reads = 0;
  let resolveLateRead;
  const h = harness({
    "GET /api/pages/usage": () => {
      reads += 1;
      if (reads < 3) return page({ title: "Stored" });
      return new Promise((resolve) => { resolveLateRead = resolve; });
    },
    "POST /api/pages/usage/run": "hold",
  });
  h.view.open("usage");
  await tick();
  h.$(".pg-refresh").click();

  h.view.close();
  h.view.open("usage");
  await tick();
  assert.equal(h.text(".pg-refresh"), "Running…");
  assert.equal(h.$(".pg-refresh").disabled, true);

  h.view.close();
  h.view.open("usage");
  const fresh = page({ title: "Run answer" });
  h.pending.get("POST /api/pages/usage/run").resolve(fresh);
  await tick();
  assert.equal(h.text(".pg-title"), "Run answer");
  resolveLateRead(page({ title: "Older stored result" }));
  await tick();
  assert.equal(h.text(".pg-title"), "Run answer");
});

test("Refresh clears opened rows and keeps a sort only when that table's columns stay the same", async () => {
  const table = (count) => ({
    type: "table",
    columns: Array.from({ length: count }, (_value, index) => ({
      label: `Column ${index + 1}`, ...(index === 1 ? { key_column: true } : {}),
    })),
    rows: [Array.from({ length: count }, (_value, index) => index === 0 ? "A" : index)],
  });
  for (const [columnCount, expectedSort] of [[4, null], [3, "descending"]]) {
    const h = harness({
      "GET /api/pages/usage": page({ blocks: [table(3)] }),
      "POST /api/pages/usage/run": "hold",
    }, { phone: true });
    h.view.open("usage");
    await tick();
    h.setPhone(false);
    h.$("th:nth-child(2) button").click();
    h.setPhone(true);
    h.$(".pg-row-main").click();
    assert.equal(h.$(".pg-row-main").getAttribute("aria-expanded"), "true");

    h.$(".pg-refresh").click();
    h.pending.get("POST /api/pages/usage/run").resolve(page({ blocks: [table(columnCount)] }));
    await tick();
    assert.equal(h.$(".pg-row-main").getAttribute("aria-expanded"), "false");
    h.setPhone(false);
    assert.equal(h.$("th:nth-child(2)").getAttribute("aria-sort"), expectedSort);
  }
});

test("Refresh's refusals: already running is a toast; a removed page says so and goes back", async () => {
  const busy = harness({ "GET /api/pages/usage": page(), "POST /api/pages/usage/run": apiError("page_busy", "page usage is already running", 409) });
  busy.view.open("usage");
  await tick();
  busy.$(".pg-refresh").click();
  await tick();
  assert.deepEqual(busy.toasts, ["page usage is already running"]);
  assert.equal(busy.text(".pg-refresh"), "Refresh");

  const gone = harness({ "GET /api/pages/usage": page(), "POST /api/pages/usage/run": apiError("page_missing", "no page usage", 404) });
  gone.view.open("usage");
  await tick();
  gone.$(".pg-refresh").click();
  await tick();
  assert.deepEqual(gone.toasts, ["no page usage"]);
  assert.deepEqual(gone.events, [["gone"]]);
});

test("Delete asks once in the menu, then removes the page and leaves", async () => {
  const h = harness({ "GET /api/pages/usage": page(), "DELETE /api/pages/usage": { removed: "usage" } });
  h.view.open("usage");
  await tick();
  h.$(".pg-menu-btn").click();
  assert.equal(h.$(".pg-menu-btn").getAttribute("aria-expanded"), "true");
  h.$(".pg-delete-ask").click();
  assert.equal(h.text(".pg-confirm"), "Delete this page?");
  assert.deepEqual(h.calls, ["GET /api/pages/usage"]);
  h.$(".pg-delete").click();
  await tick();
  assert.deepEqual(h.calls, ["GET /api/pages/usage", "DELETE /api/pages/usage"]);
  assert.deepEqual(h.toasts, ["Deleted the page Usage, last 7 days"]);
  assert.deepEqual(h.events, [["gone"]]);
});

test("a bundle's page has Refresh and no ⋯: it can't be deleted", async () => {
  const h = harness({ "GET /api/pages/usage": page({ bundle: "schedules" }) });
  h.view.open("usage");
  await tick();
  assert.ok(h.$(".pg-refresh"));
  assert.equal(h.$(".pg-menu-btn"), null);
  assert.equal(h.$(".pg-delete-ask"), null);
});

test("an answer for a page no longer open is dropped", async () => {
  const h = harness({ "GET /api/pages/a": "hold", "GET /api/pages/b": page({ name: "b", title: "B" }) });
  h.view.open("a");
  h.view.open("b");
  await tick();
  h.pending.get("GET /api/pages/a").resolve(page({ name: "a", title: "A" }));
  await tick();
  assert.equal(h.text(".pg-title"), "B");

  h.view.close();
  assert.equal(h.root.textContent.trim(), "");
});

// A page whose script declares params: Period (days) and Group by (group).
const PERIOD = { name: "days", label: "Period", value: "7", choices: [
  { value: "7", label: "7 days" }, { value: "14", label: "14 days" }, { value: "30", label: "30 days" }] };
const GROUP = { name: "group", label: "Group by", value: "model", choices: [
  { value: "model", label: "Model" }, { value: "project", label: "Project" }] };
const withParams = (fields = {}) => page({ params: [PERIOD, GROUP], ...fields });
const choices = (h, line) => [...h.root.querySelectorAll(".pg-param")][line].querySelectorAll(".pg-choice");
const pressed = (h) => [...h.root.querySelectorAll(".pg-choice[aria-pressed=true]")].map((b) => b.textContent.trim());
const posts = (h) => h.requests.filter(([key]) => key.startsWith("POST"));

test("a page with params draws a line each under the header: its label, its choices, the stored value pressed", async () => {
  const h = harness({ "GET /api/pages/usage": withParams() });
  h.view.open("usage");
  await tick();
  const lines = [...h.root.querySelectorAll(".pg-param")];
  assert.equal(lines.length, 2);
  assert.equal(lines[0].getAttribute("role"), "group");
  assert.equal(lines[0].getAttribute("aria-label"), "Period");
  assert.equal(lines[0].querySelector(".pg-param-label").textContent, "Period");
  assert.deepEqual([...choices(h, 0)].map((b) => b.textContent.trim()), ["7 days", "14 days", "30 days"]);
  assert.deepEqual([...choices(h, 0)].map((b) => b.getAttribute("type")), ["button", "button", "button"]);
  assert.deepEqual(pressed(h), ["7 days", "Model"]);
  assert.equal(h.$(".pg-params").nextElementSibling, h.$(".pg-blocks"));
});

test("no params line for a page with none, an answer without the field, or a page that never ran", async () => {
  for (const fields of [{ params: [] }, {}, { state: "never_ran", ran_at: null, blocks: [], params: [PERIOD] }]) {
    const h = harness({ "GET /api/pages/usage": page(fields) });
    h.view.open("usage");
    await tick();
    assert.ok(h.$(".pg-params") === null, JSON.stringify(fields));
  }
});

test("a page with no params still posts exactly {method: POST}, no body", async () => {
  const h = harness({ "GET /api/pages/usage": page({ params: [] }), "POST /api/pages/usage/run": page({ params: [] }) });
  h.view.open("usage");
  await tick();
  h.$(".pg-refresh").click();
  await tick();
  assert.deepEqual(posts(h), [["POST /api/pages/usage/run", { method: "POST" }]]);
});

test("a tap runs the page with every shown value, that one changed; the answer presses it", async () => {
  const h = harness({ "GET /api/pages/usage": withParams(), "POST /api/pages/usage/run": "hold" });
  h.view.open("usage");
  await tick();
  choices(h, 0)[2].click();
  assert.deepEqual(posts(h), [["POST /api/pages/usage/run",
    { method: "POST", body: JSON.stringify({ params: { days: "30", group: "model" }, pressed: true }) }]]);
  assert.equal(h.text(".pg-refresh"), "Running…");
  h.pending.get("POST /api/pages/usage/run").resolve(withParams({ params: [{ ...PERIOD, value: "30" }, GROUP] }));
  await tick();
  assert.deepEqual(pressed(h), ["30 days", "Model"]);
  assert.ok(h.$(".pg-choice.pending") === null);
});

test("a tap on the pressed choice runs nothing", async () => {
  const h = harness({ "GET /api/pages/usage": withParams() });
  h.view.open("usage");
  await tick();
  choices(h, 0)[0].click();
  assert.deepEqual(posts(h), []);
});

// The script no longer has a tapped choice: the lenient run takes the
// default, and the toast says what ran instead of what was asked.
test("a tapped choice the script no longer has: the run takes the default and a toast names it", async () => {
  const wide = { ...PERIOD, choices: [...PERIOD.choices, { value: "90", label: "90 days" }] };
  const h = harness({ "GET /api/pages/usage": withParams({ params: [wide, GROUP] }),
                      "POST /api/pages/usage/run": "hold" });
  h.view.open("usage");
  await tick();
  choices(h, 0)[3].click();
  assert.deepEqual(posts(h), [["POST /api/pages/usage/run",
    { method: "POST", body: JSON.stringify({ params: { days: "90", group: "model" }, pressed: true }) }]]);
  // The answer's script only has 7/14/30: the run took the default (7).
  h.pending.get("POST /api/pages/usage/run").resolve(withParams());
  await tick();
  assert.deepEqual(pressed(h), ["7 days", "Model"]);
  assert.deepEqual(h.toasts, ["Ran Period: 7 days: 90 days is no longer a choice"]);
});

test("a tap the run took as asked toasts nothing, and neither does a failed one (its line names the choice)", async () => {
  const taken = harness({ "GET /api/pages/usage": withParams(),
                          "POST /api/pages/usage/run": withParams({ params: [{ ...PERIOD, value: "30" }, GROUP] }) });
  taken.view.open("usage");
  await tick();
  choices(taken, 0)[2].click();
  await tick();
  assert.deepEqual(taken.toasts, []);

  const failed = harness({ "GET /api/pages/usage": withParams(),
                           "POST /api/pages/usage/run": withParams({ state: "failed", ran_at: ago(9), blocks: [],
                             error: { message: "boom", line: 1, at: ago(1) } }) });
  failed.view.open("usage");
  await tick();
  choices(failed, 0)[2].click();
  await tick();
  assert.deepEqual(failed.toasts, []);
  assert.match(failed.text(".pg-failed"), /The script failed at line 1 with Period: 30 days: boom/);
});

test("Refresh posts the values shown and is not handed the click event", async () => {
  const h = harness({ "GET /api/pages/usage": withParams({ params: [{ ...PERIOD, value: "14" }, GROUP] }),
                      "POST /api/pages/usage/run": withParams() });
  h.view.open("usage");
  await tick();
  h.$(".pg-refresh").click();
  await tick();
  h.view.refresh();
  await tick();
  const body = { method: "POST", body: JSON.stringify({ params: { days: "14", group: "model" } }) };
  assert.deepEqual(posts(h)[0], ["POST /api/pages/usage/run", body]);
  assert.deepEqual(posts(h)[1], ["POST /api/pages/usage/run",
    { method: "POST", body: JSON.stringify({ params: { days: "7", group: "model" } }) }]);
});

test("while a run goes every choice is disabled, the pressed one stays pressed, the tapped one is pending", async () => {
  const h = harness({ "GET /api/pages/usage": withParams(), "POST /api/pages/usage/run": "hold" });
  h.view.open("usage");
  await tick();
  choices(h, 0)[2].click();
  assert.ok([...h.root.querySelectorAll(".pg-choice")].every((b) => b.disabled));
  assert.deepEqual(pressed(h), ["7 days", "Model"]);
  assert.deepEqual([...h.root.querySelectorAll(".pg-choice.pending")].map((b) => b.textContent.trim()), ["30 days"]);
  choices(h, 0)[1].click(); // disabled: no second run
  h.view.refresh();
  assert.equal(posts(h).length, 1);
});

test("Refresh's run marks no choice pending", async () => {
  const h = harness({ "GET /api/pages/usage": withParams(), "POST /api/pages/usage/run": "hold" });
  h.view.open("usage");
  await tick();
  h.$(".pg-refresh").click();
  assert.ok(choices(h, 0)[0].disabled);
  assert.ok(h.$(".pg-choice.pending") === null);
});

test("a page reopened while its run goes shows its choices disabled with no pending mark", async () => {
  const h = harness({ "GET /api/pages/usage": withParams(), "POST /api/pages/usage/run": "hold" });
  h.view.open("usage");
  await tick();
  choices(h, 0)[2].click();
  h.view.close();
  h.view.open("usage");
  await tick();
  assert.ok([...h.root.querySelectorAll(".pg-choice")].every((b) => b.disabled));
  assert.ok(h.$(".pg-choice.pending") === null);
});

test("a failed run asked for another choice: the line and Copy name it, the kept result's choice stays pressed", async () => {
  const failed = withParams({ state: "failed", ran_at: "2026-12-05T14:02:00", error: { message: "unexpected token at ''", line: 4, at: ago(0) } });
  let stored = withParams();
  const h = harness({ "GET /api/pages/usage": () => stored, "POST /api/pages/usage/run": () => { stored = failed; return failed; } });
  h.view.open("usage");
  await tick();
  choices(h, 0)[2].click();
  await tick();
  assert.match(h.text(".pg-failed"), /^The script failed at line 4 with Period: 30 days: unexpected token at ''\. Showing the result from 5 Dec, 14:02\. Copy the error$/);
  assert.deepEqual(pressed(h), ["7 days", "Model"]);
  assert.ok([...h.root.querySelectorAll(".pg-choice")].every((b) => !b.disabled));
  h.$(".pg-copy").click();
  await tick();
  assert.deepEqual(h.events, [["copy", "line 4 with Period: 30 days: unexpected token at ''"]]);

  // Opening another page and back: the view's memory is gone, the line reads as stored.
  h.view.close();
  h.view.open("usage");
  await tick();
  assert.match(h.text(".pg-failed"), /^The script failed at line 4: /);
});

test("a run refused (busy) after a failure clears what was asked: the old line names no choice", async () => {
  const failed = withParams({ state: "failed", error: { message: "boom", line: 4, at: ago(0) } });
  let answer = failed;
  const h = harness({ "GET /api/pages/usage": withParams(), "POST /api/pages/usage/run": () => {
    if (answer instanceof Error) return Promise.reject(answer);
    return answer;
  } });
  h.view.open("usage");
  await tick();
  choices(h, 0)[2].click();
  await tick();
  assert.match(h.text(".pg-failed"), /with Period: 30 days/);
  answer = apiError("page_busy", "page usage is already running", 409);
  choices(h, 0)[1].click();
  await tick();
  assert.deepEqual(h.toasts, ["page usage is already running"]);
  assert.match(h.text(".pg-failed"), /^The script failed at line 4: boom\./);
});

test("a tap's answer for a page no longer open is dropped", async () => {
  const h = harness({ "GET /api/pages/usage": withParams(), "GET /api/pages/b": page({ name: "b", title: "B" }),
                      "POST /api/pages/usage/run": "hold" });
  h.view.open("usage");
  await tick();
  choices(h, 0)[2].click();
  h.view.open("b");
  await tick();
  h.pending.get("POST /api/pages/usage/run").resolve(withParams({ title: "Usage again" }));
  await tick();
  assert.equal(h.text(".pg-title"), "B");
  assert.ok(h.$(".pg-params") === null);
});

test("a choice's label is text, never markup", async () => {
  const h = harness({ "GET /api/pages/usage": page({ params: [{ name: "x", label: "<b>L</b>", value: "a",
    choices: [{ value: "a", label: "<img src=x onerror=alert(1)>" }] }] }) });
  h.view.open("usage");
  await tick();
  assert.ok(h.root.querySelector("img") === null);
  assert.equal(h.text(".pg-choice"), "<img src=x onerror=alert(1)>");
  assert.equal(h.$(".pg-param").getAttribute("aria-label"), "<b>L</b>");
});

test("while a run goes after a failure, the line and Copy name no choice: they are the earlier failure's", async () => {
  const failed = withParams({ state: "failed", error: { message: "boom", line: 4, at: ago(0) } });
  let answer = failed;
  const h = harness({ "GET /api/pages/usage": withParams(), "POST /api/pages/usage/run": () => answer });
  h.view.open("usage");
  await tick();
  choices(h, 0)[2].click();
  await tick();
  assert.match(h.text(".pg-failed"), /with Period: 30 days/);
  answer = new Promise(() => {}); // the next run, 14 days tapped, holds
  choices(h, 0)[1].click();
  assert.match(h.text(".pg-failed"), /^The script failed at line 4: boom\./);
  h.$(".pg-copy").click();
  await tick();
  assert.deepEqual(h.events, [["copy", "line 4: boom"]]);
});

// A run made elsewhere (a terminal, an agent, another tab): the list's row
// is newer than the page on screen, and a line at the bottom says so.
const row = (fields = {}) => ({ name: "usage", title: "Usage, last 7 days", state: "ok", ran_at: ago(2), failed_at: null, ...fields });
const newer = (h) => h.text(".pg-newer");
const TABLE = { type: "table", columns: [{ label: "Model" }, { label: "Cost", key_column: true }, { label: "Runs" }],
                rows: [["b", 2, 1], ["a", 1, 5]] };

test("a newer run in the list: the line alone, last in the view; sort and menu stay, and nothing is read", async () => {
  const h = harness({ "GET /api/pages/usage": page({ blocks: [TABLE] }) });
  h.view.listed([row()]); // the list as it was when the page opened
  h.view.open("usage");
  await tick();
  assert.equal(newer(h), null);
  h.$("th:nth-child(2) button").click();
  h.$(".pg-menu-btn").click();
  const table = h.$("table");

  h.view.listed([row({ ran_at: ago(0) })]);
  assert.equal(newer(h), "new result, tap to see");
  assert.equal(h.root.lastElementChild, h.$(".pg-newer"));
  assert.equal(h.text(".pg-meta"), "ran 2 min ago · 0.8 s");
  assert.ok(h.$("th:nth-child(2)").getAttribute("aria-sort"));
  assert.ok(h.$(".pg-menu"));
  assert.ok(h.$("table") === table);

  h.view.listed([row({ ran_at: ago(-1) })]); // one more run: still one line
  assert.equal(h.root.querySelectorAll(".pg-newer").length, 1);
  assert.deepEqual(h.calls, ["GET /api/pages/usage"]);
});

test("the line keeps a phone's opened rows; the tap closes them, as Refresh does", async () => {
  let stored = page({ blocks: [TABLE] });
  const h = harness({ "GET /api/pages/usage": () => stored }, { phone: true });
  h.view.open("usage");
  await tick();
  h.$(".pg-row-main").click();
  h.view.listed([row({ ran_at: ago(0) })]);
  assert.equal(h.$(".pg-row-main").getAttribute("aria-expanded"), "true");
  stored = page({ ran_at: ago(0), blocks: [TABLE] });
  h.$(".pg-newer button").click();
  await tick();
  assert.equal(h.$(".pg-row-main").getAttribute("aria-expanded"), "false");
});

test("the tap reads the page once and runs nothing: Loading… while it does, then the new result, its choice pressed and the sort kept", async () => {
  let answer = withParams({ blocks: [TABLE] });
  const h = harness({ "GET /api/pages/usage": () => answer });
  h.view.open("usage");
  await tick();
  h.$("th:nth-child(2) button").click();
  h.view.listed([row({ ran_at: ago(0) })]);
  let resolve;
  answer = new Promise((done) => { resolve = done; });
  h.$(".pg-newer button").click();
  assert.equal(newer(h), "Loading…");
  assert.equal(h.$(".pg-newer button").disabled, true);
  h.$(".pg-newer button").click();
  resolve(withParams({ ran_at: ago(0), title: "New", blocks: [TABLE], params: [{ ...PERIOD, value: "30" }, GROUP] }));
  await tick();
  assert.equal(newer(h), null);
  assert.equal(h.text(".pg-title"), "New");
  assert.deepEqual(pressed(h), ["30 days", "Model"]);
  assert.ok(h.$("th:nth-child(2)").getAttribute("aria-sort"));
  assert.deepEqual(h.calls, ["GET /api/pages/usage", "GET /api/pages/usage"]);
});

test("the last run failed: the line says so; the tap shows the failure over the kept result, naming no choice of mine", async () => {
  let stored = withParams();
  const mine = withParams({ state: "failed", error: { message: "mine", line: 1, at: ago(1) } });
  const theirs = withParams({ state: "failed", error: { message: "theirs", line: 4, at: ago(0) } });
  const h = harness({ "GET /api/pages/usage": () => stored, "POST /api/pages/usage/run": mine });
  h.view.open("usage");
  await tick();
  choices(h, 0)[2].click();
  await tick();
  assert.match(h.text(".pg-failed"), /with Period: 30 days: mine/);
  h.view.listed([row({ state: "failed", failed_at: ago(0) })]);
  assert.equal(newer(h), "the last run failed, tap to see");
  stored = theirs;
  h.$(".pg-newer button").click();
  await tick();
  assert.equal(newer(h), null);
  assert.match(h.text(".pg-failed"), /^The script failed at line 4: theirs\./);
  assert.ok(h.$(".pg-kept"));
});

test("my own Refresh shows no line, whether the list comes before its answer or after", async () => {
  for (const listFirst of [true, false]) {
    const h = harness({ "GET /api/pages/usage": page(), "POST /api/pages/usage/run": "hold" });
    h.view.open("usage");
    await tick();
    h.$(".pg-refresh").click();
    const after = [row({ ran_at: ago(0) })];
    if (listFirst) h.view.listed(after);
    assert.equal(newer(h), null, "none while it runs");
    h.pending.get("POST /api/pages/usage/run").resolve(page({ ran_at: ago(0) }));
    await tick();
    assert.equal(newer(h), null);
    if (!listFirst) h.view.listed(after);
    assert.equal(newer(h), null);
    h.view.listed([row()]); // a list read before my Refresh, landing late
    assert.equal(newer(h), null);
  }
});

test("a Refresh refused as already running: the line shows when that other run ends", async () => {
  const h = harness({ "GET /api/pages/usage": page(), "POST /api/pages/usage/run": apiError("page_busy", "page usage is already running", 409) });
  h.view.open("usage");
  await tick();
  h.$(".pg-refresh").click();
  await tick();
  assert.equal(newer(h), null);
  h.view.listed([row({ ran_at: ago(0) })]);
  assert.equal(newer(h), "new result, tap to see");
});

test("a page that never ran shows its first run elsewhere; a page gone from the list shows none and stays", async () => {
  const h = harness({ "GET /api/pages/usage": page({ state: "never_ran", ran_at: null, blocks: [], duration_ms: null }) });
  h.view.open("usage");
  await tick();
  h.view.listed([row({ ran_at: ago(0) })]);
  assert.equal(newer(h), "new result, tap to see");
  h.view.listed([]);
  assert.equal(newer(h), null);
  assert.equal(h.text(".pg-meta"), "never ran");
  assert.deepEqual(h.events, []);
});

test("the tap's refusals: a removed page says so and goes; a read that fails is a toast and the line stays", async () => {
  let answer = page();
  const h = harness({ "GET /api/pages/usage": () => answer });
  h.view.open("usage");
  await tick();
  h.view.listed([row({ ran_at: ago(0) })]);
  answer = Promise.reject(new Error("offline"));
  h.$(".pg-newer button").click();
  await tick();
  assert.deepEqual(h.toasts, ["Can't read the page: offline"]);
  assert.equal(newer(h), "new result, tap to see");
  assert.equal(h.$(".pg-newer button").disabled, false);
  assert.deepEqual(h.events, []);

  answer = Promise.reject(apiError("page_missing", "no page usage", 404));
  h.$(".pg-newer button").click();
  await tick();
  assert.deepEqual(h.toasts.slice(1), ["no page usage"]);
  assert.deepEqual(h.events, [["gone"]]);
});

test("the tap's answer is dropped when the page was closed, another opened, or a run started meanwhile", async () => {
  let answer = page();
  const h = harness({ "GET /api/pages/usage": () => answer, "GET /api/pages/b": page({ name: "b", title: "B" }), "POST /api/pages/usage/run": "hold" });
  const tapHeld = async () => {
    answer = page();
    h.view.close();
    h.view.open("usage");
    await tick();
    h.view.listed([row({ ran_at: ago(0) })]);
    let resolve;
    answer = new Promise((done) => { resolve = done; });
    h.$(".pg-newer button").click();
    return resolve;
  };
  const late = page({ title: "Late", ran_at: ago(0) });

  let resolve = await tapHeld();
  h.view.close();
  resolve(late);
  await tick();
  assert.equal(h.root.textContent.trim(), "");

  resolve = await tapHeld();
  h.view.open("b");
  await tick();
  assert.equal(newer(h), null);
  resolve(late);
  await tick();
  assert.equal(h.text(".pg-title"), "B");

  resolve = await tapHeld();
  h.$(".pg-refresh").click();
  assert.equal(newer(h), null);
  resolve(late);
  await tick();
  assert.equal(h.text(".pg-refresh"), "Running…");
  assert.equal(h.text(".pg-title"), "Usage, last 7 days");
  h.pending.get("POST /api/pages/usage/run").resolve(page({ title: "Mine", ran_at: ago(-1) }));
  await tick();
  assert.equal(h.text(".pg-title"), "Mine");
  assert.equal(newer(h), null);
});

test("the tap's answer older than the page on screen is dropped", async () => {
  let answer = page();
  const h = harness({ "GET /api/pages/usage": () => answer });
  h.view.open("usage");
  await tick();
  h.view.listed([row({ ran_at: ago(0) })]);
  answer = page({ title: "Older", ran_at: ago(30) });
  h.$(".pg-newer button").click();
  await tick();
  assert.equal(h.text(".pg-title"), "Usage, last 7 days");
  assert.equal(newer(h), "new result, tap to see");
});

test("the tap brings a failed run's line into view: the view goes to its top; a good result keeps the place", async () => {
  for (const [stored, place] of [
    [page({ state: "failed", error: { message: "boom", line: 4, at: ago(0) } }), 0],
    [page({ ran_at: ago(0) }), 300],
  ]) {
    let answer = page();
    const h = harness({ "GET /api/pages/usage": () => answer });
    h.view.open("usage");
    await tick();
    let top = 300; // the test DOM has no layout: the place alone
    Object.defineProperty(h.root, "scrollTop", { configurable: true, get: () => top, set: (value) => { top = value; } });
    h.view.listed([row(stored.state === "failed" ? { state: "failed", failed_at: ago(0) } : { ran_at: ago(0) })]);
    assert.equal(top, 300, "the line moves nothing");
    answer = stored;
    h.$(".pg-newer button").click();
    await tick();
    assert.equal(newer(h), null);
    assert.equal(top, place, stored.state);
  }
});

test("my own Refresh that fails keeps the place", async () => {
  const h = harness({ "GET /api/pages/usage": page(),
                      "POST /api/pages/usage/run": page({ state: "failed", error: { message: "boom", line: 4, at: ago(0) } }) });
  h.view.open("usage");
  await tick();
  let top = 300;
  Object.defineProperty(h.root, "scrollTop", { configurable: true, get: () => top, set: (value) => { top = value; } });
  h.$(".pg-refresh").click();
  await tick();
  assert.ok(h.$(".pg-failed"));
  assert.equal(top, 300);
});
