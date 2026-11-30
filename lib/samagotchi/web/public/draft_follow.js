// A draft follows a continue made anywhere: the terminal's /continue, a
// chain schedule, chi send --continues, another tab. This tab's own
// Continue → hands its draft over itself (session_actions.js, with the
// opener); a continue made elsewhere shows up here only as the next link's
// card in the hub's list (its `continues`), so app.js asks, on each hub
// snapshot and session event and when a session is left (session_view.js
// forgetSession), which drafts to hand over: drafts.follow(from, to), no
// opener (a next link with a draft of its own keeps it).
//
// A module of its own: new exports go in new modules (web-frontend.md).
import { chainLinks } from "./chains.js";

// The [from, to] pairs to hand over: for each listed session that continues
// +from+, the newest listed link of +from+'s chain (chains.js chainLinks, the
// first-created rule), so A → A' → A'' takes A's draft to A'' in one pass.
// +skip(id)+: a session whose draft stays where it is (the one on view: its
// box is never emptied under the user; this tab's in-flight Continue →).
// +has(id)+: whether the session's draft holds anything. Each +from+ once.
export function continuedDrafts(sessions, { skip = () => false, has = () => false } = {}) {
  const pairs = [];
  const seen = new Set();
  const byId = new Map(sessions.map((s) => [s.id, s]));
  for (const s of sessions) {
    const from = s.continues;
    if (!from || from === s.id || seen.has(from)) continue;
    seen.add(from);
    if (skip(from) || !has(from)) continue;
    // A link the list doesn't hold (deleted: its draft is dropped, or swept) is none.
    const to = chainLinks(sessions, from, undefined, byId).at(-1)?.id;
    if (to && to !== from) pairs.push([from, to]);
  }
  return pairs;
}
