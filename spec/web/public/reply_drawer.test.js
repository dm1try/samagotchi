import "./dom_shim.js";
import test from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { render } from "../../../lib/samagotchi/web/public/vendor/lit-html.js";
import { actionKey, createReplyDrawer, formValues, replyTemplate, shareData, SHOWN_ONCE } from "../../../lib/samagotchi/web/public/reply_drawer.js";

const elOf = (template) => {
  const div = document.createElement("div");
  render(template, div);
  return div;
};
const field = (over) => ({ type: "string", label: null, placeholder: null, help: null, required: false, max: null,
                           choices: null, value: null, ...over });
const ROWS = [
  { title: "Ann", note: "here now", sub: "a · b", dot: "on", state: null, group: null },
  { title: "Ben", note: "seen 3 h ago", sub: "c", dot: "off", state: "warn", group: null },
  { title: "Cy", note: null, sub: null, dot: null, state: null, group: null },
  { title: "Dee", note: "gone", sub: "d", dot: "off", state: null, group: "Ended" },
];
const SET = { label: "Limit", row: 0, command: "/x", values: { op: "limit", who: "a1" },
              ask: [field({ name: "n", type: "number", label: "Limit", value: 2 })] };
const DROP = { label: "Drop", row: 0, command: "/x", values: { op: "drop", who: "a1" }, confirm: "Drop Ann?" };
const ADD = { label: "Add", row: null, command: "/add", open: true, primary: true, values: {}, ask: [
  field({ name: "who", placeholder: "Who (Ann)", max: 5 }),
  field({ name: "acct", placeholder: "Account", help: "A help line." }),
  field({ name: "days", label: "Days", choices: [["1d", "1 day"], ["7d", "7 days"]], value: "7d" }),
  field({ name: "n", type: "number", label: "Limit", placeholder: "2" }),
] };
const REPLY = { title: "Things", body: null, warn: "Careful.", rows: ROWS, secret: null, actions: [SET, DROP, ADD] };

test("reply drawer: knows nothing of what its rows are", () => {
  const source = readFileSync(new URL("../../../lib/samagotchi/web/public/reply_drawer.js", import.meta.url), "utf8");
  // (Its class names are the panel's CSS of today: .pp-*, .pp-invite.)
  assert.doesNotMatch(source, /participant|grant/i);
});

test("reply drawer: the head, the body, the rows (dot on, off, none), a group folded, the warning, in order", () => {
  const el = elOf(replyTemplate({ ...REPLY, body: "Nobody yet." }, { before: "B4", after: "AF" }));
  assert.equal(el.querySelector(".ctx-pop-head strong").textContent, "Things");
  assert.equal(el.querySelector(".ctx-pop-head .ctx-pop-close").dataset.act, "close");
  assert.equal(el.querySelector(":scope > .ctx-pop-meta").textContent, "Nobody yet.");
  const rows = [...el.querySelectorAll(":scope > .pp-list > li.pp-row")];
  assert.deepEqual(rows.map((r) => r.querySelector("b").textContent), ["Ann", "Ben", "Cy"]);
  assert.equal(rows[0].querySelector(".pp-dot").className, "pp-dot present");
  assert.equal(rows[1].querySelector(".pp-dot").className, "pp-dot");
  assert.ok(rows[2].querySelector(".pp-dot") === null, "a null dot draws no mark");
  assert.equal(rows[0].querySelector(".pp-state").textContent, "here now");
  assert.equal(rows[0].querySelector(".pp-meta").className, "pp-meta");
  assert.equal(rows[1].querySelector(".pp-meta").className, "pp-meta pp-capped", "warn: the whole line");
  assert.equal(rows[1].querySelector(".pp-meta").textContent, "c");
  assert.equal(el.querySelector("details.pp-ended summary").textContent, "Ended (1)");
  assert.ok(el.querySelector("details.pp-ended li.pp-row.ended"));
  assert.equal(el.querySelector(".pp-warning").getAttribute("role"), "note");
  const text = el.textContent;
  for (const [a, b] of [["B4", "Nobody yet."], ["Nobody yet.", "Ann"], ["Ann", "Ended (1)"], ["Ended (1)", "Careful."], ["Careful.", "AF"]]) {
    assert.ok(text.indexOf(a) < text.indexOf(b), `${a} before ${b}`);
  }
  assert.equal(replyTemplate(REPLY, { title: "Lent" }).values.length > 0, true);
  assert.equal(elOf(replyTemplate(REPLY, { title: "Lent" })).querySelector("strong").textContent, "Lent");
});

