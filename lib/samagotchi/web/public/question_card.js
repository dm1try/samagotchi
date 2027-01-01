// What a question card shows, apart from the DOM. An approval (kind
// "approval", from the tool guardrails) gets its own view: the tool, the
// command or paths, where and why. Its options end in "Deny"; the answer's
// last option denies. A page that doesn't know approvals still shows the
// plain question text, which says the same.
import { isParticipantAuthor, PARTICIPANT_PREFIX } from "./participant_model.js";
import { unansweredText } from "./question_limit.js";

export function isApproval(pq) {
  return !!pq && pq.kind === "approval";
}

// The step-limit question (kind "continue"): a turn ran out of iterations.
// Its card has a button per option (Continue, Stop) and a reason that goes
// with Stop; it can't be dismissed.
export function isContinue(pq) {
  return !!pq && pq.kind === "continue";
}

// A model's recommended option: its label ends in "(Recommended)" (the
// ask_user_question description asks for it first, the mark at the end).
// The answer keeps the full label; only what the card shows drops the mark.
const RECOMMENDED = /\s*\(Recommended\)$/;
export function isRecommended(label) {
  return RECOMMENDED.test(String(label ?? "").trim());
}

// An option's label as the card shows it: without the recommended mark.
export function optionText(label) {
  const s = String(label ?? "");
  return isRecommended(s) ? s.trim().replace(RECOMMENDED, "") || s : s;
}

export const CONTINUE_REASON_PLACEHOLDER = "Stop, because… (the model reads it)";

// Why a step-limit question closed unanswered (its question_cancelled reason).
const CONTINUE_CLOSED = {
  dropped: "Dropped: a new prompt came",
  answered: "Answered with /continue",
  superseded: "Set aside for another question",
  replaced: "Asked again",
};

// A close reason that reads as words on any card, not as "(reason)": a
// question asked in a --non-interactive run (QuestionDesk's
// UNANSWERABLE_REASON) had no one to answer it.
const CLOSED_PLAIN = {
  non_interactive: "No one could answer (non-interactive run)",
  // The thread that asked was killed (QuestionDesk's ASKER_GONE_REASON).
  asker_gone: "Closed: what asked it is gone",
};

// A delegate's approval relayed to this session's user (the approval
// relay): who asks (the chain, "ab12 → cd34" for a grandchild's) and its
// task, or null.
// @return {null | {who, childId, childShort, task, more}}
export function relayView(pq) {
  const r = pq && pq.relay;
  if (!r || typeof r !== "object" || !r.child_id) return null;
  const chain = Array.isArray(r.chain) && r.chain.length ? r.chain : [String(r.child_id).slice(0, 8)];
  return {
    who: [...chain].reverse().join(" → "),
    childId: String(r.child_id),
    childShort: r.child_short || String(r.child_id).slice(0, 8),
    task: r.task ? String(r.task) : "",
    more: Number(r.more) || 0,
  };
}

// Who asks when a participant's turn asks (approval.author, Approval.payload):
// their name, else their id; null for the owner's own turns.
export function approvalAsker(pq) {
  const a = (pq && pq.approval) || {};
  if (!a.author) return null;
  const author = String(a.author);
  return a.author_name ? String(a.author_name)
    : isParticipantAuthor(author) ? author.slice(PARTICIPANT_PREFIX.length) : author;
}

// @return {null | {tool, what, isCommand, where, why, paths?, preview?, delegate?, asker?}};
// paths are what +what+ joins when it shows paths (the card draws a ref
// for each); preview is an edit/write's dry-run diff (diff_view.js draws
// it); delegate is relayView's, for a delegate's approval; asker is
// approvalAsker's, for a participant's turn's ask
export function approvalView(pq) {
  if (!isApproval(pq)) return null;
  const a = pq.approval || {};
  const paths = Array.isArray(a.paths) ? a.paths : [];
  const command = a.command || null;
  let where = a.cwd || "";
  if (a.repo_root) {
    // The repository's name (a worktree's main checkout), else the root's folder.
    const repo = a.repo_name || String(a.repo_root).split("/").filter(Boolean).pop() || a.repo_root;
    where += ` (repo ${repo}${a.branch ? `, branch ${a.branch}` : ""})`;
  } else if (where) {
    where += " (not in a repo)";
  }
  const who = a.rule ? [`rule ${a.rule}`, a.source].filter(Boolean).join(", ") : (a.source || "hook");
  const reason = a.reason ? String(a.reason) : "(no reason given)";
  return {
    // A plugin tool's label ("chrome: screenshot"), as its row shows it;
    // else the tool the call acts as (an MCP tool behind call_tool).
    tool: a.label || a.acts_as || a.tool || "",
    // A tool without a command or path (an MCP tool): its compact args.
    what: command || paths.join("\n") || a.args || "",
    isCommand: !!command,
    ...(!command && paths.length ? { paths } : {}),
    where,
    why: `${reason} (${who})`,
    ...(a.preview && typeof a.preview === "object" ? { preview: a.preview } : {}),
    ...(relayView(pq) ? { delegate: relayView(pq) } : {}),
    ...(approvalAsker(pq) ? { asker: approvalAsker(pq), askedBy: String(a.asked_by || "") } : {}),
  };
}

// This session's question waits in its parent's card too (the parent
// relayed it): the parent's id and short id, or null.
// @return {null | {parentId, parentShort}}
export function relayedToView(pq) {
  const r = pq && pq.relayed_to;
  if (!r || typeof r !== "object" || !r.parent_id) return null;
  return { parentId: String(r.parent_id), parentShort: r.parent_short || String(r.parent_id).slice(0, 8) };
}

