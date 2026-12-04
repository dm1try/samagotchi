// The schedules waiting on a session as the page says them: its summary's
// schedule_marks (the session hub's, Schedules.shown_marks: {id, title,
// skips, max_skips, kind, reason}), each one sentence. The open session's
// notice strip under the bar (info_bar.js scheduleNoticeTemplate) and the
// card's ⏸ schedule badge (lists_view.js) say the same words. The server
// classifies a mark (kind: stopped, open_tab, other), so nothing here
// matches words. Pure: spec/web/public/info_bar_model.test.js.

export const SCHEDULE_ICON = "⏸";
export const SCHEDULE_BADGE_TEXT = `${SCHEDULE_ICON} schedule`;

// "title" when it has one, else its short id.
function scheduleName(mark) {
  return mark.title ? `"${mark.title}"` : String(mark.id || "").slice(0, 8);
}

const sentence = (text) => (/[.!?]$/.test(text) ? text : `${text}.`);

// One mark's line: {id, text, after (a second sentence, "" for none),
// start (a stopped session: Start starts it)}.
export function scheduleLine(mark) {
  const name = `Schedule ${scheduleName(mark)}`;
  const skipped = `${name} skipped ${mark.skips} of ${mark.max_skips}`;
  const line = (text, after = "") => ({ id: mark.id, text, after, start: mark.kind === "stopped" });
  if (mark.kind === "stopped") {
    return line(mark.skips > 0 ? `${skipped}: this session is stopped.` : `${name} waits: it skips while this session is stopped.`);
  }
  if (mark.kind === "open_tab") return line(`${skipped}: a terminal or a web tab is open on it.`, "It runs once you leave.");
  return line(mark.reason ? `${skipped}: ${sentence(String(mark.reason))}` : `${skipped}.`);
}

// The lines of +marks+ (a card's schedule_marks; missing on an older chi
// web's card: none), in the server's order (the earliest due first). One
// Start is enough: only the first line that may start the session has it.
export function scheduleLines(marks) {
  if (!Array.isArray(marks)) return [];
  let started = false;
  return marks.filter((mark) => mark && mark.id).map((mark) => {
    const line = scheduleLine(mark);
    if (line.start && started) return { ...line, start: false };
    started ||= line.start;
    return line;
  });
}

// The card's badge, or null: its tooltip the lines' sentences.
export function scheduleBadge(marks) {
  const lines = scheduleLines(marks);
  if (!lines.length) return null;
  return { text: SCHEDULE_BADGE_TEXT, title: lines.map((l) => (l.after ? `${l.text} ${l.after}` : l.text)).join("\n") };
}
