// Whether the page is going (a reload, a closed tab, a link followed): the
// browser cuts its requests then, and their errors say nothing about what
// chi web did with them. Chromium cuts them after pagehide; Safari before it,
// as the next page is asked for. beforeunload comes first in both, but also
// for a leave the user calls off and for a download, where the page stays:
// it only counts for a moment, and only for what may be missed (soon).
//
// @param win the page's window; +clock+: a spec's
// @return {now(), soon(), onBack(fn)}: now() true from pagehide until the
//   page is shown again from the back-forward cache; soon() also for
//   SOON_MS after beforeunload; onBack: fn runs once the page is shown
const SOON_MS = 5000;

export function watchLeaving(win = globalThis.window, { clock = () => Date.now() } = {}) {
  let leaving = false;
  let asked = -Infinity;
  const back = [];
  win.addEventListener("beforeunload", () => { asked = clock(); });
  win.addEventListener("pagehide", () => { leaving = true; });
  win.addEventListener("pageshow", () => {
    leaving = false;
    asked = -Infinity;
    for (const fn of back) fn();
  });
  return {
    now: () => leaving,
    soon: () => leaving || clock() - asked < SOON_MS,
    onBack: (fn) => { back.push(fn); },
  };
}
