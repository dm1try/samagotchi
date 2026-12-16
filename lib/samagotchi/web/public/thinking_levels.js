// The model list shared by the start page's picker and the session settings
// panel: the latter uses it when an older worker has no levels in its summary.

import { modelRows } from "./model_pick.js";

let rows = [];
const listeners = new Set();

export function setThinkingModels(payload) {
  rows = modelRows(payload);
  for (const listener of [...listeners]) listener();
}

export function thinkingModelFor(model, alias = null) {
  if (alias) {
    const row = rows.find((item) => item.isAlias && item.name === alias);
    if (row) return row.thinking || null;
  }

  const ref = String(model || "");
  const defaultRow = rows.find((item) => !item.isAlias && item.isDefaultHost && item.id === ref);
  if (defaultRow) return defaultRow.thinking || null;

  const colon = ref.indexOf(":");
  if (colon > 0) {
    const host = ref.slice(0, colon);
    const id = ref.slice(colon + 1);
    const row = rows.find((item) => !item.isAlias && item.host === host && item.id === id);
    return row?.thinking || null;
  }
  return null;
}

export function watchThinkingModels(listener) {
  listeners.add(listener);
  return () => listeners.delete(listener);
}
