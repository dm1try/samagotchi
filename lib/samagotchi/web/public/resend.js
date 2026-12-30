import { cantText } from "./format.js";
import { restoredChips } from "./images.js";
import { knownSend } from "./known_send.js";
import { forgetUnanswered, fresh, isUnanswered, unanswered } from "./unanswered.js";

// The lines an earlier page left without an answer (unanswered.js), as this
// page loads. One sent in the last minute goes again with its id, into its own
// session, open or not: chi runs it once, whether the first try got there or
// not (KnownInput). An older one, and one that is refused, goes back into its
// session's draft; there its id holds only while it is alone. The page doesn't move; the open session shows the line as
// it shows any other client's.
//
// @param drafts     drafts.js's (giveBack)
// @param api        {sendTurn, sendCommand, getSession} (data.js)
// @param who        whose page this is: only its own lines (unanswered.js)
// @param session    () the open session's id
// @param sentIds    restore.js's: this page's own turns
// @param actions    () message_actions.js's, or null
// @param addCommandBubble bubbles.js's
// @param select, followWokenWorker, resync, refreshHistory, toast: send_turn.js's
// @return {run()} resolves once each line has its answer
export function createResend({
  drafts, api, clientId, who = "owner", session, sentIds, leaving = { soon: () => false }, actions = () => null,
  addCommandBubble, select, followWokenWorker, resync, refreshHistory, toast,
}) {
  const shortOf = (id) => id.slice(0, 8);

  function say(entry, words) {
    const elsewhere = session() !== entry.session;
    toast(words, elsewhere ? { label: "Open", run: () => select(entry.session) } : null, { sticky: true });
  }

  // +words(same)+: what to say; +same+: Enter is the same send to chi. Under
  // other text it is a new one, which chi can't tell from the first try.
  function giveBack(entry, words) {
    // Answered meanwhile in another tab: nothing to give back.
    if (!isUnanswered(entry.id)) return;
    const said = words(drafts.giveBack(entry.session, entry, restoredChips(entry.session, entry.request?.images)));
    if (said) say(entry, said);
  }

  const mayHaveIt = (entry) => `Your message to ${shortOf(entry.session)} is back in its draft, with the text that was there. chi may already have it: check the session before you send it`;

  // Why a resend was refused, and what brings the line in.
  function refusedWords(entry, e) {
    const why = { session_stopped: "stopped", session_archived: "archived" }[e.code];
    if (!why) return `${cantText(`send again to ${shortOf(entry.session)}`, e)} (your message is in its draft)`;
    const next = who !== "owner" ? "Only its owner can start it again"
      : why === "stopped" ? "Enter there sends it and starts the session again"
        : entry.kind === "command" ? "Unarchive the session to run it" : "Enter there sends it and brings the session back";
    return `Your message to ${shortOf(entry.session)} wasn't sent again: the session is ${why}. It is in its draft. ${next}`;
  }

  // Its session was deleted: nobody sees that one's draft.
  function toStartPage(entry) {
    if (!isUnanswered(entry.id)) return;
    drafts.giveBack("", entry);
    toast(`Session ${shortOf(entry.session)} is gone; your message is in the new-session draft`, null, { sticky: true });
  }

  // One over a minute old isn't sent. Only the open session is known to be there.
  async function old(entry) {
    const gone = who === "owner" && session() !== entry.session
      && await api.getSession(entry.session, { tail: true }).then(() => false, (e) => e.code === "not_found");
    if (gone) toStartPage(entry);
    else giveBack(entry, (same) => (same ? null : mayHaveIt(entry)));
  }

  function send({ id, session: to, kind, send: line, request }) {
    const { revise: _chip, ...fields } = request ?? {};
    const options = { ...fields, clientId, sendId: id, resend: true };
    return kind === "command" ? api.sendCommand(to, line, options) : api.sendTurn(to, line, options);
  }

  async function taken(entry, ack) {
    const known = knownSend(ack);
    if (known?.back) {
      // What came of it is known: the same words are a new line from here on.
      if (!isUnanswered(entry.id)) return;
      drafts.giveBack(entry.session, entry, restoredChips(entry.session, entry.request?.images), { renew: true });
      toast(`Your message to ${shortOf(entry.session)} wasn't sent again. ${known.text}`, null, { sticky: true });
      return;
    }
    forgetUnanswered(entry.id);
    if (ack?.enqueued_id) sentIds.add(ack.enqueued_id);
    if (entry.request?.card) actions()?.resent(entry.session, entry.send);
    refreshHistory();
    if (known?.waits) say(entry, `Your message to ${shortOf(entry.session)} wasn't sent twice. ${known.waits}`);
    if (session() !== entry.session) return;
    if (known) await resync();
    else followWokenWorker();
    if (known?.text && !entry.send.startsWith("!") && session() === entry.session) addCommandBubble({ label: null, line: entry.send, text: known.text });
  }

  async function one(entry) {
    try {
      await taken(entry, await send(entry));
    } catch (e) {
      // This page ends too: the next one asks.
      if (!e.status && leaving.soon()) return;
      if (e.code === "not_found") return toStartPage(entry);
      // A 4xx: chi doesn't have it. Else (a worker that is still starting, chi
      // web gone) the first try may yet run, so no word says that it won't.
      const refused = e.status >= 400 && e.status < 500;
      giveBack(entry, (same) => (refused ? refusedWords(entry, e) : !same ? mayHaveIt(entry)
        : `No answer yet for your message to ${shortOf(entry.session)}. It is in its draft; Enter is safe, it won't run twice`));
    }
  }

  async function run() {
    const bySession = new Map();
    const olds = [];
    for (const entry of unanswered()) {
      if ((entry.who ?? "owner") !== who) continue;
      if (!fresh(entry)) olds.push(old(entry));
      else bySession.set(entry.session, [...(bySession.get(entry.session) ?? []), entry]);
    }
    // A session's lines in the order they were sent.
    await Promise.all([...olds, ...[...bySession.values()].map(async (entries) => {
      for (const entry of entries) await one(entry);
    })]);
  }

  return { run };
}
