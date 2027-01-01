// How long opening a session took, from the click (session_sync.js select) to
// its drawn conversation: an open of SLOW_OPEN_MS or more is told to chi web
// once, which logs it as `web open_slow` (docs/configuration.md, Debug Log
// File). Numbers and the session's id only. It goes with a presence report
// (page_presence.js), so a page without one (a participant's) tells nothing.
//
// The numbers, in ms: wait_ms until the answer's first byte (its headers),
// read_ms to read and parse it, draw_ms to draw it, ms the whole (so what
// is missing from the sum is failed reads and the waits between them); and
// events (replayed: the running turn), sent_bytes (what went over the
// connection, compressed or not: the answer's Content-Length, left out when
// there is none), tries (reads asked, 1 when none failed).

export const SLOW_OPEN_MS = 1000;

// After the next frame is on the screen: what was drawn has its layout and paint.
const afterPaint = (fn) => requestAnimationFrame(() => setTimeout(fn, 0));

// @param tell (slow) => void: a slow open's numbers
// @param now () => ms; +painted+ (fn) => void: runs fn once the page is painted
// @param hidden () => the page is in the background: its timers and frames
//   wait then, so its open is not counted
// @return {start(id), asked(id) => marks, drawn(id, data)}
//   start: select() opens the session; asked: a read of it goes out, +marks+
//   is for data.js api() to fill; drawn: that read's data is on the page
export function createSlowOpen({ tell, now = () => performance.now(), painted = afterPaint, hidden = () => document.hidden }) {
  let open = null; // the open on its way: {id, at, tries, marks}
  return {
    start(id) {
      open = hidden() ? null : { id, at: now(), tries: 0, marks: null };
    },
    asked(id) {
      if (open?.id !== id) return null;
      open.tries += 1;
      open.marks = { now, askedAt: now() };
      return open.marks;
    },
    drawn(id, data) {
      if (open?.id !== id) return;
      const { at, tries, marks } = open;
      open = null;
      painted(() => {
        const ms = now() - at;
        if (hidden() || ms < SLOW_OPEN_MS || !marks?.readAt) return;
        const whole = { ms, wait_ms: marks.answeredAt - marks.askedAt, read_ms: marks.readAt - marks.answeredAt, draw_ms: now() - marks.readAt };
        tell({
          id, ...Object.fromEntries(Object.entries(whole).map(([name, value]) => [name, Math.round(value)])),
          events: data.replay?.length ?? 0, ...(marks.bytes ? { sent_bytes: marks.bytes } : {}), tries,
        });
      });
    },
  };
}
