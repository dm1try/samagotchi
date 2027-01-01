// One isolated chi for the e2e suite: a temp HOME / XDG_CONFIG_HOME /
// XDG_STATE_HOME, the scripted fake OpenAI server (fake_openai.py, mode
// "script") as hosts.main, and `bin/chi web` on a free port. stop() kills
// the web server, every session worker and the fake, then removes the dirs,
// and throws if a process under the temp root survives.
import { execFileSync, spawn } from "node:child_process";
import { randomUUID } from "node:crypto";
import fs from "node:fs";
import net from "node:net";
import os from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";

// First, before anything can run git: `npm run e2e` under `git rebase --exec`,
// `bisect run` or a hook inherits GIT_DIR and the like, and every chi and tool
// the suite starts would. For this process and all it starts (the config and each
// worker load this file), from git's own list: what Samagotchi::GitEnv::VARS, which
// spec_helper clears, is checked against.
for (const name of execFileSync("git", ["rev-parse", "--local-env-vars"], { encoding: "utf8" }).split("\n")) {
  if (name) delete process.env[name];
}

const HERE = path.dirname(fileURLToPath(import.meta.url));
const CHECKOUT = path.resolve(HERE, "../../..");
export const SCRIPTS = path.join(HERE, "scripts");

// The rule the approval scenario trips (scripts/approval.json runs this command).
export const APPROVAL_COMMAND = "echo E2E_APPROVED";
// The file whose edit asks (scripts/edit.json writes it, then edits it).
export const EDIT_ASK_FILE = "e2e-settings.conf";

// @param extra YAML appended (a scenario's own settings: useTurnLimit)
// @param mainModels YAML for hosts.main.models (useHostModels), "" for none
// @param web YAML lines under web: (the proxy project's public_url)
function config(fakePort, extra = "", mainModels = "", web = "") {
  return `default:
  model: fake-script
hosts:
  main:
    url: http://127.0.0.1:${fakePort}/v1
    api: openai
${mainModels ? `    models:\n${mainModels.replace(/^/gm, "      ")}\n` : ""}retry:
  max: 0
recap: false
update:
  notify: off
bundles:
  check-in:
    after: 3
    every: 100
web:
  markdown: true
${web}guardrails:
  rules:
    - id: e2e-ask
      tool: shell
      command: '${APPROVAL_COMMAND}'
      verdict: ask
      reason: the e2e approval scenario
    - id: e2e-edit-ask
      tool: edit
      path: '**/${EDIT_ASK_FILE}'
      verdict: ask
      reason: the e2e edit preview scenario
${extra}`;
}

export function freePort() {
  return new Promise((resolve, reject) => {
    const srv = net.createServer();
    srv.unref();
    srv.on("error", reject);
    srv.listen(0, "127.0.0.1", () => {
      const { port } = srv.address();
      srv.close(() => resolve(port));
    });
  });
}

// headers(): the request's headers, asked at each try (chi web's token,
// once its file is there).
async function waitFor(url, what, proc, timeoutMs = 20000, headers = () => ({})) {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    if (proc.exitCode !== null) throw new Error(`${what} exited (${proc.exitCode}) before it answered ${url}`);
    try {
      const res = await fetch(url, { headers: headers() });
      if (res.ok) return;
    } catch { /* not up yet */ }
    await new Promise((r) => setTimeout(r, 100));
  }
  throw new Error(`${what} did not answer ${url} within ${timeoutMs} ms`);
}

// Every process whose command line names the temp root: the fake server and
// the session workers (run_session_loop(..., state_dir: "<root>/state/...")).
function pidsUnder(root) {
  try {
    return execFileSync("pgrep", ["-f", root], { encoding: "utf8" }).split("\n").filter(Boolean).map(Number)
      .filter((pid) => pid !== process.pid);
  } catch {
    return []; // pgrep exits 1 when nothing matches
  }
}

function signal(pid, sig) {
  try { process.kill(pid, sig); } catch { /* already gone */ }
}

async function settle(check, timeoutMs) {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    if (check()) return true;
    await new Promise((r) => setTimeout(r, 100));
  }
  return check();
}

