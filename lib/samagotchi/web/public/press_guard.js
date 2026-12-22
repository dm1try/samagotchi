// No drawing under a finger: what moves the page's rows waits until the
// press is over, its click too (a touch's click comes a moment after the
// finger is up; a drawing between the two would put another row under it).

// How long a click may take after the release; a scroll or a drag has none.
export const CLICK_WAIT_MS = 350;

// @return {held() => boolean, after(fn)}: after() runs +fn+ now, or once the
//   press is over (the newest one alone: each draws the whole)
export function createPressGuard({ doc, win, later = (fn, ms) => setTimeout(fn, ms), forget = (timer) => clearTimeout(timer) }) {
  let mouse = false;
  let touch = false;
  let ending = null;
  let next = null;
  const held = () => mouse || touch || ending !== null;

  function run() {
    if (held() || !next) return;
    const fn = next;
    next = null;
    fn();
  }
  function stopWaiting() {
    if (ending !== null) forget(ending);
    ending = null;
  }
  function pressed(kind) {
    stopWaiting();
    if (kind === "touch") touch = true;
    else mouse = true;
  }
  function released() {
    if (mouse || touch) return;
    stopWaiting();
    ending = later(() => { ending = null; run(); }, CLICK_WAIT_MS);
  }
  const on = (type, fn) => doc.addEventListener(type, fn, { capture: true, passive: true });
  // A finger is told by its touch events: the browser cancels its pointer
  // as soon as it scrolls, long before it is up.
  on("pointerdown", (e) => { if (e.pointerType !== "touch") pressed("mouse"); });
  for (const type of ["pointerup", "pointercancel"]) {
    on(type, (e) => {
      if (e.pointerType === "touch") return;
      mouse = false;
      released();
    });
  }
  function lifted(e) {
    if (e.touches?.length) return;
    touch = false;
    released();
  }
  // A touch ends at the element it began on, which no longer reaches the
  // document once it was redrawn.
  on("touchstart", (e) => {
    pressed("touch");
    for (const type of ["touchend", "touchcancel"]) e.target?.addEventListener?.(type, lifted, { once: true, passive: true });
  });
  for (const type of ["touchend", "touchcancel"]) on(type, lifted);
  // The click's own handlers may draw; what waits comes after them.
  on("click", () => {
    mouse = touch = false;
    stopWaiting();
    if (next) later(run, 0);
  });
  // A right click's release goes to the browser's menu.
  on("contextmenu", () => {
    mouse = false;
    released();
  });
  // Released outside the window.
  win.addEventListener("blur", () => {
    mouse = touch = false;
    released();
  });

  return {
    held,
    after(fn) {
      next = fn;
      run();
    },
  };
}