test("reply drawer: body_html and warn_html are drawn as markup", () => {
  const el = elOf(replyTemplate({ ...REPLY, body_html: "<b>bold</b>", warn_html: "<i>it</i>" }));
  assert.equal(el.querySelector(".ctx-pop-meta b").textContent, "bold");
  assert.equal(el.querySelector(".pp-warning i").textContent, "it");
});

test("reply drawer: the error line hides when empty and says the words", () => {
  assert.equal(elOf(replyTemplate(REPLY)).querySelector(".ctx-pop-error").hidden, true);
  const el = elOf(replyTemplate(REPLY, { error: "No." }));
  assert.equal(el.querySelector(".ctx-pop-error").textContent, "No.");
  assert.equal(el.querySelector(".ctx-pop-error").getAttribute("role"), "alert");
});

test("reply drawer: a row's buttons are named by their label and the row; one that asks first is in the danger look", () => {
  const el = elOf(replyTemplate(REPLY));
  const buttons = [...el.querySelectorAll(".pp-row .pp-actions button")];
  assert.deepEqual(buttons.map((b) => b.getAttribute("aria-label")), ["Limit Ann", "Drop Ann"]);
  assert.deepEqual(buttons.map((b) => b.className), ["", "pp-revoke"]);
  assert.deepEqual(buttons.map((b) => b.dataset.act), ["a0", "a1"]);
});

test("reply drawer: an open action is a form laid out by its fields: unlabelled on rows, labelled ones with the submit", () => {
  const form = elOf(replyTemplate(REPLY)).querySelector("form.pp-invite");
  assert.equal(form.dataset.action, "2");
  const rows = [...form.querySelectorAll(":scope > .pp-invite-row")];
  assert.equal(rows.length, 3);
  assert.equal(rows[0].querySelector("input").getAttribute("aria-label"), "Who (Ann)");
  assert.equal(rows[0].querySelector("input").hasAttribute("maxlength"), false, "max is the server's check (it counts characters)");
  assert.equal(form.querySelector(".pp-bind-note").textContent, "A help line.");
  assert.ok(rows[1].nextElementSibling.classList.contains("pp-bind-note"), "the help under its field");
  const last = rows[2];
  assert.deepEqual([...last.querySelectorAll("label")].map((l) => l.textContent.trim().split(/\s/)[0]), ["Days", "Limit"]);
  assert.equal(last.querySelector("label .select-wrap select").value, "7d");
  assert.equal(last.querySelector("label input").getAttribute("inputmode"), "decimal");
  assert.equal(last.lastElementChild.className, "pp-invite-btn");
  assert.equal(last.lastElementChild.textContent, "Add");
  assert.equal(elOf(replyTemplate(REPLY, { busy: true })).querySelector(".pp-invite-btn").disabled, true);
});

test("reply drawer: inputs are named by their place, text, with autocomplete off", () => {
  const form = elOf(replyTemplate(REPLY)).querySelector("form.pp-invite");
  assert.deepEqual([...form.querySelectorAll("input, select")].map((f) => f.name), ["chi-f0", "chi-f1", "chi-f2", "chi-f3"]);
  for (const input of form.querySelectorAll("input")) {
    assert.equal(input.type, "text");
    assert.equal(input.getAttribute("autocomplete"), "off");
  }
});

test("reply drawer: a row's asking action opens in place as one line with Set, the value filled in", () => {
  const el = elOf(replyTemplate(REPLY, { openFor: actionKey(SET) }));
  const form = el.querySelector(".pp-row .pp-cap-form");
  assert.equal(form.dataset.action, "0");
  assert.equal(form.querySelector("input").value, "2");
  assert.equal(form.querySelector("input").getAttribute("aria-label"), "Limit");
  assert.equal(form.querySelector("button[type=submit]").textContent, "Set");
  assert.ok(form.nextElementSibling.classList.contains("pp-revoke"), "Drop stays after it");
});

