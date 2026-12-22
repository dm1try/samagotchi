// What a session's address says beside its id when chi made it to be opened:
// #/s/<id>?from=push (a push, or a tab's own notification) and
// ?from=away, with &at=answer for a session that finished while the owner
// was away (docs/internals/web-push.md, While you were away). views.js reads
// it once and takes it out of the address, so a reload or a copied link is a
// plain one. An older page ignores it (route.js).

const FROM = ["push", "away"];

// @return {hash, answer} or null for a plain address: +hash+ the address
//   without it (a claim link's own words stay), +answer+ open at the last
//   answer's start
export function openAddress(hash) {
  const at = /^(#\/s\/[^/?#]+)\?(.*)$/.exec(hash || "");
  if (!at) return null;
  const params = new URLSearchParams(at[2]);
  if (!FROM.includes(params.get("from"))) return null;
  const answer = params.get("at") === "answer";
  params.delete("from");
  params.delete("at");
  const rest = params.toString();
  return { hash: rest ? `${at[1]}?${rest}` : at[1], answer };
}
