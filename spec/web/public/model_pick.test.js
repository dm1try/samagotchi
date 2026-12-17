import test from "node:test";
import assert from "node:assert/strict";
import { modelsFailedText, pickModel, MODEL_KEY } from "../../../lib/samagotchi/web/public/model_pick.js";

const named = (...names) => names.map((name) => ({ name }));
const names = named("Gemma-4B-it", "Qwen3-14B", "box:gemma4-26b");

test("pickModel prefers the remembered choice while it is offered, else the default", () => {
  assert.equal(pickModel(names, "Gemma-4B-it", "box:gemma4-26b"), "box:gemma4-26b");
  assert.equal(pickModel(names, "Gemma-4B-it", "BOX:GEMMA4-26B"), "box:gemma4-26b");
  assert.equal(pickModel(names, "Gemma-4B-it", "gone:model"), "Gemma-4B-it");
  assert.equal(pickModel(names, "Gemma-4B-it", null), "Gemma-4B-it");
  assert.equal(pickModel(names, "Gemma-4B-it", ""), "Gemma-4B-it");
});

test("pickModel falls back to the default even when no host lists it, then to the first name", () => {
  assert.equal(pickModel(named("a", "b"), "zzz", null), "zzz");
  assert.equal(pickModel(named("a", "b"), null, null), "a");
  assert.equal(pickModel([], null, "x"), "");
});

test("pickModel keeps a remembered or default name whose host is down; only the last fallback skips one", () => {
  const rows = [{ name: "down:rr/x", unavailable: true }, { name: "a" }];
  assert.equal(pickModel(rows, "a", "down:rr/x"), "down:rr/x");
  assert.equal(pickModel(rows, "down:rr/x", null), "down:rr/x");
  assert.equal(pickModel(rows, null, null), "a");
  assert.equal(pickModel(rows.slice(0, 1), null, null), "down:rr/x");
});

test("the storage key is stable", () => {
  assert.equal(MODEL_KEY, "chi_model");
});

import {
  modelRows, groupRows, matchModels, RECENT_KEY, pushRecent, recentRows, rowNote, rowTitle, shortName,
} from "../../../lib/samagotchi/web/public/model_pick.js";

const orPayload = {
  default: "qwen3.6-35b",
  models: [
    { name: "qwen3.6-35b", host: "llama", id: "qwen3.6-35b" },
    { name: "gemma-4b", host: "llama", id: "gemma-4b" },
    { name: "openrouter:~anthropic/claude-opus-latest", host: "openrouter", id: "~anthropic/claude-opus-latest" },
    { name: "openrouter:deepseek/deepseek-v4.1", host: "openrouter", id: "deepseek/deepseek-v4.1" },
    { name: "openrouter:deepseek/deepseek-v4.1-flash", host: "openrouter", id: "deepseek/deepseek-v4.1-flash" },
    { name: "openrouter:deepseek/deepseek-v4.1-flash-lite", host: "openrouter", id: "deepseek/deepseek-v4.1-flash-lite" },
    { name: "openrouter:anthropic/claude-sonnet-5.5", host: "openrouter", id: "anthropic/claude-sonnet-5.5" },
    { name: "openrouter:qwen/qwen3.6-35b", host: "openrouter", id: "qwen/qwen3.6-35b" },
    { name: "openrouter:mistral/codestral-flash", host: "openrouter", id: "mistral/codestral-flash" },
  ],
};
const rows = modelRows(orPayload);
const ids = (matches) => matches.map((m) => `${m.row.isDefaultHost ? "" : `${m.row.host} · `}${m.row.id}`);
const cut = (text, marks) => marks.map(([a, b]) => text.slice(a, b));

test("modelRows gives name, host, id and whether the row is the default host's", () => {
  assert.deepEqual(rows[0], { name: "qwen3.6-35b", host: "llama", id: "qwen3.6-35b", isDefaultHost: true });
  assert.deepEqual(rows[4], {
    name: "openrouter:deepseek/deepseek-v4.1-flash", host: "openrouter",
    id: "deepseek/deepseek-v4.1-flash", isDefaultHost: false,
  });
  assert.deepEqual(modelRows(null), []);
  assert.deepEqual(modelRows({ models: [{ name: "" }, { name: "a", host: "h", id: "a" }] }).map((r) => r.name), ["a"]);
});