test("reply drawer: an error's field is outlined in the form it was about only", () => {
  const ui = { error: "x", field: { action: actionKey(ADD), name: "n" } };
  const el = elOf(replyTemplate(REPLY, ui));
  assert.deepEqual([...el.querySelectorAll("[aria-invalid=true]")].map((i) => i.name), ["chi-f3"]);
  const other = elOf(replyTemplate(REPLY, { ...ui, field: { action: actionKey(SET), name: "n" } }));
  assert.equal(other.querySelectorAll("[aria-invalid=true]").length, 0);
});

test("reply drawer: a secret: its note, a read-only value with Copy (Copied ✓), Share… on a phone, its QR", () => {
  const reply = { ...REPLY, warn: "W", secret: { text: "https://x/t", note: "Shown once.", qr_svg: "<svg id=q></svg>" },
                  actions: [{ label: "Another", row: null, command: "/x", values: {} }] };
  const el = elOf(replyTemplate(reply, { copied: true, canShare: true }));
  const done = el.querySelector(".pp-invite-done");
  assert.equal(done.querySelector(".ctx-pop-meta").textContent, "Shown once.");
  assert.equal(done.querySelector(".pp-link input").value, "https://x/t");
  assert.ok(done.querySelector(".pp-link input").hasAttribute("readonly"));
  assert.equal(done.querySelector("[data-act=copy]").textContent, "Copied ✓");
  assert.ok(done.querySelector("[data-act=share]"));
  assert.ok(done.querySelector(".pp-qr svg"));
  assert.ok(el.innerHTML.indexOf("pp-warning") < el.innerHTML.indexOf("pp-invite-done"), "the warning before the note");
  assert.equal(el.querySelector(".ctx-pop-actions.pp-foot button").textContent, "Another");
  assert.ok(elOf(replyTemplate(reply)).querySelector("[data-act=share]") === null);
});

test("reply drawer: a form's values by place: text as typed (trimmed), numbers too, empties left out, required; the rest is the server's", () => {
  const form = elOf(replyTemplate(REPLY)).querySelector("form.pp-invite");
  form.elements["chi-f0"].value = " Ann ";
  form.elements["chi-f3"].value = "2.5";
  assert.deepEqual(formValues(ADD, form), { values: { who: "Ann", days: "7d", n: "2.5" } });
  // Commands::Params coerces and checks these: +2, 1e3 and a big integer as the server reads them; a $ or a long name
  // comes back as its error, naming the field.
  for (const typed of ["+2", "1e3", "12345678901234567890", "$3"]) {
    form.elements["chi-f3"].value = typed;
    assert.deepEqual(formValues(ADD, form).values.n, typed);
  }
  form.elements["chi-f3"].value = "";
  form.elements["chi-f0"].value = "Annabel";
  assert.deepEqual(formValues(ADD, form), { values: { who: "Annabel", days: "7d" } });
  const must = { ...ADD, ask: [field({ name: "who", placeholder: "Who", required: true })] };
  const one = elOf(replyTemplate({ ...REPLY, actions: [must] })).querySelector("form");
  assert.deepEqual(formValues(must, one), { error: "Who: needed.", name: "who" });
});

// The drawer on the shim's document, in a stub shell.
function drawerOn({ onAction, win = {} } = {}) {
  const pop = document.createElement("div");
  document.body.append(pop);
  let open = true;
  const calls = [];
  const shell = { pop, isOpen: () => open, replace: () => {} };
  const drawer = createReplyDrawer({
    shell, win: { navigator: {}, confirm: () => true, ...win },
    onAction: onAction || (async (action, values) => { calls.push([action.command, values]); return { reply: REPLY }; }),
  });
  return { drawer, pop, calls, close: () => { open = false; }, done: () => pop.remove() };
}
const tick = () => new Promise((resolve) => setTimeout(resolve, 0));