// This machine's private IPv4 address (RFC 1918) on an interface that is
// up, as chi web's `lan` looks for one; null when there is none (a CI
// runner may have only a public one): the lan project's chi web is then on
// loopback only, its LAN tests skip (playwright.config.js).
export function privateIPv4() {
  const skipped = /^(utun|bridge|docker|vboxnet|vmnet|llw)/;
  for (const [name, addrs] of Object.entries(os.networkInterfaces())) {
    if (skipped.test(name)) continue;
    for (const a of addrs || []) {
      if (a.family !== "IPv4" || a.internal) continue;
      if (/^(10\.|192\.168\.|172\.(1[6-9]|2\d|3[01])\.)/.test(a.address)) return a.address;
    }
  }
  return null;
}

// @param lan chi web with --web-host lan: env.lanURL is its LAN address
//   and env.tokenPath its access token's file (asked on the loopback
//   baseURL too)
// @param installed the newest chi chi web believes installed
//   (SAMAGOTCHI_INSTALLED_VERSION; null: what really is)
// @param proxy chi web behind support/pod_proxy.rb (web.public_url, the
//   owner owner@pod.test by X-Forwarded-Email): env.publicURL is its https
//   origin, env.tokenPath its access token's file (asked on loopback too)
export async function startEnv({ lan = false, installed = null, proxy = false } = {}) {
  const root = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), "chi-e2e-")));
  const dirs = {
    root,
    home: path.join(root, "home"),
    config: path.join(root, "home", ".config"),
    state: path.join(root, "state"),
    fake: path.join(root, "fake"),
    project: path.join(root, "project"),
  };
  for (const d of [path.join(dirs.config, "samagotchi"), dirs.state, dirs.fake, dirs.project]) fs.mkdirSync(d, { recursive: true });
  fs.writeFileSync(path.join(dirs.project, "README.md"), "# e2e project\n\nA file the scripted turns read.\n");
  fs.writeFileSync(path.join(dirs.fake, "mode"), "script\n");

  const env = { root, dirs, procs: [] };
  try {
    const fakePort = await freePort();
    env.fakePort = fakePort;
    fs.writeFileSync(path.join(dirs.config, "samagotchi", "config.yml"), config(fakePort));
    // No upstream: the error modes' /props and /models get a 404 here instead
    // of going to the smoke runs' LAN llama.cpp (unreachable on CI: each
    // probe stalled the turn's start).
    const fake = spawn("python3", [path.join(HERE, "fake_openai.py"), String(fakePort), dirs.fake, "none"],
      { stdio: ["ignore", "ignore", fs.openSync(path.join(root, "fake.log"), "a")] });
    env.procs.push(fake);
    await waitFor(`http://127.0.0.1:${fakePort}/v1/models`, "fake_openai.py", fake);

    // Nothing from the caller's chi settings leaks in (SAMAGOTCHI_WEB_PORT, …),
    // nor an agent's markers (a run from Claude Code would send as an agent),
    // nor the caller's Claude Code or Codex (their config folders, a Claude's
    // CLAUDE_CODE_* session): /claude's cards read and its start hook writes
    // the config folder, so it is the env's own (below).
    const agentMarkers = ["CLAUDECODE", "CODEX_THREAD_ID", "VIBE_SESSION", "AI_AGENT", "CLAUDE_CONFIG_DIR", "CODEX_HOME"];
    const childEnv = Object.fromEntries(Object.entries(process.env)
      .filter(([k]) => !k.startsWith("SAMAGOTCHI_") && !k.startsWith("CLAUDE_CODE_") && !agentMarkers.includes(k)));
    // A fake gh (support/fake_gh.sh) for the github-pr bundle's line links:
    // first on PATH, so no scenario reaches GitHub.
    const bin = path.join(root, "bin");
    fs.mkdirSync(bin);
    fs.copyFileSync(path.join(HERE, "fake_gh.sh"), path.join(bin, "gh"));
    fs.chmodSync(path.join(bin, "gh"), 0o755);
    Object.assign(childEnv, {
      PATH: `${bin}${path.delimiter}${process.env.PATH}`,
      HOME: dirs.home,
      CLAUDE_CONFIG_DIR: path.join(dirs.home, ".claude"),
      CODEX_HOME: path.join(dirs.home, ".codex"),
      XDG_CONFIG_HOME: dirs.config,
      XDG_STATE_HOME: dirs.state,
      SAMAGOTCHI_ENV: "test",
    });
    env.childEnv = childEnv;
    // The check-in bundle (installed like a user would), for its scenario;
    // after: 3 leaves the other scripts' turns alone.
    execFileSync(path.join(CHECKOUT, "bin", "chi"), ["bundle", "install", "check-in"],
      { cwd: dirs.project, env: childEnv, stdio: "ignore" });
    // loop-guard (shipped), for the thinking-loop scenario; its thinking watch
    // must leave every other script's turn alone.
    execFileSync(path.join(CHECKOUT, "bin", "chi"), ["bundle", "install", "loop-guard"],
      { cwd: dirs.project, env: childEnv, stdio: "ignore" });
    // participants (shipped, opt-in): the participant audience every worker
    // serves, and the invites, for lan.spec.js's participant tests.
    execFileSync(path.join(CHECKOUT, "bin", "chi"), ["bundle", "install", "participants"],
      { cwd: dirs.project, env: childEnv, stdio: "ignore" });
    // A test bundle whose plugin shows a warn card mid-turn (a read of
    // e2e-warn-card.txt only), for the warn_card scenario.
    execFileSync(path.join(CHECKOUT, "bin", "chi"), ["bundle", "install", path.join(CHECKOUT, "spec", "e2e", "support", "bundles", "e2e-warn-card")],
      { cwd: dirs.project, env: childEnv, stdio: "ignore" });
    // A test bundle whose plugin sends a notice marked fallback_for: display
    // and a plain one after an E2E_FALLBACK answer, for that scenario.
    execFileSync(path.join(CHECKOUT, "bin", "chi"), ["bundle", "install", path.join(CHECKOUT, "spec", "e2e", "support", "bundles", "e2e-fallback-notice")],
      { cwd: dirs.project, env: childEnv, stdio: "ignore" });
    // A test bundle whose plugin attaches refs (no present) to an E2E_REFS
    // answer, for the answer refs scenario.
    execFileSync(path.join(CHECKOUT, "bin", "chi"), ["bundle", "install", path.join(CHECKOUT, "spec", "e2e", "support", "bundles", "e2e-answer-refs")],
      { cwd: dirs.project, env: childEnv, stdio: "ignore" });
    // A test bundle whose tool reports the README as found, for the
    // working-set provenance scenario.
    execFileSync(path.join(CHECKOUT, "bin", "chi"), ["bundle", "install", path.join(CHECKOUT, "spec", "e2e", "support", "bundles", "e2e-found-by")],
      { cwd: dirs.project, env: childEnv, stdio: "ignore" });
    // A test bundle whose plugin adds an annotation action ("E2E check",
    // /e2e-check), for the annotate scenario.
    execFileSync(path.join(CHECKOUT, "bin", "chi"), ["bundle", "install", path.join(CHECKOUT, "spec", "e2e", "support", "bundles", "e2e-annotation")],
      { cwd: dirs.project, env: childEnv, stdio: "ignore" });
    // A test bundle that draws ```e2e-draw blocks, for the block renderer
    // scenario: no plugin, only a renderer in the page's sandboxed frame.
    execFileSync(path.join(CHECKOUT, "bin", "chi"), ["bundle", "install", path.join(CHECKOUT, "spec", "e2e", "support", "bundles", "e2e-block-renderer")],
      { cwd: dirs.project, env: childEnv, stdio: "ignore" });
    // A test bundle whose /e2e-chip sets a chip of its own (ctx.chips) with a
    // button, for the plugin chip scenario.
    execFileSync(path.join(CHECKOUT, "bin", "chi"), ["bundle", "install", path.join(CHECKOUT, "spec", "e2e", "support", "bundles", "e2e-chip")],
      { cwd: dirs.project, env: childEnv, stdio: "ignore" });
    // A --dev bundle linked from a copy of its folder, for the reload
    // scenario, which rewrites the copy's plugin.rb and types /reload.
    env.reloadDir = path.join(root, "e2e-reload");
    fs.cpSync(path.join(HERE, "bundles", "e2e-reload"), env.reloadDir, { recursive: true });
    execFileSync(path.join(CHECKOUT, "bin", "chi"), ["bundle", "install", "--dev", env.reloadDir],
      { cwd: dirs.project, env: childEnv, stdio: "ignore" });
    // The sign-in fixture bundle (/echo-login: a card whose button opens an
    // address), for the sign-in card scenario. Nothing is fetched: the
    // address is a local one no one serves.
    execFileSync(path.join(CHECKOUT, "bin", "chi"), ["bundle", "install", path.join(CHECKOUT, "spec", "fixtures", "sign_in_echo_bundle")],
      { cwd: dirs.project, env: childEnv, stdio: "ignore" });
    // github-pr (shipped), for the PR line links scenario: its gh is the fake.
    execFileSync(path.join(CHECKOUT, "bin", "chi"), ["bundle", "install", "github-pr"],
      { cwd: dirs.project, env: childEnv, stdio: "ignore" });
    const webPort = await freePort();
    env.webLogPath = path.join(root, "web.log");
    const webLog = fs.openSync(env.webLogPath, "a");
    env.tokenPath = path.join(dirs.state, "samagotchi", "web-token");
    // Behind the proxy and on the LAN, this machine's loopback needs the
    // token too (but for chi's token-less /api/info probe).
    const authHeaders = () => ((proxy || lan) && fs.existsSync(env.tokenPath)
      ? { Authorization: `Bearer ${fs.readFileSync(env.tokenPath, "utf8").trim()}` } : {});
    if (proxy) {
      const proxyPort = await freePort();
      env.publicURL = `https://${webPort}.pod.localhost:${proxyPort}`;
      env.proxyOwner = "owner@pod.test";
      env.webYaml = `  public_url: ${env.publicURL}\n  proxy:\n    identity_header: X-Forwarded-Email\n    owner: ${env.proxyOwner}\n`;
      writeConfig(env);
      const pod = spawn("ruby", [path.join(HERE, "pod_proxy.rb"), "--port", String(proxyPort), "--cert-dir", root, "--auto", env.proxyOwner],
        { stdio: ["ignore", "pipe", fs.openSync(path.join(root, "pod_proxy.log"), "a")] });
      env.procs.push(pod);
      await new Promise((resolve, reject) => {
        pod.stdout.once("data", resolve);
        pod.once("exit", (code) => reject(new Error(`pod_proxy.rb exited (${code})`)));
      });
    }
    const webArgs = ["web", "--port", String(webPort), ...(lan ? ["--web-host", "lan"] : [])];
    const webEnv = installed ? { ...childEnv, SAMAGOTCHI_INSTALLED_VERSION: installed } : childEnv;
    env.baseURL = `http://127.0.0.1:${webPort}`;
    // (Re)starts chi web on the same port: open tabs reconnect to it.
    env.startWeb = async () => {
      const web = spawn(path.join(CHECKOUT, "bin", "chi"), webArgs,
        { cwd: dirs.project, env: webEnv, stdio: ["ignore", webLog, webLog] });
      env.procs.push(web);
      env.web = web;
      await waitFor(`${env.baseURL}/api/models`, "chi web", web, 20000, authHeaders);
    };
    await env.startWeb();
    if (lan) {
      const info = await (await fetch(`${env.baseURL}/api/info`)).json();
      if (!info.lan) throw new Error("chi web --web-host lan answers without a LAN address");
      env.lanURL = `http://${info.lan}:${webPort}`;
    }
    return env;
  } catch (e) {
    await stopEnv(env).catch(() => {});
    throw e;
  }
}

