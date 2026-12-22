// The Stop on a running shell command's bubble (command_running.js
// runningRow): POST …/command/stop with that command's id
// (Bridge#handle_command_stop), never a turn's. The worker kills it and its
// output so far comes with its command_ran, which redraws the bubble.
import { methodApi } from "./method_api.js";

export function stopCommand(id, commandId, opts = {}) {
  return methodApi("POST", `/api/sessions/${encodeURIComponent(id)}/command/stop`, { command_id: commandId }, opts);
}

// +sessionId+ is read at each click; +toast(text)+ says why a stop failed.
export function createCommandStopper({ sessionId, stop = stopCommand, toast = () => {} }) {
  // A click on a Stop; any other click is left alone.
  async function onClick(e) {
    const button = e.target?.closest?.("button.command-stop");
    const commandId = button?.closest(".bubble.command")?.dataset.commandId;
    const id = sessionId();
    if (!commandId || !id || button.disabled) return;
    e.stopPropagation?.();
    button.disabled = true;
    try {
      await stop(id, commandId);
    } catch (error) {
      // It ended just before: its output is on its way.
      if (error?.status === 409) return;
      button.disabled = false;
      toast(`Not stopped: ${error?.message || "the worker did not answer"}`);
    }
  }
  return { onClick };
}

// app.js's one call: the Stop in the history and on the stage, for a viewer
// who may run commands.
export function wireCommandStop({ viewer, roots, ...deps }) {
  if (!viewer.can("session_controls")) return;
  const stopper = createCommandStopper(deps);
  roots.forEach((root) => root.addEventListener("click", stopper.onClick));
}
