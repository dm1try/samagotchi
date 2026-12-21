// Whether a page ran again since the result on screen, somewhere else (a
// terminal, an agent, a schedule, another tab), and the words that say so.
// Pure; page_view.js works it out at each draw and stores nothing. The two
// sides are the page's JSON (GET /api/pages/NAME: +ran_at+, +error.at+) and
// its row in the list (GET /api/pages: +ran_at+, +failed_at+). Times are in
// whole seconds: two runs in the same second count as one.

const time = (iso) => {
  const t = iso ? Date.parse(iso) : NaN;
  return Number.isNaN(t) ? null : t;
};

// When the last run ended, good or failed, in ms; null for one that never
// ran. +page+: the page's JSON or its row in the list.
export function lastRunAt(page) {
  const times = [time(page?.ran_at), time(page?.failed_at ?? page?.error?.at)].filter((t) => t !== null);
  return times.length ? Math.max(...times) : null;
}

// What the newer run was: "result", "failed", or null when +row+'s last run
// isn't later than +page+'s ("later than", not "different": a list read
// before the page's own Refresh is older, not news). No row is no news.
export function newerRun(page, row) {
  const listed = lastRunAt(row);
  if (!page || listed === null) return null;
  const shown = lastRunAt(page);
  if (shown !== null && listed <= shown) return null;
  return row.state === "failed" ? "failed" : "result";
}

// The line's words for newerRun's answer.
export function newerText(newer) {
  return newer === "failed" ? "the last run failed, tap to see" : "new result, tap to see";
}