test("reply drawer: Set sends the action's values with the asked ones as typed; the server's error names the bad one", async () => {
  const d = drawerOn({ onAction: async (action, values) => {
    d.calls.push([action.command, values]);
    return values.n === "$5" ? { error: "n: a number, like 2 or 2.50", field: "n" } : { reply: REPLY };
  } });
  d.drawer.draw(REPLY);
  await d.drawer.act("a0");
  const form = d.pop.querySelector(".pp-cap-form");
  assert.equal(document.activeElement, form.querySelector("input"), "its field takes the focus");
  form.elements["chi-f0"].value = "$5";
  await d.drawer.submit(form);
  assert.equal(d.pop.querySelector(".ctx-pop-error").textContent, "n: a number, like 2 or 2.50");
  assert.equal(d.pop.querySelector(".pp-cap-form input").getAttribute("aria-invalid"), "true");
  d.pop.querySelector(".pp-cap-form input").value = "5";
  await d.drawer.submit(d.pop.querySelector(".pp-cap-form"));
  assert.deepEqual(d.calls, [["/x", { op: "limit", who: "a1", n: "$5" }], ["/x", { op: "limit", who: "a1", n: "5" }]]);
  assert.ok(d.pop.querySelector(".pp-cap-form") === null, "answered: closed");
  assert.equal(d.pop.querySelector(".ctx-pop-error").hidden, true);
  d.done();
});

test("reply drawer: an action with confirm asks first; a No sends nothing", async () => {
  const asked = [];
  let yes = false;
  const d = drawerOn({ win: { confirm: (text) => { asked.push(text); return yes; } } });
  d.drawer.draw(REPLY);
  await d.drawer.act("a1");
  assert.deepEqual([asked, d.calls], [["Drop Ann?"], []]);
  yes = true;
  await d.drawer.act("a1");
  assert.deepEqual(d.calls, [["/x", { op: "drop", who: "a1" }]]);
  d.done();
});

test("reply drawer: a form whose action asks first (confirm with ask) asks at its submit; a No sends nothing", async () => {
  const asked = [];
  let yes = false;
  const d = drawerOn({ win: { confirm: (text) => { asked.push(text); return yes; } } });
  const wipe = { ...SET, label: "Wipe", confirm: "Wipe Ann's limit?" };
  d.drawer.draw({ ...REPLY, actions: [wipe] });
  await d.drawer.act("a0");
  assert.deepEqual(asked, [], "opening the form asks nothing yet");
  d.pop.querySelector(".pp-cap-form input").value = "3";
  await d.drawer.submit(d.pop.querySelector(".pp-cap-form"));
  assert.deepEqual([asked, d.calls], [["Wipe Ann's limit?"], []]);
  yes = true;
  await d.drawer.submit(d.pop.querySelector(".pp-cap-form"));
  assert.deepEqual(d.calls, [["/x", { op: "limit", who: "a1", n: "3" }]]);
  d.done();
});

test("reply drawer: an open in-place form survives a new reply; the answer's error outlines the named field", async () => {
  const d = drawerOn({ onAction: async () => ({ error: "Too big.", field: "zzz" }) });
  d.drawer.draw(REPLY);
  await d.drawer.act("a0");
  d.pop.querySelector(".pp-cap-form input").value = "9";
  d.drawer.draw({ ...REPLY, rows: [{ ...ROWS[0], note: "seen just now" }, ...ROWS.slice(1)] });
  assert.ok(d.pop.querySelector(".pp-cap-form"), "still open");
  assert.equal(d.pop.querySelector(".pp-cap-form input").value, "9", "the typed value stays");
  await d.drawer.submit(d.pop.querySelector(".pp-cap-form"));
  assert.equal(d.pop.querySelector(".ctx-pop-error").textContent, "Too big.");
  assert.equal(d.pop.querySelector(".pp-cap-form input").getAttribute("aria-invalid"), "true", "its only field");
  d.done();
});

