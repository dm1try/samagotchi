// A schedule's name as the page says it: its title in quotes, else its short
// id (the first 8 characters). Two callers say it the same way, and must not
// drift: the schedules a stop leaves waiting (stop_sheet.js scheduleWords,
// the sheet's line and the plain confirm) and the waiting marks' lines
// (schedule_marks.js scheduleLine, the notice strip and the card's badge).
// Pure.
//
// A new module: the export ratchet refuses new exports on existing modules
// (docs/internals/web-frontend.md, "New exports go in new modules").

export function scheduleName(item) {
  const title = String(item?.title ?? "").trim();
  return title ? `"${title}"` : String(item?.id ?? "").slice(0, 8);
}