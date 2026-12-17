// The start page's model picker: pure helpers over GET /api/models' payload.
import { cantText } from "./format.js";

export const MODEL_KEY = "chi_model";

// A failed GET /api/models' toast: the picker stays hidden, so it says why
// and what a new session gets (+ new session asks again). "" (no toast) in
// a session, where no picker shows (+asked+: + new session's own load),
// and for a fetch aborted or cut by the page unloading.
export function modelsFailedText(error, { startPage = true, asked = false, leaving = false } = {}) {
  if (leaving || error?.name === "AbortError" || !(startPage || asked)) return "";
  return `${cantText("list the models", error)}. A new session starts on the default model.`;
}

// The name to preselect from the rows (modelRows): the remembered one when
// it is still offered (any case), else the server's default, both even
// when their host is down; else the first row whose host answered, else
// the first row, else "".
export function pickModel(rows, defaultName, stored) {
  const names = rows.map((r) => r.name);
  const want = String(stored || "").trim().toLowerCase();
  if (want) {
    const kept = names.find((n) => n.toLowerCase() === want);
    if (kept) return kept;
  }
  if (defaultName && names.includes(defaultName)) return defaultName;
  return defaultName || (rows.find((r) => !r.unavailable) || rows[0])?.name || "";
}


export const RECENT_KEY = "chi_model_recent";

function thinkingWithLevels(thinking, levels) {
  const index = thinking?.levels_at;
  const entry = Number.isInteger(index) && index >= 0 ? levels[index] : null;
  return entry && typeof entry === "object" ? { ...thinking, ...entry } : thinking;
}

// The payload's models as rows: {name, host, id, isDefaultHost}, and
// sampling (the configured request parameters as /model words them) when
// the model has some, thinking (the level it starts at, SettingExplained#summary),
// effort (an alias's effective thinking level), and llm_context (the LLM context it starts under,
// LLMContextStrategy::Explained#summary) when the server sent one, and
// configured when the host declares the id (hosts.<name>.models), and
// unavailable when that host failed to list its models. The
// default host's names are bare (name == id); the server's own default,
// unshifted when no host lists it, has no host and goes with them, shown
// by its name. A host's served row ("main:served", served: true: it follows
// the one model the host lists) shows the id "served", with servedId the
// one it runs on now; it is on the default host when the payload's
// default_host names its host.
export function modelRows(payload) {
  const aliases = Array.isArray(payload?.aliases) ? payload.aliases : [];
  const thinkingLevels = Array.isArray(payload?.thinking_levels) ? payload.thinking_levels : [];
  const aliasNames = new Set(aliases.filter((a) => a && String(a.name || ""))
    .map((a) => String(a.name).toLowerCase()));
  const defaultName = String(payload?.default || "").toLowerCase();
  const list = (Array.isArray(payload?.models) ? payload.models : [])
    .filter((m) => {
      const name = String(m?.name || "").toLowerCase();
      return !(!m?.host && name && name === defaultName && aliasNames.has(name));
    });
  const defaultHost = payload?.default_host ? String(payload.default_host) : "";
  const models = list
    .filter((m) => m && String(m.name || ""))
    .map((m) => {
      const name = String(m.name);
      const host = m.host ? String(m.host) : "";
      const id = host ? String(m.id || name) : name;
      const row = { name, host, id, isDefaultHost: !host || name === id };
      if (m.sampling) row.sampling = String(m.sampling);
      if (m.configured === true) row.configured = true;
      if (m.unavailable === true) row.unavailable = true;
      if (m.llm_context && typeof m.llm_context === "object") row.llm_context = m.llm_context;
      if (m.thinking && typeof m.thinking === "object") row.thinking = thinkingWithLevels(m.thinking, thinkingLevels);
      // A served row keeps the rest (its sampling, llm_context, thinking:
      // the start page's summaries); only its id and host place differ.
      if (m.served === true && host) Object.assign(row, { id: "served", servedId: String(m.id || ""), served: true, isDefaultHost: host === defaultHost });
      return row;
    });
  return models.concat(aliases
    .filter((a) => a && String(a.name || ""))
    .map((a) => {
      const name = String(a.name);
      const host = String(a.host || "");
      const ref = String(a.ref || "");
      const targetId = host && ref.startsWith(`${host}:`) ? ref.slice(host.length + 1) : ref;
      const row = { name, host, id: name, ref, targetId, isAlias: true, isDefaultHost: false };
      if (a.unavailable === true) row.unavailable = true;
      if (a.unknown === true) row.unknown = true;
      if (a.sampling) row.sampling = String(a.sampling);
      if (a.thinking && typeof a.thinking === "object") row.thinking = thinkingWithLevels(a.thinking, thinkingLevels);
      if (a.llm_context && typeof a.llm_context === "object") row.llm_context = a.llm_context;
      if (a.effort) row.effort = String(a.effort);
      return row;
    }));
}

