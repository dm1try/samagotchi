// /continue [TASK] in the composer (pure; the terminal's twin is
// continue_line.rb): the open session goes on in a new one, as the session
// bar's continue → does it (session_actions.js continueSelected), and TASK is
// that one's first message (send_turn.js). The page's own command: the
// continue stops the session's worker, so no worker runs it.
// A module of its own: new exports go in new modules (web-frontend.md).

// A /cut or /queue before it with no turn running: the text alone counts.
const LINE = /^\s*(?:\/(?:cut|queue)\s+)?\/continue(?:\s+([\s\S]*))?$/;

// The TASK of a /continue line, trimmed ("" for the bare word); null when
// +text+ isn't one.
export function continueTask(text) {
  const match = LINE.exec(String(text ?? ""));
  return match ? (match[1] ?? "").trim() : null;
}

// Whether +task+ is only an answer to the step limit, which /continue was
// until 0.230 (/more now): never a TASK.
export const answersStepLimit = (task) => /^(?:yes|y|no|n)$/i.test(task);

// What the page says to those, and to any /continue while the step-limit
// question waits (ContinueLine::STEP_LIMIT).
export const STEP_LIMIT_WORDS = "the step limit is answered with /more (goes on here) or /more no (stops); "
  + "after that, /continue TASK starts a new session with TASK";
export const START_PAGE_WORDS = "No session is open to continue. Send the task alone: it starts a new session";
export const PARTICIPANT_WORDS = "/continue: only the session's owner can continue it in a new one";
