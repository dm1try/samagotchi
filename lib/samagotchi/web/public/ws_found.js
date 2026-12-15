import { html, nothing } from "./vendor/lit-html.js";
import { stepTag } from "./working_set.js";

export function foundTemplate(found, doc = document) {
  if (!found || typeof found !== "object" || !found.tool) return nothing;
  const tool = String(found.tool);
  let tag = null;
  const toolId = found.tool_id == null ? "" : String(found.tool_id);
  if (toolId) {
    for (const row of doc.querySelectorAll(".activity-row[data-tool-id]")) {
      if (row.dataset.toolId !== toolId) continue;
      const block = row.closest(".turn-work");
      const place = String(row.dataset.at || "").split(".").map(Number);
      if (block && place.length === 2 && place.every(Number.isFinite) && Number.isFinite(Number(block.dataset.turn))) {
        const at = { turn: Number(block.dataset.turn), step: place[0], row: place[1] };
        tag = html`<button type="button" class="ws-found-tag ws-step p" data-ws="jump" data-at=${`${at.turn}.${at.step}.${at.row}`} title="go to the finding call">${stepTag({ at }, { session: true })}</button>`;
      }
      break;
    }
  }
  if (!tag) {
    const step = Number(found.step);
    tag = Number.isFinite(step) ? html`<span class="ws-found-step">step ${step}</span>` : nothing;
  }
  return html`<div class="ws-found" role="note">found by <span class="ws-found-tool">${tool}</span>${tag ? html` · ${tag}` : nothing}</div>`;
}