// The fake serves <fake dir>/script.json to every request: pick a scenario's
// script before its turn starts.
// Runs `chi +args+` in the env (its project folder, its state); its stdout.
// +input+: its stdin; +extraEnv+: on top of the env's (a Claude Code hook's CLAUDE_*).
export function chiCli(env, args, { input, extraEnv } = {}) {
  return execFileSync(path.join(CHECKOUT, "bin", "chi"), args, { cwd: env.dirs.project, env: { ...env.childEnv, ...extraEnv },
                                                                 encoding: "utf8", input });
}

// A page script NAME (docs/pages.md) in the env's config with +source+, and
// +files+ beside it ({name: text}, what it reads); @return remove(), which
// the test calls in a finally: the chi fixture is shared by a worker's
// tests, and a page left over would put the pages pill into every later
// test's top bar.
export function usePage(env, name, source, files = {}) {
  const dir = path.join(env.dirs.config, "samagotchi", "pages");
  fs.mkdirSync(dir, { recursive: true });
  fs.writeFileSync(path.join(dir, `${name}.rb`), source);
  for (const [file, text] of Object.entries(files)) fs.writeFileSync(path.join(dir, file), text);
  return () => {
    try {
      chiCli(env, ["page", "rm", name]); // the script, its stored result and its lock
    } catch (_) {
      fs.rmSync(path.join(dir, `${name}.rb`), { force: true });
    }
    for (const file of Object.keys(files)) fs.rmSync(path.join(dir, file), { force: true });
  };
}

