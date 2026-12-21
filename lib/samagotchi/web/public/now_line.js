// A session card's line 2 when the session is somewhere (the summary's
// `now`, Web::SessionNow): its open question, the running turn's step,
// the last turn's answer, or how that turn ended. A delegate's row in its
// family's list has the same line under its title. Pure: lists_view.js draws
// it in place of the recap or first message, now_row.js in a row, and
// lists_view.js ticks the ages (tickNowAges) without drawing a list again.

const MARKS = { running: "▸", waiting: "?", done: "✓", failed: "✗", canceled: "■" };

// "12s", "4m", "2h", "3d": how long since +at+ (ISO); "" without one.
export function nowAge(at, nowMs = Date.now()) {
  const t = at ? Date.parse(at) : NaN;
  if (Number.isNaN(t)) return "";
  const secs = Math.max(0, Math.floor((nowMs - t) / 1000));
  if (secs < 60) return `${secs}s`;
  if (secs < 3600) return `${Math.floor(secs / 60)}m`;
  if (secs < 86400) return `${Math.floor(secs / 3600)}h`;
  return `${Math.floor(secs / 86400)}d`;
}

// The line's words, without its age: null when the session has no now
// line (the card keeps its recap). An approval's text already says
// "approve: <tool> `<command>`".
// @return null | {phase, text, tip, at}: text the card shows (its mark
//   first), tip the tooltip (the tool too), at the age's start (running
//   and waiting only; null: no age)
export function nowLine(now) {
  if (!now || !MARKS[now.phase]) return null;
  const words = (now.text || "").trim();
  let text;
  if (now.phase === "running") text = words || "working";
  else if (now.phase === "waiting") text = words || "waiting for you";
  else if (now.phase === "done") text = words;
  else if (now.phase === "failed") text = words ? `failed: ${words}` : "failed";
  else text = words ? `canceled: ${words}` : "canceled";
  if (!text) return null;
  const tip = now.phase === "running" && now.tool && words ? `${now.tool}: ${words}` : text;
  const ages = now.phase === "running" || now.phase === "waiting";
  const approval = now.phase === "waiting" && now.kind === "approval" && words;
  return { phase: now.phase, text: approval ? text : `${MARKS[now.phase]} ${text}`, tip, at: ages && now.at ? now.at : null };
}

// The age as the line ends with it: " · 12s", "" without one.
export function nowAgeText(at, nowMs = Date.now()) {
  const age = nowAge(at, nowMs);
  return age ? ` \u00b7 ${age}` : "";
}

// Each drawn now line's age, written again in place (+root+'s
// `.now-age[data-at]`): a card's other nodes stay (hover, rename, fades).
// Nothing while the page is hidden (a tab behind, a phone's locked screen):
// the next tick after it shows again catches up.
export function tickNowAges(root, nowMs = Date.now()) {
  if (!root || root.ownerDocument?.hidden) return;
  for (const el of root.querySelectorAll(".now-age[data-at]")) {
    const age = nowAge(el.dataset.at, nowMs);
    const text = age ? ` · ${age}` : "";
    if (el.textContent !== text) el.textContent = text;
  }
}