test("modelRows maps aliases to rows with their target and own settings", () => {
  const [alias] = modelRows({ aliases: [{
    name: "deepseek-max", ref: "cloud:deepseek-v4.1-flash", host: "cloud",
    thinking: { level: "max", source: "models: deepseek-max" }, effort: "max", unavailable: true,
  }] });

  assert.deepEqual(alias, {
    name: "deepseek-max", host: "cloud", id: "deepseek-max", ref: "cloud:deepseek-v4.1-flash",
    targetId: "deepseek-v4.1-flash", isAlias: true, isDefaultHost: false, unavailable: true,
    thinking: { level: "max", source: "models: deepseek-max" }, effort: "max",
  });
  assert.deepEqual(groupRows([alias]), []);
  assert.equal(rowNote(alias, "other"), "thinking max · host down");
  assert.equal(rowTitle(alias), "deepseek-max → cloud · deepseek-v4.1-flash; thinking: max; host cloud didn't list its models (down?); a chat on it may fail");
  assert.deepEqual(recentRows([alias], ["deepseek-max"]).map((row) => row.name), ["deepseek-max"]);
});

test("alias notes use the server's effective effort while keeping sampling text in the tooltip", () => {
  const [alias] = modelRows({ aliases: [{
    name: "deepseek-max", ref: "cloud:deepseek-v4.1-flash", host: "cloud",
    effort: "max", sampling: "reasoning={effort=high} (models: deepseek-max)",
  }] });

  assert.equal(rowNote(alias, "other"), "thinking max");
  assert.match(rowTitle(alias), /sampling: reasoning=\{effort=high\} \(models: deepseek-max\)/);
  const noEffort = modelRows({ aliases: [{
    name: "unset", ref: "cloud:model", host: "cloud", sampling: "reasoning={effort=high}",
  }] })[0];
  assert.equal(rowNote(noEffort, "other"), "");
});

test("alias search matches the alias name and its target model", () => {
  const alias = modelRows({ aliases: [{
    name: "deepseek-max", ref: "cloud:deepseek-v4.1-flash", host: "cloud",
  }] });
  const byAlias = matchModels(alias, "deepseek-max")[0];
  assert.equal(byAlias.row.isAlias, true);
  assert.deepEqual(cut(byAlias.row.name, byAlias.nameMarks), ["deepseek-max"]);
  const byTarget = matchModels(alias, "deepseek-v4.1")[0];
  assert.equal(byTarget.row.name, "deepseek-max");
  assert.deepEqual(cut(byTarget.row.targetId, byTarget.targetMarks), ["deepseek-v4.1"]);
  assert.deepEqual(matchModels(alias, "deepseek no-such-model"), []);
});

test("shortName drops an org prefix, keeps the tag and names non-default hosts", () => {
  const rows = [
    { name: "openrouter:vendor/model:Q4_K_M", host: "openrouter", id: "vendor/model:Q4_K_M", isDefaultHost: false },
    { name: "vendor/model:Q4_K_M", host: "", id: "vendor/model:Q4_K_M", isDefaultHost: true },
  ];
  assert.equal(shortName(rows[0], rows), "openrouter · model:Q4_K_M");
  assert.equal(shortName(rows[1], rows), "model:Q4_K_M");
});

test("shortName keeps a host-prefixed fallback and uses full names when short names clash", () => {
  const clash = [
    { name: "openrouter:vendor-a/model", host: "openrouter", id: "vendor-a/model", isDefaultHost: false },
    { name: "openrouter:vendor-b/model", host: "openrouter", id: "vendor-b/model", isDefaultHost: false },
  ];
  assert.equal(shortName(clash[0], clash), "openrouter:vendor-a/model");
  assert.equal(shortName(clash[1], clash), "openrouter:vendor-b/model");

  const fallback = { name: "openrouter:vendor/model:Q4", host: "", id: "openrouter:vendor/model:Q4", isDefaultHost: true };
  assert.equal(shortName(fallback, [fallback]), "openrouter · model:Q4");
  assert.equal(shortName(fallback, [fallback, {
    name: "openrouter:other/model:Q4", host: "openrouter", id: "other/model:Q4", isDefaultHost: false,
  }]), fallback.name);
});

