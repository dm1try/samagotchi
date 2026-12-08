// The words of a closed opening (a turn's opening the owner didn't type: an
// agent's, a schedule's, a child brief, a plugin's, chi send's; the server's
// `agent` mark, data-agent) and of a delegate report, and whether one takes a
// row at all (docs/internals/web-frontend.md, How each kind starts). Its row
// (agent_rows.js) and its run line's segment (agent_runs.js) read the same
// words.
//
// A module of its own: static JS is cached at unversioned URLs, and a new
// export on an old module would blank the page. It imports only names
// answer_fold.js exported in the last release.
import { foldLabel, lineCount } from "./answer_fold.js";

// A row's label, at most this long (agent_rows.js's LABEL_CHARS): an item
// no longer than this on one line is as short as its row.
export const ROW_LABEL_CHARS = 160;

const FENCE = /^\s*(```|~~~)/;
const QUOTE = /^\s*>/;

// A delegate report (data-source "delegate_report"), not an opening.
export const isDelegateReport = (bubble) => bubble?.getAttribute?.("data-source") === "delegate_report";

// An opening's first line as sent, for its row and its segment: the first
// line that is not a quote line (`> …`) and not a code fence or inside one;
// "" when there is none (the row says the sender and the size alone).
export function openingLine(text) {
  let fenced = false;
  for (const line of String(text ?? "").replace(/\r\n?/g, "\n").split("\n")) {
    if (FENCE.test(line)) {
      fenced = !fenced;
      continue;
    }
    if (fenced || !line.trim() || QUOTE.test(line)) continue;
    return foldLabel(line, { display: true });
  }
  return "";
}

// Whether a closed item of +text+ (a report, an opening) takes a row: more
// than one line, or one longer than a row's label (so any line an answer's
// fold would take: answer_fold.js foldable). A short one-line item just
// shows, as short as its row.
export function takesRow(text) {
  const s = String(text ?? "").trim();
  return lineCount(s) > 1 || s.length > ROW_LABEL_CHARS;
}
