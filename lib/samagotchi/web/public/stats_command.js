// /stats in the owner's open session: a command bubble with the text chi web
// made (GET /api/sessions/:id/stats, its text: the terminal's own words, so
// a new line there shows here with no page work). A picture of that moment:
// /stats again gives a new one. A participant and the start page get
// commands.js' words instead (send_turn.js decides).

import { methodApi } from "./method_api.js";
import { stillOn } from "./latest.js";

// Whether +line+ is /stats, as webLocalReply (commands.js) reads it: any
// case, words after it ignored.
export function isStatsLine(line) {
  return /^\s*\/stats(?:\s|$)/i.test(String(line ?? ""));
}

// @return a Promise of {session_id, metrics, text}; a refusal throws the
//   server's words (methodApi)
export function getStats(id, opts) {
  return methodApi("GET", `/api/sessions/${encodeURIComponent(id)}/stats`, undefined, opts);
}

// deps:
//   session()        the open session's id
//   ownedByTui()     a plain terminal holds it: the button stays off
//   composer         send_turn.js': button, text(key), clear(key), focus()
//   addCommandBubble(view)
//   read(id)         the route's read (specs)
// @return {show(key, line)} key: the session it was typed in. The button is
//   off while the read is out (the draft stays until the answer); an answer
//   for a session no longer open draws nothing.
export function createStatsCommand({ session, ownedByTui, composer, addCommandBubble, read = getStats }) {
  // The sessions whose read is out: a second Enter asks nothing more.
  const asking = new Set();

  async function show(key, line) {
    if (asking.has(key)) return;
    asking.add(key);
    const still = stillOn(session, key);
    const typed = composer.text(key);
    composer.button.disabled = true;
    try {
      const { text } = await read(key);
      if (!still()) return;
      addCommandBubble({ label: null, line, text });
      if (composer.text(key) === typed) composer.clear(key);
    } catch (e) {
      if (still()) addCommandBubble({ label: null, line, text: e.message, failed: true });
    } finally {
      asking.delete(key);
      composer.button.disabled = ownedByTui();
      composer.focus();
    }
  }

  return { show };
}