test("modelRows carries a model's configured sampling", () => {
  const r = modelRows({ models: [{ name: "work:q", host: "work", id: "q", sampling: "temperature=0.6 (hosts.work)" }] });
  assert.equal(r[0].sampling, "temperature=0.6 (hosts.work)");
});

test("modelRows keeps a model's LLM context summary, and none that isn't one", () => {
  const summary = { strategy: "stale", strategy_source: "model_setting", strategy_where: "models: q" };
  const r = modelRows({ models: [{ name: "q", id: "q", llm_context: summary }, { name: "p", id: "p", llm_context: "stale" }] });
  assert.deepEqual(r[0].llm_context, summary);
  assert.equal("llm_context" in r[1], false);
});

test("modelRows keeps a model's thinking summary, and none that isn't one", () => {
  const summary = { level: "off", source: "models: q", own: null };
  const r = modelRows({ models: [{ name: "q", id: "q", thinking: summary }, { name: "p", id: "p", thinking: "off" }] });
  assert.deepEqual(r[0].thinking, summary);
  assert.equal("thinking" in r[1], false);
});

test("modelRows resolves each thinking levels_at index from the shared levels list", () => {
  const entry = { levels: ["off", "high"], runs_at: { medium: "high" }, model_default: "high" };
  const rows = modelRows({
    thinking_levels: [entry],
    models: [{ name: "q", id: "q", thinking: { level: "medium", levels_at: 0 } }],
    aliases: [{ name: "fast", ref: "main:q", host: "main", thinking: { level: "high", levels_at: 0 } }],
  });

  assert.deepEqual(rows[0].thinking, { level: "medium", levels_at: 0, ...entry });
  assert.deepEqual(rows[1].thinking, { level: "high", levels_at: 0, ...entry });
});

test("modelRows leaves thinking summaries unchanged without a levels list or a valid index", () => {
  const summary = { level: "high", levels_at: 1 };
  assert.deepEqual(modelRows({ models: [{ name: "old", id: "old", thinking: summary }] })[0].thinking, summary);
  assert.deepEqual(modelRows({
    thinking_levels: [{ levels: ["low"] }],
    models: [{ name: "new", id: "new", thinking: summary }],
  })[0].thinking, summary);
});

test("modelRows puts the server's unshifted default (host nil) in the default group, shown by its name", () => {
  const r = modelRows({ default: "openrouter:x", models: [
    { name: "openrouter:x", host: null, id: "openrouter:x" },
    { name: "llama-a", host: "llama", id: "llama-a" },
  ] });
  assert.deepEqual(r[0], { name: "openrouter:x", host: "", id: "openrouter:x", isDefaultHost: true });
  const groups = groupRows(r);
  assert.equal(groups.length, 1);
  assert.equal(groups[0].host, "llama");
  assert.deepEqual(groups[0].rows.map((x) => x.id), ["llama-a", "openrouter:x"]);
});

test("modelRows drops only an unshifted default that is also an alias", () => {
  const rows = modelRows({
    default: "dhigh",
    models: [{ name: "dhigh", host: null, id: "dhigh" }, { name: "main:other", host: "main", id: "other" }],
    aliases: [{ name: "dhigh", ref: "main:model", host: "main", effort: "high" }],
  });

  assert.deepEqual(rows.map((row) => row.name), ["main:other", "dhigh"]);
  const alias = rows.find((row) => row.isAlias);
  assert.equal(rowNote(alias, "dhigh"), "thinking high · default");
  assert.equal(pickModel(rows, "dhigh", null), "dhigh");
});