// A host-less server fallback may still carry "host:org/id".
function shortNameCandidate(row) {
  if (row?.isAlias) return { name: String(row.name || ""), label: String(row.name || "") };
  const name = String(row?.name || row?.id || "");
  let host = row?.host ? String(row.host) : "";
  let id = String(row?.id || name);
  if (!host) {
    const colon = name.indexOf(":");
    const slash = name.indexOf("/");
    if (colon > 0 && slash > colon) {
      host = name.slice(0, colon);
      id = name.slice(colon + 1);
    }
  }
  const model = id.slice(id.lastIndexOf("/") + 1) || name;
  const labelHost = host && (!row?.isDefaultHost || !row?.host) ? `${host} · ` : "";
  // A served row names what it runs on now: "main · served (now q8)".
  const now = row?.served && row.servedId ? ` (now ${row.servedId.slice(row.servedId.lastIndexOf("/") + 1)})` : "";
  return { name, label: `${labelHost}${model}${now}` };
}

// A compact label for the chosen model; list rows and all stored/API names
// remain full.
export function shortName(row, rows = []) {
  const candidate = shortNameCandidate(row);
  const clashes = rows.filter((other) => shortNameCandidate(other).label === candidate.label).length;
  return clashes > 1 ? candidate.name : candidate.label;
}

const byId = (a, b) => (b.served === true) - (a.served === true) || (b.configured === true) - (a.configured === true) ||
  a.id.localeCompare(b.id, "en", { sensitivity: "base" });

// The rows under their hosts, [{host, isDefault, unavailable, rows}]: the
// default host first, the others in the server's order; inside a host the
// configured ids first, each part A-Z. unavailable: every row's host is down.
export function groupRows(rows) {
  const groups = [];
  const find = (key) => groups.find((g) => g.key === key);
  for (const row of rows.filter((item) => !item.isAlias)) {
    const key = row.isDefaultHost ? "" : row.host;
    let group = find(key);
    if (!group) {
      group = { key, host: row.host, isDefault: row.isDefaultHost, rows: [] };
      if (row.isDefaultHost) groups.unshift(group); else groups.push(group);
    }
    if (!group.host && row.host) group.host = row.host;
    group.rows.push(row);
  }
  return groups.map(({ host, isDefault, rows: rs }) => ({
    host: host || "default", isDefault, unavailable: rs.every((r) => r.unavailable === true), rows: [...rs].sort(byId),
  }));
}

// The words after a row's id: "default" for the default model, else
// "config" for an id the host declares (hosts.<name>.models), else "";
// then a served row's "now <id>"; then "host down" when its host failed to
// list its models.
export function rowNote(row, defaultName) {
  if (row.isAlias) {
    const setting = row.effort && row.effort !== "default" ? `thinking ${row.effort}` : "";
    const isDefault = defaultName && row.name.toLowerCase() === String(defaultName).toLowerCase();
    return [setting, isDefault ? "default" : "", row.unavailable ? "host down" : row.unknown ? "host unknown" : ""]
      .filter(Boolean).join(" · ");
  }
  const word = row.name === defaultName ? "default" : row.configured ? "config" : "";
  // The id without its org ("unsloth/…"); the title has it whole.
  const now = row.served && row.servedId ? `now ${row.servedId.slice(row.servedId.lastIndexOf("/") + 1)}` : "";
  return [word, now, row.unavailable ? "host down" : ""].filter(Boolean).join(" · ");
}

// A row's tooltip: its configured sampling, where a configured id comes
// from, and that its host is down; "" when none.
export function rowTitle(row) {
  if (row.isAlias) {
    const target = row.targetId || row.ref;
    const parts = [`${row.name} → ${row.host || "unknown"} · ${target}`];
    if (row.thinking?.level) parts.push(`thinking: ${row.thinking.level}`);
    if (row.sampling) parts.push(`sampling: ${row.sampling}`);
    if (row.unavailable) parts.push(`host ${row.host} didn't list its models (down?); a chat on it may fail`);
    if (row.unknown) parts.push(`host ${row.host || "for this alias"} is unknown`);
    return parts.join("; ");
  }
  const parts = [];
  if (row.served) parts.push(`follows what host ${row.host} serves (now ${row.servedId}, as of the hosts' last listing, ≤ 60 s)`);
  if (row.sampling) parts.push(`sampling: ${row.sampling}`);
  if (row.configured) parts.push(`served by config (hosts.${row.host}.models)`);
  if (row.unavailable) parts.push(`host ${row.host} didn't list its models (down?); a chat on it may fail`);
  return parts.join("; ");
}

