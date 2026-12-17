// Model-row lookup and messaging shared by the start page and session panels.
import { DEFAULT } from "./level_chip.js";

export function thinkingModelFor(rows, model, alias = null) {
  const list = Array.isArray(rows) ? rows : [];
  if (alias) {
    const row = list.find((item) => item.isAlias && item.name === alias);
    if (row) return row.thinking || null;
  }

  const ref = String(model || "");
  const defaultRow = list.find((item) => !item.isAlias && item.isDefaultHost && item.id === ref);
  if (defaultRow) return defaultRow.thinking || null;

  const colon = ref.indexOf(":");
  if (colon > 0) {
    const host = ref.slice(0, colon);
    const id = ref.slice(colon + 1);
    const row = list.find((item) => !item.isAlias && item.host === host && item.id === id);
    return row?.thinking || null;
  }
  return null;
}

export function thinkingNote(summary, choice = null, id = "sset-thinking-level-note") {
  const asked = choice && choice !== DEFAULT
    ? choice : summary?.level === DEFAULT ? summary.model_default : summary?.level;
  const sent = asked && summary?.runs_at?.[asked];
  if (!sent) return null;

  let text;
  if (summary.why === "not_offered") {
    text = `This model has no ${asked}: it runs at ${sent}, the nearest.`;
    if (choice && choice !== DEFAULT) text += ` Back on a model with ${asked}, it is ${asked} again.`;
  } else if (summary.why === "unlisted") {
    text = `This host doesn't say which levels the model takes: ${asked} runs at ${sent}.`;
  } else if (summary.why === "failed") {
    text = `The host's model list couldn't be read: ${asked} runs at ${sent} for now.`;
  } else {
    return null;
  }
  return { id, text };
}
