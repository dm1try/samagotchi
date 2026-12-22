// What the page asks chi web about "while you were away" and what of the
// answers counts (docs/internals/web-push.md, While you were away): the list
// comes with each presence report's answer (page_presence.js), and with
// POST /api/away when a session was opened or written to, or on Close.
//
// - The newest answer counts, and an open's before a report's: a report
//   asked while an open is out may have been answered before it was seen.
// - An open waits for the first answer: an older chi web has no such route
//   (its answer has no +away+), and is never asked.
// - Null after a list is asked about once more: chi web answers a report so
//   too when its file was busy.
// - An open or a Close chi web couldn't keep (503, no network) goes again
//   after the next report: an open until it is taken, a Close once, and both
//   only for the break they were made in.

import { sameBreak } from "./away_model.js";
import { createLatest } from "./latest.js";

export const AWAY_PATH = "/api/away";
// Longer without an answer is a failure: nothing waits behind it for good.
export const LIMIT_MS = 10_000;

// Said no, for good: the same words would be refused again.
const refused = (error) => error?.status >= 400 && error.status < 500;

// @param api (method, path, body) => Promise of chi web's JSON
// @param now () => ms; +later+, +forget+: setTimeout and clearTimeout
// @param onList (list or null, {look, own}) => void: +look+ the page was
//   looked at when it asked, +own+ it answers this page's open or Close
// @return {answer(promise, body), open(id, {touch}), close(), asking()}
//   answer: a report went out; asking(): one more is due though nobody
//   touches the page (an ask failed, or null came after a list)
export function createAwayAsks({ api, onList, now = () => Date.now(), later = (fn, ms) => setTimeout(fn, ms), forget = (timer) => clearTimeout(timer) }) {
  const latest = createLatest();
  // The bodies not taken yet, in order; the first is out while +posting+.
  let waiting = [];
  let posting = false;
  let known = null; // whether chi web has the list (null: no answer yet)
  let failed = false;
  let last = null;
  let doubt = false;
  let began = null; // when the newest list's break did (ms)
  const again = new WeakMap(); // a body that failed: its list's +began+

  function inTime(promise) {
    return new Promise((resolve, reject) => {
      const timer = later(() => reject(new Error("no answer in time")), LIMIT_MS);
      promise.then(resolve, reject).finally(() => forget(timer));
    });
  }
  const beganAt = (list) => now() - list.since_s * 1000;
  function take(list, how) {
    doubt = !list && !!last;
    last = list;
    if (list) began = beganAt(list);
    onList(list, how);
  }

  async function post() {
    if (posting || !known) return;
    posting = true;
    while (waiting.length) {
      const body = waiting[0];
      const fresh = latest.begin();
      const done = () => { waiting = waiting.filter((one) => one !== body); };
      try {
        const data = await inTime(api("POST", AWAY_PATH, body));
        done();
        if (waiting.length || !fresh()) continue;
        failed = false;
        take(data?.away ?? null, { look: false, own: true });
      } catch (e) {
        failed = true;
        if (refused(e) || (body.close && again.has(body))) done();
        else {
          again.set(body, began);
          // By the time it goes again it is no touch of now.
          if (body.open) body.touch = false;
          break;
        }
      }
    }
    posting = false;
  }

  function answer(promise, { look = false } = {}) {
    const counts = posting ? () => false : latest.begin();
    inTime(promise).then((data) => {
      known = !!data && "away" in data;
      if (!known) {
        waiting = [];
        failed = false;
        return;
      }
      if (!posting && data.away) {
        const at = beganAt(data.away);
        waiting = waiting.filter((body) => (again.get(body) ?? null) === null || sameBreak(again.get(body), at));
      }
      if (!posting && waiting.length) return post();
      if (!counts()) return;
      failed = false;
      take(data.away, { look, own: false });
    }, () => { if (counts()) failed = true; });
  }

  function open(id, { touch = true } = {}) {
    if (known === false) return;
    if (waiting.some((body) => body.open === id && body !== (posting && waiting[0]))) return;
    waiting.push({ open: id, ...(touch ? {} : { touch: false }) });
    post();
  }

  function close() {
    last = null;
    waiting = [{ close: true }];
    post();
  }

  return { answer, open, close, asking: () => failed || doubt || waiting.length > 0 };
}