test("groupRows keeps the hosts' order, the default host first, ids A-Z inside a host", () => {
  const groups = groupRows(rows);
  assert.deepEqual(groups.map((g) => [g.host, g.isDefault]), [["llama", true], ["openrouter", false]]);
  assert.deepEqual(groups[0].rows.map((r) => r.id), ["gemma-4b", "qwen3.6-35b"]);
  assert.deepEqual(groups[1].rows.map((r) => r.id), [
    "~anthropic/claude-opus-latest", "anthropic/claude-sonnet-5.5", "deepseek/deepseek-v4.1",
    "deepseek/deepseek-v4.1-flash", "deepseek/deepseek-v4.1-flash-lite", "mistral/codestral-flash",
    "qwen/qwen3.6-35b",
  ]);
  assert.equal(groupRows([{ name: "d", host: "", id: "d", isDefaultHost: true }])[0].host, "default");
});

test("the user's 'deepseek4.1 fla' finds the v4.1 flash first", () => {
  const m = matchModels(rows, "deepseek4.1 fla");
  assert.deepEqual(ids(m), ["openrouter · deepseek/deepseek-v4.1-flash", "openrouter · deepseek/deepseek-v4.1-flash-lite"]);
  assert.deepEqual(cut(m[0].row.id, m[0].idMarks), ["deepseek", "4.1", "fla"]);
  assert.deepEqual(m[0].hostMarks, []);
});

test("'v4.1 flash' and 'openrouter deepseek' work, the host words marking the host", () => {
  assert.equal(ids(matchModels(rows, "v4.1 flash"))[0], "openrouter · deepseek/deepseek-v4.1-flash");
  const m = matchModels(rows, "openrouter deepseek");
  assert.deepEqual(ids(m), [
    "openrouter · deepseek/deepseek-v4.1", "openrouter · deepseek/deepseek-v4.1-flash",
    "openrouter · deepseek/deepseek-v4.1-flash-lite",
  ]);
  assert.deepEqual(cut("openrouter", m[0].hostMarks), ["openrouter"]);
  assert.deepEqual(cut(m[0].row.id, m[0].idMarks), ["deepseek"]);
});

test("a default-host row matched through its hidden host gets no host marks", () => {
  const m = matchModels(rows, "llama gemma");
  assert.deepEqual(ids(m), ["gemma-4b"]);
  assert.deepEqual(m[0].hostMarks, []);
  assert.deepEqual(cut("gemma-4b", m[0].idMarks), ["gemma"]);
});

test("a match at a segment start beats one mid-segment", () => {
  // The segment start wins although that id is the longer one.
  const r = [
    { name: "h:x/abcode", host: "h", id: "x/abcode", isDefaultHost: false },
    { name: "h:x/code-ab", host: "h", id: "x/code-ab", isDefaultHost: false },
  ];
  assert.deepEqual(matchModels(r, "code").map((x) => x.row.id), ["x/code-ab", "x/abcode"]);
});

test("every word must match", () => {
  assert.deepEqual(matchModels(rows, "deepseek sonnet"), []);
  assert.deepEqual(matchModels(rows, "zzz"), []);
});

test("a subsequence match ranks below a substring one; short words need a substring", () => {
  const r = [
    { name: "h:fxlxaxsxh", host: "h", id: "fxlxaxsxh", isDefaultHost: false },
    { name: "h:y-flash", host: "h", id: "y-flash-long-name", isDefaultHost: false },
  ];
  assert.deepEqual(matchModels(r, "flash").map((x) => x.row.id), ["y-flash-long-name", "fxlxaxsxh"]);
  assert.deepEqual(matchModels(r, "fx").map((x) => x.row.id), ["fxlxaxsxh"]);
  assert.deepEqual(matchModels(r, "fl").map((x) => x.row.id), ["y-flash-long-name"]);
});

test("the shorter id wins a tie, then the no-query order", () => {
  assert.deepEqual(ids(matchModels(rows, "flash")).slice(0, 2), [
    "openrouter · mistral/codestral-flash", "openrouter · deepseek/deepseek-v4.1-flash",
  ]);
});

test("an empty or blank query matches nothing to rank (the caller shows the groups)", () => {
  assert.deepEqual(matchModels(rows, "   "), []);
});

test("marks never overlap and line up with the shown text, case-insensitively", () => {
  const m = matchModels(rows, "DeepSeek deep");
  assert.deepEqual(cut(m[0].row.id, m[0].idMarks), ["deepseek"]);
});