export function useScript(env, name) {
  fs.copyFileSync(path.join(SCRIPTS, `${name}.json`), path.join(env.dirs.fake, "script.json"));
}

// A scenario's own settings (YAML appended to config.yml) for the next
// turns, or none again with null: the workers read config.yml at each turn.
// Each +key+ keeps its own (useTurnLimit's is "turn"), so they add up.
export function useConfigExtra(env, extra, key = "extra") {
  env.configExtras = { ...env.configExtras, [key]: extra ?? "" };
  writeConfig(env);
}

function writeConfig(env) {
  fs.writeFileSync(path.join(env.dirs.config, "samagotchi", "config.yml"),
    config(env.fakePort, Object.values(env.configExtras || {}).join(""), env.mainModels || "", env.webYaml || ""));
}

// hosts.main.models (YAML, e.g. a price for fake-script) for the sessions
// started next (a worker gets its hosts when it is spawned), or none again
// with null.
export function useHostModels(env, yaml) {
  env.mainModels = yaml ?? "";
  writeConfig(env);
}

// A turn's step limit (turn.max_iterations) for the next turns, or the
// default again with null.
export function useTurnLimit(env, limit) {
  useConfigExtra(env, limit == null ? null : `turn:\n  max_iterations: ${limit}\n`, "turn");
}

