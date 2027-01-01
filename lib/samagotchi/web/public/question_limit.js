// A question that closes by itself when nobody answers: its words, from its
// own closes_after (minutes, given by its asker: UnansweredLimit.minutes;
// none: it waits for good).
function minutesOf(pq) {
  const minutes = Number(pq?.closes_after) || 0;
  return minutes > 0 ? `${minutes} min` : "";
}

// The open card's line; "" for one that waits for good.
export function closesText(pq) {
  const minutes = minutesOf(pq);
  return minutes && `Closes ${minutes} after it was asked if nobody answers`;
}

// What the closed card says (UnansweredLimit::REASON): never a deny.
export function unansweredText(pq, approval, relay = null) {
  if (relay && pq.relay.outlives_card) return `Nobody answered here in ${minutesOf(pq) || "time"}: still open in ${relay.who}`;
  return `Nobody answered in ${minutesOf(pq) || "time"}${approval ? ": not run" : ""}`;
}
