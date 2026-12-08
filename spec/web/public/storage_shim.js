// The specs' localStorage and sessionStorage: in-memory, happy-dom's, the same
// on every Node. Node 26 defines its own localStorage, with no store unless
// --localstorage-file is given (then a file kept between runs), so a spec's
// `if (!("localStorage" in globalThis))` stub never ran there. npm test loads
// this first (--import) and dom_shim.js imports it (a one-file run); a
// module runs once, so there is one store. Specs clear what they set.
import { Window } from "happy-dom";

const window = new Window();
for (const k of ["localStorage", "sessionStorage"]) {
  Object.defineProperty(globalThis, k, { value: window[k], configurable: true, writable: true });
}