// A model note (model_notes_<name>, system scope) whose models: line
// matches the fake model, for the next prompt builds; null text removes it.
// @return the note's file
export function useModelNote(env, name, text) {
  const dir = path.join(env.dirs.config, "samagotchi", "memories");
  const file = path.join(dir, `model_notes_${name}.md`);
  if (text == null) {
    fs.rmSync(file, { force: true });
  } else {
    fs.mkdirSync(dir, { recursive: true });
    fs.writeFileSync(file, `models: fake-*\n${text}\n`);
  }
  return file;
}

// The fake's mode (fake_openai.py's header: 500, stall, …); "script" plays
// the script again.
export function useMode(env, mode) {
  fs.writeFileSync(path.join(env.dirs.fake, "mode"), `${mode}\n`);
}

// Stops chi web (as Ctrl-C does) and starts it again on the same port; the
// session workers keep running.
export async function restartWeb(env) {
  const { web } = env;
  signal(web.pid, "SIGINT");
  if (!(await settle(() => web.exitCode !== null || web.signalCode !== null, 5000))) {
    throw new Error("chi web did not stop on SIGINT");
  }
  await env.startWeb();
}

export async function stopEnv(env) {
  if (!env?.root) return;
  const { root } = env;
  for (const p of env.procs) if (p.exitCode === null) signal(p.pid, "SIGTERM");
  for (const pid of pidsUnder(root)) signal(pid, "SIGTERM");
  let clean = await settle(() => env.procs.every((p) => p.exitCode !== null) && pidsUnder(root).length === 0, 5000);
  if (!clean) {
    for (const p of env.procs) if (p.exitCode === null) signal(p.pid, "SIGKILL");
    for (const pid of pidsUnder(root)) signal(pid, "SIGKILL");
    clean = await settle(() => pidsUnder(root).length === 0, 3000);
  }
  const left = pidsUnder(root);
  if (process.env.E2E_KEEP) console.log(`e2e: kept ${root}`);
  else fs.rmSync(root, { recursive: true, force: true });
  if (left.length) throw new Error(`e2e: processes under ${root} survived SIGKILL: ${left.join(" ")}`);
}