test("the recent list: newest first, no duplicates (any case), capped, only offered names", () => {
  assert.equal(RECENT_KEY, "chi_model_recent");
  assert.deepEqual(pushRecent(["a", "b"], "c"), ["c", "a", "b"]);
  assert.deepEqual(pushRecent(["a", "B", "c"], "b"), ["b", "a", "c"]);
  assert.deepEqual(pushRecent(["1", "2", "3", "4", "5"], "6"), ["6", "1", "2", "3", "4"]);
  assert.deepEqual(pushRecent(null, "x"), ["x"]);
  assert.deepEqual(pushRecent(["x"], ""), ["x"]);
  const rec = recentRows(rows, ["gone:model", "OPENROUTER:deepseek/deepseek-v4.1-flash", "qwen3.6-35b", 7]);
  assert.deepEqual(rec.map((r) => r.name), ["openrouter:deepseek/deepseek-v4.1-flash", "qwen3.6-35b"]);
  assert.deepEqual(recentRows(rows, "junk"), []);
});

test("modelRows marks a row configured (declared under hosts.<name>.models) only when the server says so", () => {
  const r = modelRows({ models: [{ name: "work:rr/x", host: "work", id: "rr/x", configured: true },
                                 { name: "work:a", host: "work", id: "a" }] });
  assert.equal(r[0].configured, true);
  assert.equal("configured" in r[1], false);
});

test("groupRows puts a host's configured ids first, each part A-Z", () => {
  const r = modelRows({ models: [
    { name: "work:a", host: "work", id: "a" },
    { name: "work:rr/z", host: "work", id: "rr/z", configured: true },
    { name: "work:b", host: "work", id: "b" },
    { name: "work:rr/y", host: "work", id: "rr/y", configured: true },
  ] });
  assert.deepEqual(groupRows(r)[0].rows.map((row) => row.id), ["rr/y", "rr/z", "a", "b"]);
});

test("rowNote says default for the default, config for a configured row, default when both", () => {
  const configured = { name: "work:rr/x", host: "work", id: "rr/x", configured: true };
  assert.equal(rowNote(configured, "gemma"), "config");
  assert.equal(rowNote(configured, "work:rr/x"), "default");
  assert.equal(rowNote({ name: "gemma", host: "", id: "gemma" }, "gemma"), "default");
  assert.equal(rowNote({ name: "work:a", host: "work", id: "a" }, "gemma"), "");
});

test("rowTitle joins the sampling tooltip and where a configured row comes from", () => {
  assert.equal(rowTitle({ host: "work", configured: true, sampling: "temperature=0.6 (hosts.work)" }),
    "sampling: temperature=0.6 (hosts.work); served by config (hosts.work.models)");
  assert.equal(rowTitle({ host: "work", configured: true }), "served by config (hosts.work.models)");
  assert.equal(rowTitle({ host: "work", sampling: "top_p=0.9" }), "sampling: top_p=0.9");
  assert.equal(rowTitle({ host: "work" }), "");
  const both = { name: "work:rr/x", host: "work", id: "rr/x", configured: true };
  assert.equal(rowNote(both, "work:rr/x"), "default");
  assert.equal(rowTitle(both), "served by config (hosts.work.models)");
});

test("modelRows marks a row unavailable (its host failed to list) only when the server says so", () => {
  const r = modelRows({ models: [{ name: "down:rr/x", host: "down", id: "rr/x", configured: true, unavailable: true },
                                 { name: "work:a", host: "work", id: "a", unavailable: "yes" }] });
  assert.equal(r[0].unavailable, true);
  assert.equal("unavailable" in r[1], false);
});

test("groupRows marks a host unavailable only when every row of it is", () => {
  const r = modelRows({ models: [
    { name: "a", host: "llama", id: "a" },
    { name: "down:rr/x", host: "down", id: "rr/x", configured: true, unavailable: true },
    { name: "down:rr/y", host: "down", id: "rr/y", configured: true, unavailable: true },
  ] });
  assert.deepEqual(groupRows(r).map((g) => [g.host, g.unavailable]), [["llama", false], ["down", true]]);
});

