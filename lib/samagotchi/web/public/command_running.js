// A shell command (`!cmd`) that runs or waits, as its bubble says it
// (commands.js drawCommandBubble): the worker's command_started draws it
// running, its command_ran replaces it with the output. DOM-free but for
// the elements it makes.

export const RUNNING_TEXT = "running…";

// What a command that waits is waiting for, by its command_queued's `waits`:
// the running turn, or the shell command that runs before it.
export const WAITS_TEXT = {
  turn_end: "queued: runs after this turn",
  command_end: "queued: runs after this command",
};

export function waitsText(event) {
  return (typeof event?.waits === "string" && Object.hasOwn(WAITS_TEXT, event.waits)) ? WAITS_TEXT[event.waits] : "";
}
