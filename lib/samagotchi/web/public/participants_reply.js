// A shim for one release (docs/internals/web-frontend.md, "New exports go in new modules"): a cached older
// participants_panel.js imports replyFromGrants from here, and a 404 would blank the page. The owner's participants
// panel is the participants bundle's view panel now (view_panel.js), so this builds an empty panel and imports
// nothing (the older names it took from participants_panel.js are gone). Phase 4 removes this module.

// The old builder's shape: a reply with no rows and no actions.
export function replyFromGrants() {
  return { title: "Participants", rows: [], actions: [] };
}