// How a relayed approval's card closed without an answer here: the
// delegate's question closed there (an answer, a dismiss, a Stop, nobody in
// time: the reason's name is older), its worker went, or this turn
// stopped (the question still waits in the delegate). A dismiss here
// denied it.
function relayClosedText(relay, reason) {
  if (reason === "answered_on_child") return `Closed in ${relay.who}`;
  if (reason === "child_gone") return `${relay.who}'s worker is gone`;
  return reason ? `Left open in ${relay.who} (${reason})` : `Left open in ${relay.who}`;
}

// Whether the card keeps the reply that asked it once resolved: the model's
// own question and an own approval (their call ran in the asking step). Not
// the step limit (asked between turns), a hook's question (not asked by a
// call) or a delegate's relayed approval (the parent's text is about its
// own call, the card's delegate line says what the child asks).
export function keepsAskingText(pq) {
  if (!pq) return false;
  if (isApproval(pq)) return !relayView(pq);
  return !pq.kind || pq.kind === "question";
}

// The line a resolved card shows.
export function resultText(pq, { answer = null, cancelled = false, reason = "" } = {}) {
  const approval = isApproval(pq);
  const relay = relayView(pq);
  if (cancelled && Object.hasOwn(CLOSED_PLAIN, reason)) return CLOSED_PLAIN[reason];
  if (cancelled && reason === "unanswered") return unansweredText(pq, approval, relay);
  if (cancelled && relay && reason !== "dismissed") return relayClosedText(relay, reason);
  // A relayed hook question's dismissal: the hook decides what it means.
  if (cancelled && relay && !approval) return "Dismissed";
  if (isContinue(pq)) return continueResultText({ answer, cancelled, reason });
  if (cancelled) {
    const label = approval ? "Denied" : "Cancelled";
    return reason ? `${label} (${reason})` : label;
  }
  const sel = answer && Array.isArray(answer.selected) ? answer.selected : [];
  const freeform = answer && answer.freeform ? String(answer.freeform) : "";
  if (approval) {
    const options = Array.isArray(pq.options) ? pq.options : [];
    const denied = !sel.length || sel[0] === options[options.length - 1];
    if (denied) return freeform ? `Denied: ${freeform}` : "Denied";
    return `Allowed: ${sel[0]}`;
  }
  const parts = [];
  if (sel.length) parts.push(sel.map(optionText).join(", "));
  if (freeform) parts.push(freeform);
  return parts.length ? `Answered: ${parts.join(" · ")}` : "Answered";
}

function continueResultText({ answer, cancelled, reason }) {
  if (cancelled) return CONTINUE_CLOSED[reason] || (reason ? `Closed (${reason})` : "Closed");
  const sel = answer && Array.isArray(answer.selected) ? answer.selected : [];
  const freeform = answer && answer.freeform ? String(answer.freeform) : "";
  if (sel[0] === "Continue") return "Continued";
  return freeform ? `Stopped: ${freeform}` : "Stopped";
}

// Shorten a line of text for the card's summary (the collapsed one-liner).
export function truncate(text, n = 80) {
  const s = String(text ?? "");
  return s.length > n ? `${s.slice(0, n - 1)}…` : s;
}

// The card's summary line: while pending its header, else a label (the
// question itself is in the body, so it isn't repeated here); once resolved
// what was asked and the result, "Which file? → README.md" (an approval
// asks its tool and command: "execute: rm -rf tmp → Denied").
export function summaryText(pq, { answer = null, cancelled = false, reason = "" } = {}) {
  if (cancelled || answer) {
    // A deny's typed reason stays out of the one-liner (the body line has it).
    const result = !cancelled && deniedReason(pq, answer) ? "Denied"
      : resultText(pq, { answer, cancelled, reason }).replace(/^Answered: /, "");
    const relay = relayView(pq);
    const asked = summaryAsked(pq);
    const text = asked ? `${truncate(asked, 60)} → ${result}` : result;
    return truncate(relay ? `${relay.who}: ${text}` : text, 120);
  }
  const label = isApproval(pq) ? `Approve ${pq.approval?.label || pq.approval?.acts_as || pq.approval?.tool || "call"}?`
    : isContinue(pq) ? "Step limit" : "Question";
  return truncate(pq.header || label);
}

function summaryAsked(pq) {
  const view = approvalView(pq);
  if (view) {
    const what = String(view.what || "").split("\n")[0];
    return [view.tool, what].filter(Boolean).join(": ");
  }
  return String(pq.question || pq.header || "").split("\n")[0];
}

// The reason typed with an approval's deny ("" when none, or not a deny).
export function deniedReason(pq, answer) {
  if (approvalAllowed(pq, answer) !== false) return "";
  return answer && answer.freeform ? String(answer.freeform) : "";
}

// Whether the answer allowed the call (the card turns green) or denied it.
export function approvalAllowed(pq, answer) {
  if (!isApproval(pq)) return null;
  return resultText(pq, { answer }).startsWith("Allowed");
}

// What the card says when an answer or a dismissal didn't go through. 503
// not_live (the server found no live bridge) reads as the session not
// running; any other failure — the worker's own (the server maps it to a 502
// bridge_error) or the connection's — shows what it said, so a worker that
// failed the request is not mistaken for one that is gone.
export function answerErrorText(error) {
  const message = String(error?.message ?? error ?? "");
  if (error?.status === 503 || error?.code === "not_live") return "Session is not running — restart it to answer.";
  return message;
}

// What a new question does to the card on the page: "same" (the card
// already shows it: a replay), "keep" (the card is resolved, so it stays in
// the history and the new one goes under it), "replace" (the card is still
// pending, or there is none).
export function nextCardAction({ cardId = null, pendingId = null } = {}, incoming) {
  if (cardId != null && String(cardId) === String(incoming?.id)) return "same";
  if (cardId != null && pendingId == null) return "keep";
  return "replace";
}
