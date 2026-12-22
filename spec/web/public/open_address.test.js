import test from "node:test";
import assert from "node:assert/strict";
import { openAddress } from "../../../lib/samagotchi/web/public/open_address.js";

test("what an address says beside the session: where it came from and the place, and the address without them", () => {
  assert.deepEqual(openAddress("#/s/a%20b?from=push"), { hash: "#/s/a%20b", answer: false });
  assert.deepEqual(openAddress("#/s/ab?from=away&at=answer"), { hash: "#/s/ab", answer: true });
  assert.deepEqual(openAddress("#/s/ab?t=1a2b&from=push&q=x"), { hash: "#/s/ab?t=1a2b&q=x", answer: false });
  for (const hash of ["", "#/s/ab", "#/s/ab?t=1a2b&q=from=push", "#/sessions?from=push", "#/s/ab?from=elsewhere"]) assert.equal(openAddress(hash), null, hash);
});