test("reply drawer: a field's description is behind an ⓘ: its title, a tap shows it under the field, another hides it", async () => {
  const add = { ...ADD, ask: [field({ name: "who", placeholder: "Who", description: "The person to add." }),
                              field({ name: "acct", placeholder: "Account", help: "A help line." }),
                              field({ name: "n", type: "number", label: "Limit", description: "At most this many." })] };
  const d = drawerOn();
  d.drawer.draw({ ...REPLY, rows: [], actions: [add] });
  const infos = () => [...d.pop.querySelectorAll("form.pp-invite .field-info")];
  assert.equal(infos().length, 2, "none for the field with no description");
  const [who, limit] = infos();
  assert.equal(who.type, "button", "never a submit");
  assert.equal(who.getAttribute("title"), "The person to add.");
  assert.equal(who.getAttribute("aria-label"), "About Who");
  assert.equal(who.getAttribute("aria-expanded"), "false");
  assert.equal(limit.getAttribute("aria-label"), "About Limit");
  assert.equal(who.previousElementSibling.name, "chi-f0", "right after its control");
  assert.equal(limit.previousElementSibling.tagName, "LABEL", "after its label, not inside it");
  const notes = () => [...d.pop.querySelectorAll("form.pp-invite .pp-bind-note")].map((n) => n.textContent);
  assert.deepEqual(notes(), ["A help line."], "no note until a tap");
  await d.drawer.act(who.dataset.act);
  assert.equal(infos()[0].getAttribute("aria-expanded"), "true");
  assert.deepEqual(notes(), ["The person to add.", "A help line."]);
  const rows = [...d.pop.querySelectorAll("form.pp-invite > .pp-invite-row")];
  assert.equal(rows[0].nextElementSibling.textContent, "The person to add.", "under its field's row");
  await d.drawer.act(limit.dataset.act);
  assert.equal(d.pop.querySelector("form.pp-invite").lastElementChild.textContent, "At most this many.", "under the last row");
  await d.drawer.act(who.dataset.act);
  assert.equal(infos()[0].getAttribute("aria-expanded"), "false");
  assert.deepEqual(notes(), ["A help line.", "At most this many."]);
  d.drawer.reset();
  d.drawer.draw({ ...REPLY, rows: [], actions: [add] });
  assert.deepEqual(notes(), ["A help line."], "a closed panel forgets what was shown");
  d.done();
});

test("reply drawer: the one-line form's ⓘ shows its description under the line", async () => {
  const set = { ...SET, ask: [field({ name: "n", type: "number", label: "Limit", value: 2, description: "Turns a day." })] };
  const d = drawerOn();
  d.drawer.draw({ ...REPLY, actions: [set] });
  await d.drawer.act("a0");
  const form = () => d.pop.querySelector(".pp-cap-form");
  const info = form().querySelector(".field-info");
  assert.equal(info.getAttribute("title"), "Turns a day.");
  assert.equal(info.getAttribute("aria-expanded"), "false");
  assert.equal(info.previousElementSibling.name, "chi-f0");
  assert.ok(form().querySelector(".pp-bind-note") === null);
  await d.drawer.act(info.dataset.act);
  assert.ok(form(), "the form stays open");
  assert.equal(form().querySelector(".field-info").getAttribute("aria-expanded"), "true");
  assert.equal(form().lastElementChild.textContent, "Turns a day.", "after Set: under the line");
  await d.drawer.act(info.dataset.act);
  assert.ok(form().querySelector(".pp-bind-note") === null);
  // Without a description: what it drew before, no ⓘ.
  const plain = elOf(replyTemplate(REPLY, { openFor: actionKey(SET) })).querySelector(".pp-cap-form");
  assert.ok(plain.querySelector(".field-info") === null);
  assert.ok(plain.querySelector(".pp-bind-note") === null);
  d.done();
});

