// A page table's `session` column (docs/pages.md): which of its cells name a
// session. Only a full id does (chi web opens a session by its full id); any
// other cell there is its text. The same rule as Pages::SESSION_ID and
// Pages::TextForm.cell. Pure: page_table_model.js has the shown text,
// page_table.js draws the link.
const SESSION_ID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/;

// The session a cell names, or null.
export function cellSessionId(value, format) {
  return format === "session" && typeof value === "string" && SESSION_ID.test(value) ? value : null;
}

// Its shown text: the id's first 8 characters.
export function shortSessionId(id) {
  return id.slice(0, 8);
}
