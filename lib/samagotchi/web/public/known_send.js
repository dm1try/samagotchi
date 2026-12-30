// chi web's answer to a line it has already (known: true, KnownInput's
// state), as what the page does: the line is in the conversation or ran, so it
// leaves the box; or it didn't get through (+back+), so it stays there, for a
// new send with a new id.
//
// @param ack the 202's body
// @return null for a line taken now; else {back, command, text}: +text+: what
//   to say, null when the conversation shows it
const BACK = {
  removed: "It was taken back before it ran. Enter sends it again.",
  failed: "chi had it already and its turn failed. Enter sends it again.",
  unknown: "It had started when its worker stopped: chi can't say how it ended. Enter runs it again.",
};

export function knownSend(ack) {
  if (!ack?.known) return null;
  const command = !!(ack.command_id || ack.outcome);
  if (BACK[ack.state]) return { back: true, command, text: BACK[ack.state] };
  // A shell line and its output are in the conversation; another command's
  // answer was only shown.
  const text = command && ack.state === "done" ? (ack.outcome === "failed" ? "already ran, and failed" : "already ran") : null;
  return { back: false, command, text };
}