test("rowNote and rowTitle say a row's host is down", () => {
  const down = { name: "down:rr/x", host: "down", id: "rr/x", configured: true, unavailable: true };
  assert.equal(rowNote(down, "gemma"), "config · host down");
  assert.equal(rowNote(down, "down:rr/x"), "default · host down");
  assert.equal(rowTitle(down),
    "served by config (hosts.down.models); host down didn't list its models (down?); a chat on it may fail");
});

test("modelsFailedText: why the start page has no model picker, and what a new session starts on", () => {
  assert.equal(modelsFailedText(new Error("Bad Gateway (502)")),
               "Can't list the models: Bad Gateway (502). A new session starts on the default model.");
});

test("modelsFailedText: silent in a session (no picker shown), after an aborted fetch and while the page unloads", () => {
  const down = new Error("Bad Gateway (502)");
  assert.equal(modelsFailedText(down, { startPage: false }), "");
  // + new session asked for the list: the start page shows next.
  assert.match(modelsFailedText(down, { startPage: false, asked: true }), /^Can't list the models/);
  assert.equal(modelsFailedText(Object.assign(new Error("aborted"), { name: "AbortError" })), "");
  assert.equal(modelsFailedText(new TypeError("Failed to fetch"), { leaving: true }), "");
});

// A host listing one model gets a "host:served" row (it follows that host).
const servedPayload = {
  default: "llama:served",
  default_host: "llama",
  models: [
    { name: "llama:served", host: "llama", id: "unsloth/Inkling-2-Mini-GGUF:UD-Q8_K_XL", served: true },
    { name: "unsloth/Inkling-2-Mini-GGUF:UD-Q8_K_XL", host: "llama", id: "unsloth/Inkling-2-Mini-GGUF:UD-Q8_K_XL" },
    { name: "lab:served", host: "lab", id: "q8", served: true },
    { name: "lab:q8", host: "lab", id: "q8" },
  ],
};

test("a served row shows the id served, runs on servedId, and sits with its host (the default one by default_host)", () => {
  const r = modelRows(servedPayload);
  assert.deepEqual(r[0], { name: "llama:served", host: "llama", id: "served", servedId: "unsloth/Inkling-2-Mini-GGUF:UD-Q8_K_XL", served: true, isDefaultHost: true });
  assert.equal(r[2].isDefaultHost, false);
  const groups = groupRows(r);
  assert.deepEqual(groups.map((g) => [g.host, g.rows.map((x) => x.name)]), [
    ["llama", ["llama:served", "unsloth/Inkling-2-Mini-GGUF:UD-Q8_K_XL"]], ["lab", ["lab:served", "lab:q8"]],
  ]);
});

test("a served row's note, title and button name what it runs on now; the real row of that id keeps its own", () => {
  const r = modelRows(servedPayload);
  assert.equal(rowNote(r[0], "llama:served"), "default · now Inkling-2-Mini-GGUF:UD-Q8_K_XL");
  assert.equal(rowNote(r[2], "llama:served"), "now q8");
  assert.match(rowTitle(r[2]), /^follows what host lab serves \(now q8, as of the hosts' last listing, ≤ 60 s\)/);
  assert.equal(shortName(r[0], r), "served (now Inkling-2-Mini-GGUF:UD-Q8_K_XL)");
  assert.equal(shortName(r[2], r), "lab · served (now q8)");
  assert.equal(shortName(r[3], r), "lab · q8");
  assert.equal(pickModel(r, servedPayload.default, null), "llama:served");
  assert.deepEqual(matchModels(r, "served").map((m) => m.row.name), ["llama:served", "lab:served"]);
});

test("a served row keeps its sampling, llm_context and thinking (the start page's ⚙ summaries)", () => {
  const llm = { strategy: "stale" };
  const thinking = { level: "low" };
  const [row] = modelRows({
    default_host: "lab",
    models: [{ name: "lab:served", host: "lab", id: "q8", served: true, sampling: "temperature=0.2", llm_context: llm, thinking }],
  });
  assert.deepEqual(row, {
    name: "lab:served", host: "lab", id: "served", servedId: "q8", served: true, isDefaultHost: true,
    sampling: "temperature=0.2", llm_context: llm, thinking,
  });
  assert.match(rowTitle(row), /; sampling: temperature=0\.2$/);
});
