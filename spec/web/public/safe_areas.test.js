import test from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";

// The owner page on a phone runs under the notch and the home indicator
// (viewport-fit=cover) and keeps clear of them through --safe-*, which read
// the safe areas (env()) and which the e2e set by hand (a desktop browser
// has none). The page's height is the dynamic viewport's (a Safari tab's
// toolbar comes and goes), with 100vh first for a browser without dvh.
const PUBLIC = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "../../../lib/samagotchi/web/public");
const HTML = fs.readFileSync(path.join(PUBLIC, "index.html"), "utf8");

test("safe areas: the viewport covers the whole screen", () => {
  assert.match(HTML, /<meta name="viewport" content="[^"]*\bviewport-fit=cover\b[^"]*">/);
});

test("safe areas: each --safe-* side reads its env() inset, 0 without one", () => {
  for (const [side, inset] of [["t", "top"], ["r", "right"], ["b", "bottom"], ["l", "left"]]) {
    assert.ok(HTML.includes(`--safe-${side}:env(safe-area-inset-${inset},0px)`), `--safe-${side}`);
  }
});

test("safe areas: the body is 100vh, then 100dvh where it is known", () => {
  assert.match(HTML, /\nbody\{[^}]*height:100vh;height:100dvh;/);
});

test("safe areas: the standalone phone app keeps content below iOS's blurred top band", () => {
  assert.match(HTML, /@media \(display-mode:standalone\) and \(max-width:600px\)\{body\{padding-top:12px\}\}/);
});

test("safe areas: main pads by them, and the update sheet, the toast and the picture viewer keep clear of them", () => {
  const main = HTML.match(/\nmain\{([^}]*)\}/)[1];
  for (const side of ["t", "r", "b", "l"]) assert.ok(main.includes(`var(--safe-${side})`), `main --safe-${side}`);
  assert.match(HTML, /#updateSheet\{position:fixed;inset:auto 8px calc\(8px \+ var\(--safe-b\)\)/);
  assert.match(HTML, /#toast\{[^}]*bottom:var\(--toast-bottom,max\(24px,calc\(var\(--safe-b\) \+ 12px\)\)\)/);
  // The viewer's padding is the fit's insets; its ✕ and bar sit by them.
  assert.match(HTML, /#lightbox\{[^}]*padding:var\(--safe-t\) var\(--safe-r\) var\(--safe-b\) var\(--safe-l\)/);
  assert.match(HTML, /#lightbox \.pv-close\{[^}]*top:calc\(var\(--safe-t\) \+ 10px\);right:calc\(var\(--safe-r\) \+ 10px\)/);
  assert.match(HTML, /#lightbox \.pv-bar\{[^}]*left:calc\(\(100% \+ var\(--safe-l\) - var\(--safe-r\)\) \/ 2\);bottom:calc\(var\(--safe-b\) \+ 14px\)/);
  // The standalone phone app's ✕ also clears iOS's blurred band under the clock.
  assert.match(HTML, /@media \(display-mode:standalone\) and \(max-width:600px\)\{#lightbox \.pv-close\{top:calc\(var\(--safe-t\) \+ 22px\)\}\}/);
});

// dock_reserve.js writes --dock-h on #history and --history-sb on #dock: each
// is registered not inherited (a change restyles that element, not a long
// history's subtree), its initial value the reader's var() fallback, so a
// browser that ignores @property lays out the same.
test("the dock's variables: registered not inherited, initial values equal to their readers' fallbacks", () => {
  for (const [name, initial, reader] of [["--dock-h", "160px", /body\.has-session #history\{padding-bottom:calc\(var\(--dock-h,160px\)/],
    ["--history-sb", "0px", /body\.has-session #dock\{[^}]*var\(--history-sb,0px\)/]]) {
    assert.ok(HTML.includes(`@property ${name}{syntax:"<length>";inherits:false;initial-value:${initial}}`), name);
    assert.match(HTML, reader);
  }
  assert.ok(!HTML.includes("@property --toast-bottom"), "--toast-bottom's fallback is not a constant");
});
