// Shims for one release (docs/internals/web-frontend.md, "New exports go in new modules"): the owner's participants
// panel is the participants bundle's view panel now (view_panel.js), and the names and claim links are
// participants_feed.js's. A cached older app.js or info_bar.js that imports these still loads: a control whose calls
// do nothing and whose chip is null, and a chip that draws nothing. Phase 4 removes this module.

import { nothing } from "./vendor/lit-html.js";

// The old control's shape; nothing it does reaches a route.
export function createParticipantsControl() {
  const none = () => undefined;
  return { load: none, reload: none, chip: () => null, claimTarget: () => null, close: none, isOpen: () => false };
}

// The old chip: drawn nowhere.
export function chipTemplate() {
  return nothing;
}
