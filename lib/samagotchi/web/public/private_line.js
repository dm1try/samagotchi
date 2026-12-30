// Whether +line+ is a command whose words stay out of sight (/callback's
// one-time code): one of chi's own (<body data-private-commands>, the entries
// chi web's prompt history leaves out: SessionCommandCatalog.private_names) or a
// bundle's private one (+commands+: the session's). By its name alone, after a
// /cut or /queue too.
export function privateLine(line, commands = []) {
  const word = String(line).trim().replace(/^\/(?:cut|queue)\s+/, "").split(/\s/)[0].toLowerCase();
  const names = (globalThis.document?.body?.dataset?.privateCommands ?? "").split(" ")
    .concat((commands ?? []).filter((c) => c?.private).map((c) => c.name));
  return word !== "" && names.some((name) => String(name).toLowerCase() === word);
}