test("reply drawer: an answer after the shell closed, or one the caller dropped, draws nothing", async () => {
  let settle;
  const d = drawerOn({ onAction: () => new Promise((resolve) => { settle = resolve; }) });
  d.drawer.draw(REPLY);
  const form = d.pop.querySelector("form.pp-invite");
  form.elements["chi-f0"].value = "Ann";
  const sent = d.drawer.submit(form);
  assert.equal(d.pop.querySelector(".pp-invite-btn").disabled, true, "busy");
  d.close();
  d.drawer.reset();
  settle({ error: "late" });
  await sent;
  assert.equal(d.pop.querySelector(".ctx-pop-error").textContent, "");
  d.done();
});

test("reply drawer: Copy marks Copied until another value; a failed copy says so", async () => {
  const toasts = [];
  const copied = [];
  const pop = document.createElement("div");
  const shell = { pop, isOpen: () => true };
  let fail = false;
  const drawer = createReplyDrawer({ shell, onAction: async () => null, toast: (t) => toasts.push(t),
    win: { navigator: { clipboard: { writeText: async (t) => { if (fail) throw new Error("no"); copied.push(t); } } } } });
  const withSecret = (text) => ({ ...REPLY, secret: { text, note: null } });
  drawer.draw(withSecret("v1"));
  await drawer.act("copy");
  assert.deepEqual(copied, ["v1"]);
  assert.equal(pop.querySelector("[data-act=copy]").textContent, "Copied ✓");
  drawer.draw(withSecret("v2"));
  assert.equal(pop.querySelector("[data-act=copy]").textContent, "Copy");
  fail = true;
  await drawer.act("copy");
  assert.deepEqual(toasts, ["Couldn't copy: select the link and copy it"]);
});

test("reply drawer: an email field gets the email keyboard, no capitals, no spelling marks; others don't", () => {
  const ask = [field({ name: "who", placeholder: "Who" }), field({ name: "acct", input: "email", placeholder: "Account" })];
  const form = elOf(replyTemplate({ ...REPLY, actions: [{ ...ADD, ask }] })).querySelector("form");
  const [plain, email] = form.querySelectorAll("input");
  assert.deepEqual(["inputmode", "autocapitalize", "spellcheck"].map((a) => email.getAttribute(a)), ["email", "off", "false"]);
  assert.deepEqual(["inputmode", "autocapitalize", "spellcheck"].map((a) => plain.getAttribute(a)), [null, null, null]);
  assert.equal(email.type, "text");
});

test("reply drawer: a secret's label names its field and its share sheet; a link is the url, else the text", async () => {
  const labelled = elOf(replyTemplate({ ...REPLY, secret: { text: "https://x/t", label: "Ann's link" } }));
  assert.equal(labelled.querySelector(".pp-link input").getAttribute("aria-label"), "Ann's link");
  const bare = elOf(replyTemplate({ ...REPLY, secret: { text: "code-1" } }));
  assert.equal(bare.querySelector(".pp-link input").getAttribute("aria-label"), SHOWN_ONCE);
  assert.deepEqual(shareData({ text: "https://x/t", label: "Ann's link" }, "Things"), { title: "Ann's link", text: "Ann's link", url: "https://x/t" });
  assert.deepEqual(shareData({ text: "code-1", label: "Ann's code" }, "Things"), { title: "Ann's code", text: "code-1" });
  assert.deepEqual(shareData({ text: "http://y/" }, "Things"), { title: "Things", url: "http://y/" });
  assert.deepEqual(shareData({ text: "javascript:x", label: "L" }, "Things"), { title: "L", text: "javascript:x" });
  const shared = [];
  const pop = document.createElement("div");
  const drawer = createReplyDrawer({ shell: { pop, isOpen: () => true }, onAction: async () => null,
    win: { navigator: { share: async (data) => { shared.push(data); } } } });
  drawer.draw({ ...REPLY, secret: { text: "https://x/t", label: "Ann's link" } }, { title: "Lent" });
  await drawer.act("share");
  assert.deepEqual(shared, [{ title: "Ann's link", text: "Ann's link", url: "https://x/t" }]);
});

test("reply drawer: a row's buttons carry no tooltip: their name is the label and the row", () => {
  const el = elOf(replyTemplate(REPLY));
  for (const b of el.querySelectorAll(".pp-row .pp-actions button")) assert.ok(!b.hasAttribute("title"), b.textContent);
});
