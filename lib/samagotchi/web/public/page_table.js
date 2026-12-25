// A page's table block as a lit template (docs/pages.md; page_table_model.js
// has its rules). Desktop: a real <table> in a box that scrolls sideways
// when it must, a column header sorts by that column (aria-sort), numbers
// right-aligned in tabular figures, the total row at the bottom whatever
// the sort, "N more rows were dropped" under it. Phone (decision D2 A): each
// row shows its first column and the key columns, and a tap opens the rest
// as label and value lines; rows keep the script's order there (no sort on
// a phone); the total is the last row. A `session` cell is a plain link to that
// session (page_session_cell.js says which cells), except inside a phone row's
// button, where a link can't be: there it is text, and the opened part lists
// the cell with its link. The browser follows the link (views.js reads the new
// hash), so Back returns to the page. The view (page_view.js) keeps the sort
// and the opened rows; a cell reaches the page as text only.
import { html, nothing } from "./vendor/lit-html.js";
import { cellSessionId } from "./page_session_cell.js";
import { BLANK, cellText, numericColumn, phoneColumns, sortRows } from "./page_table_model.js";
import { sessionHash } from "./route.js";

const ARIA = { asc: "ascending", desc: "descending" };
const ARROW = { asc: " ↑", desc: " ↓" };

function sessionOf(row, index, block) {
  return cellSessionId(row?.[index], block.columns[index]?.format);
}

// +links+: false inside a button.
function cell(row, index, block, { links = true } = {}) {
  const text = cellText(row?.[index], block.columns[index]?.format);
  const session = links ? sessionOf(row, index, block) : null;
  if (session) return html`<a class="pg-session" href=${sessionHash(session)}>${text}</a>`;
  return text === BLANK ? html`<span class="pg-blank">${BLANK}</span>` : text;
}

function droppedLine(block) {
  const n = Number(block.dropped) || 0;
  if (n <= 0) return nothing;
  return html`<div class="pg-note">${n === 1 ? "1 more row was dropped" : `${n} more rows were dropped`}</div>`;
}

function desktop(block, { sort, onSort }) {
  const columns = block.columns || [];
  const numeric = columns.map((_c, i) => numericColumn(block, i));
  const rows = sortRows(block.rows || [], sort ? sort.index : null, sort?.dir);
  const cls = (i) => (numeric[i] && i > 0 ? "pg-num" : "");
  const line = (row, className = "") => html`<tr class=${className}>${columns.map((_c, i) => html`<td class=${cls(i)}>${cell(row, i, block)}</td>`)}</tr>`;
  return html`<div class="pg-table">
    <div class="pg-scroll"><table>
      <thead><tr>${columns.map((column, i) => {
        const on = sort && sort.index === i ? sort.dir : null;
        return html`<th class=${cls(i)} aria-sort=${on ? ARIA[on] : nothing}><button type="button" class="pg-sort"
          @click=${() => onSort(i, numeric[i])}>${String(column.label ?? column.key ?? "")}${on ? ARROW[on] : ""}</button></th>`;
      })}</tr></thead>
      <tbody>${rows.map((row) => line(row))}</tbody>
      ${Array.isArray(block.total) ? html`<tfoot>${line(block.total, "pg-total")}</tfoot>` : nothing}
    </table></div>
    ${droppedLine(block)}
  </div>`;
}

function phone(block, { opened, onToggle }) {
  const columns = block.columns || [];
  const { keys, rest } = phoneColumns(block);
  const label = (i) => String(columns[i]?.label ?? columns[i]?.key ?? "");
  const shown = (row, opts) => html`<span class="pg-k">${cell(row, 0, block, opts)}</span>${keys.map((i) => html`<span class="pg-kv"><span class="pg-lab">${label(i)}</span>${cell(row, i, block, opts)}</span>`)}`;
  // What a tap opens: the hidden columns and the row's sessions, in column order.
  const inside = (row) => columns.map((_c, i) => i).filter((i) => rest.includes(i) || sessionOf(row, i, block));
  const style = `--pg-keys:${keys.length}`;
  return html`<div class="pg-table">
    <div class="pg-rows" role="list">
      ${(block.rows || []).map((row, r) => {
        const open = opened.has(r);
        if (!rest.length) return html`<div class="pg-row" role="listitem"><div class="pg-row-main" style=${style}>${shown(row)}</div></div>`;
        return html`<div class="pg-row ${open ? "open" : ""}" role="listitem">
          <button type="button" class="pg-row-main" style=${style} aria-expanded=${open ? "true" : "false"}
            @click=${() => onToggle(r)}>${shown(row, { links: false })}</button>
          ${open ? html`<div class="pg-cells">${inside(row).map((i) => html`<span><em>${label(i)}</em>${cell(row, i, block)}</span>`)}</div>` : nothing}
        </div>`;
      })}
      ${Array.isArray(block.total) ? html`<div class="pg-row pg-total" role="listitem"><div class="pg-row-main" style=${style}>${shown(block.total)}</div></div>` : nothing}
    </div>
    ${droppedLine(block)}
  </div>`;
}

// +phone+: the page's phone width; +sort+ {index, dir} or null and
// +onSort(index, numeric)+; +opened+ a Set of opened rows and +onToggle(row)+.
export function tableTemplate(block, { phone: narrow = false, sort = null, onSort = () => {}, opened = new Set(), onToggle = () => {} } = {}) {
  return narrow ? phone(block, { opened, onToggle }) : desktop(block, { sort, onSort });
}