const SEPARATORS = "/-:._ ";
const atSegmentStart = (text, i) => i === 0 || SEPARATORS.includes(text[i - 1]);

// One word against one field (both lowercased): {sub, cost, marks} or null.
// A substring is best, at a segment start better still; else, for words of
// 3+ characters, a subsequence taken greedily from the leftmost start,
// costing more per gap.
function matchWord(word, text) {
  let best = null;
  for (let i = text.indexOf(word); i >= 0; i = text.indexOf(word, i + 1)) {
    const cost = atSegmentStart(text, i) ? 0 : 2;
    if (!best || cost < best.cost) best = { sub: true, cost, marks: [[i, i + word.length]] };
    if (cost === 0) break;
  }
  if (best || word.length < 3) return best;
  const marks = [];
  let gaps = 0;
  let at = text.indexOf(word[0]);
  if (at < 0) return null;
  for (let k = 0; k < word.length; k++) {
    const i = k === 0 ? at : text.indexOf(word[k], at + 1);
    if (i < 0) return null;
    if (k > 0) gaps += i - at - 1;
    const last = marks[marks.length - 1];
    if (last && last[1] === i) last[1] = i + 1; else marks.push([i, i + 1]);
    at = i;
  }
  return { sub: false, cost: 10 + gaps, marks };
}

function mergeMarks(marks) {
  const sorted = [...marks].sort((a, b) => a[0] - b[0]);
  const out = [];
  for (const [a, b] of sorted) {
    const last = out[out.length - 1];
    if (last && a <= last[1]) last[1] = Math.max(last[1], b); else out.push([a, b]);
  }
  return out;
}

const better = (a, b) => !b || (a.sub && !b.sub) || (a.sub === b.sub && a.cost < b.cost);

// The rows matching every word of +query+ against the host or the shown id,
// ranked: substring-only rows first, then the summed cost, the shorter id,
// the rows' own order. Each {row, hostMarks, idMarks} carries [start, end)
// ranges into its field; a default-host row's host is not shown, so it
// gets none. [] for a blank query.
export function matchModels(rows, query) {
  const words = String(query || "").toLowerCase().split(/\s+/).filter(Boolean);
  if (!words.length) return [];
  const found = [];
  rows.forEach((row, index) => {
    const host = String(row.host || "").toLowerCase();
    const id = String(row.id || "").toLowerCase();
    const hostMarks = [];
    const idMarks = [];
    const nameMarks = [];
    const targetMarks = [];
    let sub = true;
    let cost = 0;
    for (const word of words) {
      let pick;
      let field;
      if (row.isAlias) {
        const candidates = [
          ["name", matchWord(word, row.name.toLowerCase())],
          ["target", matchWord(word, row.targetId.toLowerCase())],
          ["host", matchWord(word, host)],
        ].filter(([, result]) => result);
        const best = candidates.reduce((chosen, candidate) => better(candidate[1], chosen?.[1]) ? candidate : chosen, null);
        [field, pick] = best || [];
      } else {
        const onId = matchWord(word, id);
        const onHost = matchWord(word, host);
        pick = onId && !better(onHost || { sub: false, cost: Infinity }, onId) ? onId : onHost;
        field = pick === onId ? "id" : "host";
      }
      if (!pick) return;
      const marks = { id: idMarks, host: hostMarks, name: nameMarks, target: targetMarks }[field];
      marks.push(...pick.marks);
      sub = sub && pick.sub;
      cost += pick.cost;
    }
    found.push({
      row, index, sub, cost,
      hostMarks: row.isDefaultHost ? [] : mergeMarks(hostMarks),
      idMarks: mergeMarks(idMarks),
      nameMarks: mergeMarks(nameMarks),
      targetMarks: mergeMarks(targetMarks),
    });
  });
  found.sort((a, b) => (b.sub - a.sub) || (a.cost - b.cost) ||
    (a.row.id.length - b.row.id.length) || (a.index - b.index));
  return found.map(({ row, hostMarks, idMarks, nameMarks, targetMarks }) => ({ row, hostMarks, idMarks, nameMarks, targetMarks }));
}

// The recent list after picking +name+: it first, no other copy (any case),
// at most +max+.
export function pushRecent(list, name, max = 5) {
  const prior = (Array.isArray(list) ? list : []).filter((n) => typeof n === "string" && n);
  if (!name) return prior.slice(0, max);
  const want = name.toLowerCase();
  return [name, ...prior.filter((n) => n.toLowerCase() !== want)].slice(0, max);
}

// The rows for the recent names still offered, newest first.
export function recentRows(rows, list) {
  if (!Array.isArray(list)) return [];
  return list
    .filter((n) => typeof n === "string")
    .map((n) => rows.find((r) => r.name.toLowerCase() === n.toLowerCase()))
    .filter(Boolean);
}
