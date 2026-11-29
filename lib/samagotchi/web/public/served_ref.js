// The model value `served` ("main:served": whatever that host serves now;
// docs/configuration.md). A module of its own: a new export of an old
// module would leave a cached copy without it (docs/internals/web-frontend.md).

// Whether +name+, a session's stored model ref, is a served one ("served",
// "main:served"; ServedRef.stored? in Ruby).
export function isServedRef(name) {
  return /^([^:]+:)?served$/i.test(String(name || "").trim());
}
