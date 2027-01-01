// Pure model for the per-turn tool/memory "activity" panel.
//
// This module has NO DOM dependencies: it maintains a plain-object state
// (rows keyed by iteration:call_index, each with a status + params + output).
// app.js owns the rendering and calls into these functions to transition row
// state from :tool_call_started / :tool_call_completed events. Keeping the
// state pure makes it unit-testable under `node --test` like data.js/format.js.

const ROW_STATUS = Object.freeze({
  RUNNING: "running",
  OK: "ok",
  ERROR: "error",
  // A call the user's Stop cut: a task_wait (the task itself runs on), a
  // killed or never-started command. Not a failure.
  STOPPED: "stopped",
  // A call a guardrail denied (a hook, the guardrails bundle, a parent's
  // or the user's Deny): it never ran, and it isn't a failed call either.
  BLOCKED: "blocked",
});

// What a row shows for its tool: a plugin tool's label ("chrome:
// screenshot", from its tool_call_started or saved with its result), else
// the tool's name.
export function toolName(row) {
  return row?.label || row?.tool || "tool";
}

// Create a fresh activity model for one turn.
export function newActivity() {
  return { rows: [] };
}

// A row's fields beyond its params, as the server's ToolRowFields lists
// them; each list is copied in one place per path (addStarted, addCompleted's
// synthesized row; a join's replay is the server's, TurnAccumulator), so a
// new field is added here. ACTIVITY_FIELDS: top-level on tool_call_started, inside `activity`
// on tool_call_completed. EVENT_FIELDS: top-level on both.
//   title: what the call did in a few words (the server's tool title: a
//     project-relative path, a command without its "cd … &&"); rows show
//     it in place of the params when there is one.
//   called_as: the name the model called the tool by when it was an
//     alias's ("bash" run as execute); the row says so.
//   via: the tool it was reached through ("call_tool": a built-in the
//     session's toolkit doesn't declare); the row says so.
//   view: the call's full arguments for the expanded row and the hovers
//     (the server's ToolView: an execute/task_create's command, its cwd).
//   ref: what the row traces to (the server's FileRef: {kind: "file",
//     path, line?, end_line?}, the file a file tool touched), which
//     refs.js makes the row's title and diff lines open.
//   refs: a plugin tool's refs (the server's RowRefs: [{kind, target,
//     label?, actions}]): the first on the row's title, the others in its
//     menu (refs.js bindRowRefs).
//   tool_id: the id the call's output is saved under (the server's ToolIds,
//     "t41"; not a row field there), so a row names the output a reload's
//     part and a strategy's edit name.
export const ACTIVITY_FIELDS = Object.freeze(["title", "called_as", "via"]);
export const EVENT_FIELDS = Object.freeze(["view", "ref", "refs", "tool_id"]);
const ROW_FIELDS = Object.freeze([...ACTIVITY_FIELDS, ...EVENT_FIELDS]);

// The +fields+ of +source+ that are set, as an object (for a spread).
export function pickFields(source, fields) {
  const picked = {};
  for (const field of fields) if (source?.[field]) picked[field] = source[field];
  return picked;
}

// Stable key for a call within a turn. iteration + call_index are both present
// on :tool_call_started and :tool_call_completed, so the same key links a
// "running" row to its completion.
export function rowKey(iteration, callIndex) {
  return `${iteration ?? 0}:${callIndex ?? 0}`;
}

// Upsert a row from a :tool_call_started event. Returns { row, created }.
// If a row with the same key already exists (duplicate start), it is reset to
// running and updated rather than duplicated. +now+ (ms): when the page saw
// the call start, for its duration; none for an event a re-render replays
// (`replayed`: the call started before the page looked).
export function addStarted(model, event = {}, now = null) {
  const iteration = event.iteration ?? 0;
  const callIndex = event.call_index ?? 0;
  const key = rowKey(iteration, callIndex);
  let row = model.rows.find((r) => r.key === key);
  if (row) {
    row.status = ROW_STATUS.RUNNING;
    row.tool = event.tool || row.tool;
    row.label = event.label || row.label;
    row.params = event.params || row.params;
    for (const field of ROW_FIELDS) row[field] = event[field] || row[field];
    markStart(row, event, now);
    return { row, created: false };
  }
  row = {
    key,
    iteration,
    callIndex,
    tool: event.tool || "tool",
    label: event.label || null,
    params: event.params || "",
    // ACTIVITY_FIELDS and EVENT_FIELDS (above), null when unset.
    ...Object.fromEntries(ROW_FIELDS.map((field) => [field, event[field] || null])),
    status: ROW_STATUS.RUNNING,
    output: "",
    output_truncated: false,
  };
  markStart(row, event, now);
  model.rows.push(row);
  return { row, created: true };
}

