import test from "node:test";
import assert from "node:assert/strict";

import { replyFromGrants } from "../../../lib/samagotchi/web/public/participants_reply.js";

// A one-release shim: a cached older participants_panel.js still imports it and gets an empty panel.
test("replyFromGrants keeps the old call shape and builds an empty panel", () => {
  assert.deepEqual(replyFromGrants([{ id: "g1" }], { working: null, now: 0 }), { title: "Participants", rows: [], actions: [] });
});
