// The commands the start page knows without a session, from the owner's
// <body> data (Web::StartCommands): +core+, the names of chi's own, and
// +offered+, the few good as a first line ({name, description, source}: the
// / list's rows). A participant's page has none.
export function startCommands(data = globalThis.document?.body?.dataset ?? {}) {
  let offered = [];
  try {
    const rows = JSON.parse(data.startCommands || "[]");
    if (Array.isArray(rows)) offered = rows.filter((row) => row && typeof row.name === "string" && typeof row.description === "string");
  } catch {
    // Not readable: the page offers none.
  }
  return { core: (data.coreCommands ?? "").split(" ").filter(Boolean), offered };
}

// What stays in the box when a lone offered command (+line+) was sent: its
// name and a space, for the words it needs; null for any other line.
export function offeredDraft(line, offered = startCommands().offered) {
  const name = String(line).trim();
  return offered.some((row) => row.name === name) ? `${name} ` : null;
}

// The example a row's words end with ("cap this session's cost: /cap 5" →
// "/cap 5"), or the words when they have none.
export function exampleOf({ name, description }) {
  const at = description.lastIndexOf(`${name} `);
  return at < 0 ? description : description.slice(at);
}