// One delegate of +parentId+ written straight into the state dir, as
// seedFamily writes them, with a reply its parent wasn't given (an
// output/ file): open, so a continue of the parent moves it. No worker.
// Returns its id and remove().
export function seedDelegate(env, parentId, { tag = "Delegate" } = {}) {
  const dir = path.join(env.dirs.state, "samagotchi", "sessions");
  const id = `e2e-delegate-${Date.now().toString(16)}${Math.floor(Math.random() * 0xfff).toString(16)}`;
  const now = new Date().toISOString();
  const prompt = `${tag} child works`;
  const s = {
    metadata_version: 3, id, mode: "assist", model_name: "fake-script", model_typed: null,
    working_directory: env.dirs.project, messages: [{ role: "user", content: prompt }],
    created_at: now, updated_at: now, status: "idle", last_prompt: prompt, first_preview: prompt,
    test_run: false, pending_question: null, used_memory_names: [], project_root: env.dirs.project,
    preloaded_memory_names: [], muted_memory_names: [], parent_id: parentId, scratch: false, last_turn: null,
    delegate: true,
  };
  fs.mkdirSync(path.join(dir, id, "output"), { recursive: true });
  fs.writeFileSync(path.join(dir, id, "output", "20261009120000000000000.txt"), "done");
  const file = path.join(dir, `${id}.json`);
  fs.writeFileSync(`${file}.tmp`, JSON.stringify(s, null, 2));
  fs.renameSync(`${file}.tmp`, file);
  return {
    id,
    remove() {
      fs.rmSync(file, { force: true });
      fs.rmSync(path.join(dir, id), { recursive: true, force: true });
    },
  };
}

// A stand-in worker that makes session +id+ live, which an open question or
// a running turn needs to count (Session#waiting_question,
// SessionLifecycle::Reading): a ruby holding its owner lock as kind
// "worker" (OwnerLock) that then writes its Bridge sidecar (bridge.json,
// WorkerSidecar) naming its own pid, so WorkerLink.resolve reads it Live, not
// Starting. The sidecar's port is 1, where nothing listens: a stray request
// is refused at once. It stops when its stdin ends.
async function standInWorker(env, id) {
  const lockDir = path.join(env.dirs.state, "samagotchi", "sessions", id);
  const holder = spawn("ruby", ["-I", path.join(CHECKOUT, "lib"), "-rsamagotchi/owner_lock", "-rsamagotchi/worker_sidecar", "-e",
    "lock = Samagotchi::OwnerLock.acquire(ARGV[0], kind: 'worker') or abort('locked'); " +
      "Samagotchi::WorkerSidecar.new(port: 1, pid: Process.pid).write(ARGV[0]); " +
      "$stdout.puts('held'); $stdout.flush; $stdin.read",
    lockDir], { stdio: ["pipe", "pipe", "ignore"] });
  env.procs.push(holder);
  await new Promise((resolve, reject) => {
    holder.stdout.once("data", resolve);
    holder.once("exit", (code) => reject(new Error(`the worker stand-in exited (${code})`)));
  });
  return holder;
}

// A session of finished turns written straight into the state dir, as a
// worker saves it, that chi web lists as the owner's own.
// @param turns [{prompt, answer, at}]: +at+ a Date, when it ended
// @param extra fields over the file's (title, pending_question, status…)
// @param live a stand-in worker holds it (standInWorker)
// @param now its now.json (Bridge::NowLine); default: the last answer
// Returns its id, write(extra) (saves it again) and remove(), which first
// stops the real worker a scenario that sent a message there started, and
// waits for it: it still saves after its turn's end, so the delete would
// fail (ENOTEMPTY) or the folder come back.
export async function seedSession(env, { id = randomUUID(), turns = [], extra = {}, live = false, now = null } = {}) {
  const dir = path.join(env.dirs.state, "samagotchi", "sessions");
  const file = path.join(dir, `${id}.json`);
  const messages = turns.flatMap(({ prompt, answer, at }) => {
    const turn_id = randomUUID();
    return [{ role: "user", content: prompt, turn_id, client_id: "web:seed", at: new Date(at - 60_000).toISOString() },
      { role: "assistant", content: answer, turn_id }];
  });
  const last = turns.at(-1);
  const ended = last && last.at.toISOString();
  const session = {
    metadata_version: 3, id, mode: "assist", model_name: "fake-script", model_typed: null, working_directory: env.dirs.project,
    messages, created_at: ended, updated_at: ended, status: "idle", last_prompt: last?.prompt, first_preview: turns[0]?.prompt,
    title: null, test_run: false, pending_question: null, used_memory_names: [], project_root: env.dirs.project,
    preloaded_memory_names: [], muted_memory_names: [], parent_id: null, scratch: false, delegate: false,
    last_turn: last ? { outcome: "completed", ended_at: ended, seconds: 60, origin: "client" } : null,
  };
  const write = (more = {}) => {
    Object.assign(session, more);
    fs.writeFileSync(`${file}.tmp`, JSON.stringify(session, null, 2));
    fs.renameSync(`${file}.tmp`, file);
  };
  fs.mkdirSync(path.join(dir, id), { recursive: true });
  if (last) fs.writeFileSync(path.join(dir, id, "now.json"), JSON.stringify(now || { phase: "done", text: last.answer.split("\n")[0], ended_at: ended }));
  const holder = live ? await standInWorker(env, id) : null;
  write(extra);
  return {
    id, write,
    remove() {
      if (holder && holder.exitCode === null) holder.stdin.end();
      if (!holder && fs.existsSync(path.join(dir, id, "bridge.json"))) chiCli(env, ["sessions", "stop", id]);
      fs.rmSync(file, { force: true });
      fs.rmSync(path.join(dir, id), { recursive: true, force: true });
    },
  };
}

