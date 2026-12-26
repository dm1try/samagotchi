// A page's table as data (docs/pages.md): a cell's shown text, the sort and
// the phone's key columns. Pure: page_table.js draws them. The cells stay
// raw in the stored page (a number is a number; a whole one past 2^53 is a
// BigInt here, exact_json.js), so the sort compares numbers as numbers; the
// words follow `chi page run`'s summary
// (Pages::TextForm.cell): money $0.0000, count 1.2k / 3.4M, session the id's
// first 8 characters, nil —.
import { cellSessionId, shortSessionId } from "./page_session_cell.js";

export const BLANK = "—";

// Money and counts round halves up in whole units, the arithmetic of
// Pages::TextForm, so both print the same text
// (spec/fixtures/page_cell_cases.json runs on both).
function moneyText(value) {
  // A whole number as it is: a large one's ten-thousandths are past 2^53.
  if (typeof value === "bigint" || Number.isSafeInteger(value)) return `$${value}.0000`;
  const scaled = Math.round(Math.abs(value) * 10_000);
  return `$${value < 0 ? "-" : ""}${Math.floor(scaled / 10_000)}.${String(scaled % 10_000).padStart(4, "0")}`;
}

// 1.2k / 3.4M; under 1000 as it is (Pages::TextForm.count).
export function countText(value) {
  const size = Math.abs(value);
  if (size < 1000) return String(value);
  const [tenths, unit] = size < 1_000_000 ? [Math.round(size / 100), "k"] : [Math.round(size / 100_000), "M"];
  const tenth = tenths % 10;
  return `${value < 0 ? "-" : ""}${Math.floor(tenths / 10)}${tenth ? `.${tenth}` : ""}${unit}`;
}

const isNumber = (value) => typeof value === "number" || typeof value === "bigint";

// A cell as the page shows it.
export function cellText(value, format) {
  if (value === null || value === undefined) return BLANK;
  const session = cellSessionId(value, format);
  if (session) return shortSessionId(session);
  if (!isNumber(value)) return String(value);
  if (format === "money") return moneyText(value);
  if (format === "count") return countText(Number(value));
  return String(value);
}

// Whether column +index+ holds numbers (a number's format, or every cell that
// isn't blank a number): right-aligned, sorted high first.
export function numericColumn(block, index) {
  const column = block.columns[index] || {};
  if (column.format === "money" || column.format === "count") return true;
  const cells = (block.rows || []).map((row) => row[index]).filter((v) => v !== null && v !== undefined);
  return cells.length > 0 && cells.every(isNumber);
}

// The rows sorted by column +index+, +dir+ "asc" or "desc": numbers before
// text (numbers as numbers, text by locale), blanks last either way, rows
// that compare equal in their order (stable). The total is no row: it stays
// at the bottom. A null +index+ keeps the script's order.
export function sortRows(rows, index, dir = "asc") {
  if (index === null || index === undefined) return rows.slice();
  const sign = dir === "desc" ? -1 : 1;
  const rank = (v) => {
    if (v === null || v === undefined || v === "") return 2;
    return isNumber(v) ? 0 : 1;
  };
  return rows.map((row, at) => ({ row, at })).sort((a, b) => {
    const x = a.row[index];
    const y = b.row[index];
    const rx = rank(x);
    const ry = rank(y);
    if (rx !== ry) return rx - ry;
    let order = 0;
    if (rx === 0) order = Number(x > y) - Number(x < y); // no x - y: it throws for a BigInt and a number
    else if (rx === 1) order = String(x).localeCompare(String(y));
    return order === 0 ? a.at - b.at : sign * order;
  }).map(({ row }) => row);
}

// The next sort after a click on column +index+: a new column starts high
// first for numbers and A to Z for text; the same column flips.
export function nextSort(sort, index, numeric) {
  if (sort && sort.index === index) return { index, dir: sort.dir === "desc" ? "asc" : "desc" };
  return { index, dir: numeric ? "desc" : "asc" };
}

// The columns a phone's row shows besides the first: those the script (or
// the builder's default) marked key_column; the rest open on a tap.
// @return {keys: [index], rest: [index]}
export function phoneColumns(block) {
  const keys = [];
  const rest = [];
  (block.columns || []).forEach((column, i) => {
    if (i === 0) return;
    (column.key_column ? keys : rest).push(i);
  });
  return { keys, rest };
}
