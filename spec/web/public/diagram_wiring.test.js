import "./dom_shim.js";
import test from "node:test";
import assert from "node:assert/strict";
import { createSessionStore } from "../../../lib/samagotchi/web/public/session_store.js";
import { wireDiagrams } from "../../../lib/samagotchi/web/public/diagram_wiring.js";

// A window whose system theme can be changed by hand.
function themedWindow() {
  const listeners = [];
  const win = Object.create(window);
  win.matchMedia = () => ({ matches: false, addEventListener: (_type, fn) => listeners.push(fn) });
  return { win, change: () => listeners.forEach((fn) => fn()) };
}

test.afterEach(() => { document.body.innerHTML = ""; });

test("a system theme change closes the viewer; the host is made", () => {
  const { win, change } = themedWindow();
  let closed = 0;
  const pictures = { open() {}, close: () => { closed += 1; }, useLayer() {} };
  const root = document.createElement("div");
  document.body.append(root);
  const { host } = wireDiagrams({ roots: [root], sessionId: () => "s1", renderers: false, pictures, win });
  assert.equal(typeof host.scan, "function");
  change();
  assert.equal(closed, 1);
});

test("a bundle brought into the session draws its blocks at once, with no new list from chi web", async () => {
  const { win } = themedWindow();
  const root = document.createElement("div");
  root.innerHTML = '<div class="bubble output markdown"><pre data-lang="wire"><code>A</code></pre></div>';
  document.body.append(root);
  const store = createSessionStore({ initial: { outBundles: ["wiki"] } });
  let drawn = 0;
  const frame = () => ({ ready: Promise.resolve(), dead: () => false, drop() {}, draw: async (_s, _t, { onStart }) => { onStart(); drawn += 1; return { svg: "<svg/>" }; } });
  wireDiagrams({ roots: [root], sessionId: () => "s1", store, win, pictures: { open() {}, close() {}, useLayer() {} },
    listRenderers: async () => [{ lang: "wire", bundle: "wiki", files: ["a.js"] }], makeFrame: frame,
    decodeImage: async () => ({ width: 10, height: 10 }), watch: (_el, _scroller, near) => near(),
    storage: { has: () => false, set() {}, remove() {} }, theme: () => ({ name: "dark" }) });
  const settle = () => new Promise((resolve) => setTimeout(resolve, 0));
  await settle();
  assert.equal(drawn, 0);
  store.update({ current: { outBundles: [] } });
  await settle();
  assert.equal(drawn, 1);
});

test("the regions' layer goes to the viewer", () => {
  const { win } = themedWindow();
  const root = document.createElement("div");
  document.body.append(root);
  let given = null;
  const { layer } = wireDiagrams({ roots: [root], sessionId: () => "s1", renderers: false, pictures: { open() {}, close() {}, useLayer: (l) => { given = l; } }, win });
  assert.ok(given === layer);
  assert.equal(typeof layer.tap, "function");
});
