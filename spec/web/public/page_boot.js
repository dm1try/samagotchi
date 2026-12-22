// The main page booted whole (index.html + app.js) in happy-dom, for
// viewer_boot.test.js: run as its own process (`node page_boot.js JSON`,
// JSON {can: [...], kind, hash, pinned, mine}: the hash it boots at, #/s/SID by default; +pinned+ the
// grant's session stamp, a participant's by default; +mine+ the running turn is the pinned viewer's own), since app.js is the page's top-level module and
// would leave its globals, listeners and timers in the suite's one process.
// chi web is faked: fetch answers by route (the session show has a running
// turn, a question, a participant's finished turn and a revisable
// answer), EventSource records its URL and never opens. Prints one JSON
// line: {requests: ["GET /api/…"], streams: ["/api/…"], controls: {name:
// "absent" | "hidden" | "shown"}, placeholder: the composer's, barWords: the
// participant bar's right-hand lines, pages: how many presences reported,
// errors: [...]}. A bundle declares a
// text panel on the session bar (GET …/context's panels) and a participant
// bar line (a grant's show's panels: chi web serves them only there); the
// participants bundle's view panel is the Participants chip.
import { readFileSync } from "node:fs";
import { fileURLToPath } from "node:url";
import { Window } from "happy-dom";

const args = JSON.parse(process.argv[2] || "{}");
const PUBLIC = fileURLToPath(new URL("../../../lib/samagotchi/web/public/", import.meta.url));
const SID = "11111111-1111-4111-8111-111111111111";
const errors = [];
const requests = [];
const pages = new Set(); // the ids presence was reported under
const streams = [];

const window = new Window({
  url: `http://127.0.0.1:4567/${args.hash || `#/s/${SID}`}`,
  width: 1280,
  height: 900,
  settings: { disableJavaScriptFileLoading: true, disableJavaScriptEvaluation: true, disableCSSFileLoading: true },
});
const html = readFileSync(`${PUBLIC}index.html`, "utf8").replace(/<script type="module"[^>]*><\/script>/, "");
window.document.write(html);
const body = window.document.body;
const stamp = { "data-version": "0.0.0", "data-annotate-presets": "[]", "data-working-set": "1", "data-reload-check": "1",
                "data-viewer-kind": args.kind || "owner", "data-viewer-can": (args.can || []).join(" ") };
// A participant's page opens their grant's session (App#participant_index_data):
// the stamp is data, apart from the kind (the kind-flip test sets each alone).
const pinned = args.pinned ?? args.kind === "participant";
if (pinned) Object.assign(stamp, { "data-session": SID, "data-session-title": "Fix the install notes" });
for (const [key, value] of Object.entries(stamp)) body.setAttribute(key, value);

// The page's globals: happy-dom's window's, where the process has none.
for (const key of Object.getOwnPropertyNames(window)) {
  if (key in globalThis) continue;
  try { globalThis[key] = window[key]; } catch (_) {}
}
for (const key of ["window", "document", "location", "history", "navigator", "localStorage", "sessionStorage", "CSS",
  "getComputedStyle", "requestAnimationFrame", "cancelAnimationFrame", "matchMedia", "MutationObserver", "CustomEvent",
  "Event", "KeyboardEvent", "getSelection", "Node", "HTMLElement", "Element", "DocumentFragment", "DOMParser"]) {
  try { globalThis[key] = key === "window" ? window : window[key]; } catch (_) {}
}
globalThis.ResizeObserver = class { observe() {} unobserve() {} disconnect() {} };
globalThis.IntersectionObserver = class { observe() {} unobserve() {} disconnect() {} };
window.HTMLElement.prototype.animate ??= () => ({ finished: Promise.resolve(), cancel() {}, playState: "finished" });
window.HTMLElement.prototype.scrollIntoView ??= () => {};
globalThis.confirm = () => false;
globalThis.alert = () => {};
window.confirm = globalThis.confirm;
window.alert = globalThis.alert;
process.on("uncaughtException", (e) => errors.push(String(e?.stack || e)));
process.on("unhandledRejection", (e) => errors.push(String(e?.stack || e)));

