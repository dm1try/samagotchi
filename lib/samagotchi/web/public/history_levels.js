// The census of direct children of #history: each kind's starting level and
// why. The rule (docs/internals/web-frontend.md, How each kind starts): an
// item starts open only when the owner typed it in a chi screen or chi wrote
// it for the owner; everything else starts closed. Who typed an opening is a
// sender rule (ClientId.closed?, the server's `agent` mark), never a DOM
// default: an unlisted kind fails the census. Selectors owned by older
// modules are imported; the private selectors are kept here and pinned
// against their behavior in history_levels.test.js. Order matters where
// levelOf's first match does: `long` before `open` (the owner's steered line).
import { REPORTS, PEERS } from "./agent_rows.js";
import { QUIET } from "./quiet_notes.js";

const ANSWERS = ".bubble.output, .bubble.user:not([data-source]):not([data-agent])";
const STEPS = '.turn-work.done[data-end="completed"]:not([data-opened-turn])';

export const LEVELS = Object.freeze([
  { level: "quiet", selector: QUIET, why: "Background notes and notices fold into their shared row." },
  {
    level: "row",
    selector: `${REPORTS}, ${PEERS}`,
    why: "Messages the owner didn't type (agents, schedules, child briefs, plugins, chi send) and peer answers start behind their own closed row; a short one-line one just shows.",
  },
  {
    level: "long",
    selector: ANSWERS,
    why: "chi's answers and the prompts the owner typed start open and get a fold row when long.",
  },
  {
    level: "own",
    selector: `.turn-work, ${STEPS}, .bubble.thinking, .bubble.recap, .bubble.question, .bubble.continue, .plugin-card`,
    why: "These blocks and cards have their own disclosure or toggle.",
  },
  {
    level: "open",
    selector: '.bubble.user.steered, .bubble.user[data-source]:not([data-source="delegate_report"]):not([data-agent])',
    why: "Lines sent into a running turn stay open, whoever sent them; closing other senders' lines was skipped 2026-12-08.",
  },
  { level: "open", selector: ".bubble.command", why: "The user asked for a command reply, so its line stays visible." },
  { level: "open", selector: ".bubble.cancel", why: "A stopped or failed turn needs its end line in view." },
  { level: "open", selector: ".bubble.guardrail-warning", why: "A guardrail warning is one line the user must see." },
  { level: "open", selector: ".empty-answer", why: "The empty-answer line explains why no answer appeared." },
  { level: "open", selector: ".model-mark", why: "A model-switch mark is one line the user must see." },
  { level: "open", selector: ".bubble.said", why: "A running turn's reason bubble is live only." },
  { level: "open", selector: ".hint", why: "A loading or empty-state hint is the only content before conversation appears." },
  { level: "open", selector: ".verify-verdict", why: "A Verify verdict keeps its conclusion and evidence visible beside the checked turn." },
  {
    level: "structure",
    selector: ".turn-timing, .time-gap, .revise-row, .stack-stub, .answer-fold, .quiet-notes, .agent-row, .agent-line, .note-row, [data-question-slot], .obj-moves, .obj-nomove, .copy-btn",
    why: "These are dividers, fold controls, or structural rows rather than conversation messages.",
  },
].map((row) => Object.freeze(row)));

const VIEW_CLASSES = new Set([
  "open", "folded", "unfolded", "outline", "live", "done", "entering", "card-updated",
  "stack-hidden", "stack-swapped", "stack-view", "streaming",
]);

export function levelOf(el) {
  if (!el?.matches) return null;
  return LEVELS.find((row) => el.matches(row.selector))?.level ?? null;
}

export function unlisted(historyEl) {
  return [...(historyEl?.children || [])]
    .filter((el) => levelOf(el) === null)
    .map((el) => [...el.classList].filter((name) => !VIEW_CLASSES.has(name)).sort().join(" ") || el.tagName.toLowerCase());
}