// When the owner was last at a chi page, as chi web keeps it (Web::Away::Store),
// with no list yet; null: no file (nobody was ever away).
export function leaveSince(env, here, { session = null, draft = false } = {}) {
  const file = path.join(env.dirs.state, "samagotchi", "web_away.json");
  if (here === null) return fs.rmSync(file, { force: true });
  fs.rmSync(path.join(env.dirs.state, "samagotchi", "history.json"), { force: true });
  return fs.writeFileSync(file, JSON.stringify({ v: 1, here: here.toISOString(), session, draft, list: null }));
}

// A parent and two delegates (delegate: true, parent_id) written straight
// into the state dir, as a worker saves them (tmp + rename): chi web's hub
// lists them within its next scan. No worker runs them, except with
// +waiting+: the second delegate has an open question, and a stand-in
// worker makes it live (standInWorker): nothing in the scenario talks to its
// Bridge.
// +parentMemories+ become the parent's used_memory_names.
// Returns their ids; remove() stops the stand-in and deletes the files (the
// hub drops them), so later scenarios of this worker don't see them.
export async function seedFamily(env, { waiting = false, tag = "Family", parentMemories = [] } = {}) {
  const dir = path.join(env.dirs.state, "samagotchi", "sessions");
  fs.mkdirSync(dir, { recursive: true });
  const stamp = `${Date.now().toString(16)}${Math.floor(Math.random() * 0xfff).toString(16)}`;
  const ids = { parent: `e2e-parent-${stamp}`, children: [`e2e-child-a-${stamp}`, `e2e-child-b-${stamp}`] };
  const now = new Date().toISOString();
  const session = (id, prompt, extra = {}) => ({
    metadata_version: 3, id, mode: "assist", model_name: "fake-script", model_typed: null,
    working_directory: env.dirs.project, messages: [{ role: "user", content: prompt }],
    created_at: now, updated_at: now, status: "idle", last_prompt: prompt, first_preview: prompt,
    test_run: false, pending_question: null, used_memory_names: [], project_root: env.dirs.project,
    preloaded_memory_names: [], muted_memory_names: [], parent_id: null, scratch: false, last_turn: null,
    delegate: false, ...extra,
  });
  const files = [
    session(ids.parent, `${tag} parent coordinates`, { used_memory_names: parentMemories }),
    session(ids.children[0], `${tag} child one fixes`, { parent_id: ids.parent, delegate: true }),
    session(ids.children[1], `${tag} child two documents`, {
      parent_id: ids.parent, delegate: true,
      ...(waiting ? { pending_question: { id: `q-${stamp}`, kind: "question", question: "Which one?" } } : {}),
    }),
  ];
  const holder = waiting ? await standInWorker(env, ids.children[1]) : null;
  for (const s of files) {
    const file = path.join(dir, `${s.id}.json`);
    fs.writeFileSync(`${file}.tmp`, JSON.stringify(s, null, 2));
    fs.renameSync(`${file}.tmp`, file);
  }
  return {
    ...ids,
    remove() {
      if (holder && holder.exitCode === null) holder.stdin.end();
      for (const s of files) {
        fs.rmSync(path.join(dir, `${s.id}.json`), { force: true });
        fs.rmSync(path.join(dir, s.id), { recursive: true, force: true });
      }
    },
  };
}