const AT = "2026-11-13T12:00:00Z";
// Two drawn turns from the shared scenario (a step text, a tool row, the
// answer): the owner's, and the same as a participant's whose answer
// holds a fenced block a bundle's renderer would draw.
const scenario = JSON.parse(readFileSync(fileURLToPath(new URL("../../shared/turn_drawings/tools_answer.json", import.meta.url)), "utf8")).show;
const REVIEW = "turn-participant";
const reviewed = (value, id = REVIEW) => JSON.parse(JSON.stringify(value).replaceAll("turn-tools", id));
// A participant's turn as +id+: their prompt, and an answer with a fenced block.
function participantTurn(id) {
  const messages = reviewed(scenario.messages, id).map((m, i) => (i === 0
    ? { ...m, author: "p:p_0123abcd", author_name: "Alex", participant_mode: "pair" }
    : m.content === "It says alpha, beta." ? { ...m, content: "It says:\n\n```mermaid\ngraph TD; A-->B\n```",
                                               html: '<p>It says:</p><pre data-lang="mermaid"><code>graph TD; A--&gt;B</code></pre>' } : m));
  const drawing = reviewed(scenario.turn_drawings["turn-tools"], id);
  drawing.events.at(-1).text = "It says:\n\n```mermaid\ngraph TD; A-->B\n```";
  return { messages, drawings: { [id]: drawing } };
}
// +mine+: a second turn of theirs after it, so the first is an ended answer
// of theirs with only their own turns after it (their Revise; the newest
// opening counts as the running turn's).
const turns = [participantTurn(REVIEW), ...(args.mine ? [participantTurn(`${REVIEW}-2`)] : [])];
// A bundle's declared panels (Web::PluginPanelRows' rows).
const SESSION_PANELS = [{ key: "panel:boot/notes", bundle: "boot", name: "notes", slot: "session_bar", label: "notes", title: "Notes",
                          blocks: [{ type: "text", html: "<p>Read the notes first.</p>" }] },
                        // The participants bundle's view panel: the Participants chip.
                        { key: "panel:participants/share", bundle: "participants", name: "share", slot: "session_bar",
                          label: "participants · invite", title: "Participants", view: "/participants", version: "0.3.0",
                          tip: "Invite someone into this session", dot: null, dot_until: null, state: "ok", rev: 1 }];
const BAR_PANELS = [{ key: "panel:boot/rules", bundle: "boot", name: "rules", slot: "participant_bar", label: null, title: null,
                      blocks: [{ type: "text", text: "the bundle's own words" }] }];
const show = {
  ...(pinned ? { panels: BAR_PANELS } : {}),
  session: { id: SID, status: "running", mode: "assist", model_name: "TestModel", working_directory: "/work", created_at: AT,
             updated_at: AT, bridge_up: true, worker_features: ["delivery", "revise", "verify", "task_stop", "participant_steer", "participant_revise"], owner: "worker",
             title: "Fix the install notes", first_preview: "look at a.txt",
             thinking: { level: "high", source: "session", own: "high" } },
  messages: [...scenario.messages, ...turns.flatMap((t) => t.messages)],
  turn_drawings: Object.assign({ ...scenario.turn_drawings }, ...turns.map((t) => t.drawings)),
  current_turn: { turn_id: "t3", prompt: "Now the changelog", status: "running", pending_question: null },
  // +mine+: the running turn is the pinned viewer's (an audience stream's turn_started).
  replay: [{ type: "turn_started", turn_id: "t3", prompt: "Now the changelog", origin: null,
             ...(args.mine ? { author: "p:p_0123abcd", author_name: "Alex", mine: true } : {}) }],
  queued: [], queued_commands: [], cards: [], init_tasks: [], history: [],
  commands: [{ name: "/help", description: "Help" }, { name: "/model", description: "Model" }],
  pending_question: { id: "q1", status: "pending", question: "Which file?", options: ["README.md", "CHANGELOG.md"] },
  continue_offer: null, recap: null, saved_recap: null,
  capabilities: { display: true, editor: false }, editor_url: null,
  // A grant's show names who they are (id, name, client id, usage); the owner's none.
  viewer: { kind: args.kind || "owner", can: args.can || [],
            ...(pinned ? { id: "p_0123abcd", name: "Alex", client_id: "participant:p_0123abcd", mode: "pair",
                           usage: { spent: 0.1, cap: 2, expires_at: "2026-11-20T12:00:00Z" } } : { id: null, name: null }) },
  last_event_seq: 1, last_event_id: "1-1",
  timing: { turn_records: [], tool_records: [], turn_count: 2, active_turn: { id: "t3", started_at: AT }, active_tools: [] },
};
const PAGE = { name: "usage", title: "Usage", state: "ok", ran_at: AT, duration_ms: 800, changed: false,
               changed_after_failure: false, script_changed_at: AT, error: null, blocks: [{ type: "text", text: "x" }] };
