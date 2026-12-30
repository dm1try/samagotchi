// What a failed send's notice says, by where its line went (drafts.js settle's
// outcome). A line back under other text goes with a new id at the next Enter,
// so nothing may promise there that it won't run twice.

// Whether chi web's answer says that the line wasn't taken (a 4xx). No answer
// or a 5xx: the first try may yet run.
export const notTaken = (error) => error?.status >= 400 && error.status < 500;

const CHECK = "chi may already have it: check the session before you send it";
export const NOT_KEPT = "The line isn't kept: its words are private, and the box has other text. Type it again";

const named = (to) => (to ? `Your message to ${to}` : "Your message");

export const mayHaveIt = (to = "") => `${named(to)} is back in its draft, with the text that was there. ${CHECK}`;

// +words+: what is said when Enter is the same send, or when chi surely doesn't
// have the line (+sure+); +bare+: the same without a word about the draft, for
// a line that isn't there; +to+: its session, when it isn't the one on view.
export function failedText(outcome, words, { bare = words, sure = false, to = "" } = {}) {
  if (outcome === "lost") return sure ? `${bare.replace(/[.\s]+$/, "")}. ${NOT_KEPT}` : `Nobody can say whether ${named(to).replace("Your", "your")} got through. ${NOT_KEPT}; ${CHECK}`;
  if (outcome === "taken") return `Another tab dealt with ${named(to).replace("Your", "your")}: check the session`;
  if (outcome === "carried") return `${bare.replace(/[.\s]+$/, "")}. Your message moved with its draft`;
  if (outcome === "gone") return bare;
  if (sure) return words;
  if (outcome === "under") return mayHaveIt(to);
  if (outcome === "held") return `${named(to)} is still in its draft, with what was typed since. ${CHECK}`;
  if (outcome === "later") return `${named(to)} goes back into its draft once the next one is answered. ${CHECK}`;
  return words;
}