// A replayed running call a snapshot timed (its elapsed_ms so far) started
// that long before +now+; any other replayed start is no clock.
function markStart(row, event, now) {
  if (now !== null && !event.replayed) row.startedAt = now;
  else if (now !== null && event.elapsed_ms != null) row.startedAt = now - Number(event.elapsed_ms);
  else delete row.startedAt;
}

// Update (or synthesize) a row from a :tool_call_completed event. Returns the row.
// If no matching :tool_call_started was seen (e.g. a replay gap), a row is
// created on the fly so the completion is never lost. Its duration: the
// event's duration_ms (the worker's, the figure a reload's tool record and
// the terminal show), else (an older worker) from the start the page saw to
// +now+, less the time the call waited for an approval (waited_ms).
export function addCompleted(model, event = {}, now = null) {
  const iteration = event.iteration ?? 0;
  const callIndex = event.call_index ?? 0;
  const key = rowKey(iteration, callIndex);
  let row = model.rows.find((r) => r.key === key);
  if (!row) {
    const synthesized = addStarted(model, {
      iteration,
      call_index: callIndex,
      tool: event.tool,
      label: event.label,
      params: event.activity?.params || "",
      ...pickFields(event.activity, ACTIVITY_FIELDS),
      ...pickFields(event, EVENT_FIELDS),
    });
    row = synthesized.row;
  }
  row.status = completedStatus(event.activity?.status);
  // A long output's web cut (the worker's preview: the text a reload's row
  // has from the saved output), else the output itself.
  row.output = event.preview ?? (event.output || "");
  row.output_truncated = event.preview != null || !!event.output_truncated;
  if (event.activity?.params) row.params = event.activity.params;
  // The completed event carries the title (ACTIVITY_FIELDS) in its activity.
  Object.assign(row, pickFields(event.activity, ACTIVITY_FIELDS));
  // A grep that found nothing (status ok): the row says "no match".
  if (event.activity?.no_match) row.no_match = true;
  // System 1 allowed the call once instead of asking (the row's label; via and
  // asked_p: the user's message asked for it); any other verdict draws nothing.
  const guardrail = event.activity?.guardrail;
  if (guardrail?.decided_by === "system one") {
    row.guardrail = {
      rule: guardrail.rule,
      p: guardrail.p,
      ...(guardrail.judgment_id ? { judgment_id: guardrail.judgment_id } : {}),
      ...(guardrail.via ? { via: guardrail.via, asked_p: guardrail.asked_p } : {}),
    };
  }
  // The images the tool returned (a reload's turn block draws them from
  // the saved parts, turn_html.js toolRowTemplate).
  if (event.images?.length) row.images = event.images;
  // What an edit/write changed in its file (a reload draws it from the
  // saved parts, turn_html.js toolRowTemplate).
  if (event.diff) row.diff = event.diff;
  // An LLM context edit's ✂ mark on its output, later state a drawn turn's
  // row takes from its saved item (turn_block.js drawnTurnNodes); no live
  // event carries one.
  if (event.edit) row.edit = event.edit;
  const duration = callDuration(row, event, now);
  if (duration !== null) row.duration_ms = duration;
  return row;
}

function callDuration(row, event, now) {
  if (event.duration_ms != null) return event.duration_ms;
  if (row.startedAt == null || now === null || event.replayed) return null;
  return Math.max(0, now - row.startedAt - (Number(event.waited_ms) || 0));
}

// A completed call's row status from the server's: error, stopped,
// blocked, else ok.
function completedStatus(status) {
  if (status === "error") return ROW_STATUS.ERROR;
  if (status === "stopped") return ROW_STATUS.STOPPED;
  if (status === "blocked") return ROW_STATUS.BLOCKED;
  return ROW_STATUS.OK;
}