const ANSWERS = [
  [/^\/api\/pages$/, () => ({ pages: [{ name: "usage", title: "Usage", state: "ok", ran_at: AT, failed_at: null, changed: false, error_line: null }] })],
  [/^\/api\/pages\/[^/]+$/, () => PAGE],
  [/^\/api\/sessions\/[^/]+$/, () => show],
  // GET /api/sessions answers the list itself (data.js listSessions).
  [/^\/api\/sessions$/, () => [{ ...show.session }]],
  [/^\/api\/models$/, () => ({ models: [], default: "TestModel" })],
  [/^\/api\/history$/, () => ({ entries: [] })],
  [/^\/api\/push$/, () => ({ enabled: false })],
  [/^\/api\/block_renderers$/, () => ({ renderers: [] })],
  [/^\/api\/render$/, () => ({ html: "<p>x</p>" })],
  [/\/context$/, () => ({ items: [], panels: SESSION_PANELS })],
  [/\/participants$/, () => ({ participants: [] })],
  [/\/working_set$/, () => ({ items: [] })],
  [/\/prompt_history$/, () => ({ entries: ["mine"] })],
];
function answer(path) {
  const found = ANSWERS.find(([pattern]) => pattern.test(path));
  return found ? found[1]() : {};
}
globalThis.fetch = window.fetch = async (input, init = {}) => {
  const url = new URL(String(input?.url || input), "http://127.0.0.1:4567");
  requests.push(`${(init.method || "GET").toUpperCase()} ${url.pathname}`);
  if (url.pathname === "/api/push/presence") pages.add(JSON.parse(init.body).page);
  const json = answer(url.pathname);
  return new window.Response(JSON.stringify(json), { status: 200, headers: { "Content-Type": "application/json" } });
};
class FakeEventSource {
  constructor(url) {
    streams.push(String(url).replace(/\?.*$/, ""));
    this.url = url;
    this.readyState = 0;
  }

  addEventListener() {}
  removeEventListener() {}
  close() { this.readyState = 2; }
}
globalThis.EventSource = window.EventSource = FakeEventSource;

const settle = (ms) => new Promise((resolve) => setTimeout(resolve, ms));
try {
  await import(`${PUBLIC}app.js`);
} catch (e) {
  errors.push(String(e?.stack || e));
}
await settle(400);
// The owner's composer would take a typed "/" line here; open the step texts
// and the stage's rows so their reads (POST /api/render) are asked.
for (const step of window.document.querySelectorAll("details")) step.open = true;
await settle(200);

const doc = window.document;
// What the viewer sees of a control: no element, an element hidden (by
// itself or a parent), or shown.
function state(selector) {
  const els = [...doc.querySelectorAll(selector)];
  if (!els.length) return "absent";
  return els.some((el) => !el.closest("[hidden], [data-withheld]") && el.style.display !== "none") ? "shown" : "hidden";
}
const CONTROLS = {
  newBtn: "#newBtn", scope: "#scope", topStrip: "#topStrip", stripStatus: "#stripStatus", stripGrip: "#stripGrip",
  notifyBtn: "#notifyBtn", titleRenameBtn: "#titleRenameBtn", modelPick: "#modelPick", attachBtn: "#attachBtn",
  infoMoreBtn: "#infoMoreBtn", infoStopBtn: "#infoStopBtn", infoContinueBtn: "#infoContinueBtn",
  infoArchiveBtn: "#infoArchiveBtn", infoDeleteBtn: "#infoDeleteBtn",
  stopTurn: ".ts-cancel", questionCard: ".bubble.question, details.question",
  reviseBtn: ".revise-btn", settingsChip: ".settings-chip", pagesBtn: "#pagesBtn", composer: "#composer",
  // The bar's model name as a button (model_switch.js): the owner's, with the models list.
  modelSwitch: "[data-model-switch]",
  // A bundle's text panel's chip (plugin_panel.js), and the participants bundle's view panel's chip.
  panelChip: ".panel-chip:not([data-view])", participantsChip: ".panel-chip[data-view]",
};
const controls = Object.fromEntries(Object.entries(CONTROLS).map(([name, selector]) => [name, state(selector)]));
const placeholder = doc.querySelector("#prompt")?.placeholder ?? null;
const barWords = [...doc.querySelectorAll("#participantBar .pb-rules")].map((el) => el.textContent);
process.stdout.write(`${JSON.stringify({ requests: [...new Set(requests)].sort(), streams: [...new Set(streams)].sort(), controls, placeholder, barWords, pages: pages.size, errors })}\n`);
process.exit(0);
