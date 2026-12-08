// The owner's participants as the page still needs them, now that their panel is the participants bundle's view
// (view_panel.js): their names, for the author badges on participants' prompts (participant_names.js), and a claim
// link's target (owner_claim.js). It reads core's list route (GET /api/sessions/:id/participants) when a session
// opens, on a participants_changed event and at a participant's turn end (stream_handlers.js). Made only for a
// viewer who can participants_admin (app.js).
//
// A module of its own: the page's modules are cached at unversioned URLs (docs/internals/web-frontend.md).

import { setParticipantNames } from "./participant_names.js";
import { stillOn } from "./latest.js";

// session(): the open session's id; api {list(id)}; onNames(): the names changed (name the badges drawn before them).
// @return {load(id), reload(), claimTarget()}
export function createParticipantsFeed({ session, api, onNames = () => {} }) {
  let grants = [];
  let linkBase = null;
  let loadedFor = null;

  function forget() {
    grants = [];
    linkBase = null;
    loadedFor = null;
    setParticipantNames([]);
  }

  async function load(id = session()) {
    if (!id) return forget();
    const still = stillOn(session, id);
    try {
      const body = await api.list(id);
      if (!still()) return undefined;
      grants = Array.isArray(body?.participants) ? body.participants : [];
      linkBase = typeof body?.link_base === "string" && body.link_base ? body.link_base : null;
      loadedFor = id;
      if (setParticipantNames(grants)) onNames();
    } catch {
      // Another session's names and link base are not this one's.
      if (still() && loadedFor !== id) forget();
    }
    return undefined;
  }

  return {
    load,
    reload: () => load(),
    // {base, names}: the open session's participant link base and its active participants' names; null without
    // either (an older chi web, nobody invited).
    claimTarget: () => {
      if (!session() || loadedFor !== session() || !linkBase) return null;
      const names = grants.filter((g) => g.state === "active").map((g) => g.name);
      return names.length ? { base: linkBase, names } : null;
    },
  };
}
