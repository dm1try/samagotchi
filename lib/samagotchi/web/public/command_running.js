// A shell command (`!cmd`) that runs or waits, as its bubble says it
// (commands.js drawCommandBubble): the worker's command_started draws it
// running, with a Stop (command_stop.js), its command_ran replaces that with
// the output.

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

// "running…" and the Stop, where the output will be.
export function runningRow() {
  const row = document.createElement("div");
  row.className = "command-running";
  const words = document.createElement("pre");
  words.className = "command-output";
  words.textContent = RUNNING_TEXT;
  const stop = document.createElement("button");
  stop.type = "button";
  stop.className = "ghost command-stop";
  stop.textContent = "Stop";
  stop.title = "Kill this command; its output so far stays";
  row.append(words, stop);
  return row;
}
