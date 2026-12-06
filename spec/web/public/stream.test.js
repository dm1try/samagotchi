import test from "node:test";
import assert from "node:assert/strict";
import { openStream } from "../../../lib/samagotchi/web/public/data.js";

class FakeEventSource {
  constructor(url) {
    this.url = url;
    this.listeners = new Map();
    this.closed = false;
    this.onerror = null;
  }
  addEventListener(type, fn) {
    const list = this.listeners.get(type) || [];
    list.push(fn);
    this.listeners.set(type, list);
  }
  dispatch(type, raw = {}) {
    const list = this.listeners.get(type) || [];
    list.forEach((fn) => fn(raw));
  }
  fireError() {
    if (typeof this.onerror === "function") this.onerror();
  }
  // The response's headers came (200): the browser's open event.
  open() {
    if (typeof this.onopen === "function") this.onopen();
  }
  close() {
    this.closed = true;
  }
}

test("openStream listens for every type it has a handler for, a new type included", () => {
  const esHolder = {};
  const Fake = class extends FakeEventSource {
    constructor(u) {
      super(u);
      esHolder.es = this;
    }
  };
  const seen = [];
  openStream("abc", 0, {
    turn_started: () => seen.push("turn_started"),
    some_new_event: (d) => seen.push(d.n),
    not_a_handler: "ignored",
  }, { EventSourceImpl: Fake });
  assert.deepEqual([...esHolder.es.listeners.keys()], ["turn_started", "some_new_event"]);
  esHolder.es.dispatch("some_new_event", { data: JSON.stringify({ n: 7 }) });
  assert.deepEqual(seen, [7]);
});

test("openStream dispatches JSON events to the right typed handler", () => {
  const url = "/api/sessions/abc/stream?from_seq=0";
  let es;
  const seen = {};
  const control = openStream(
    "abc",
    0,
    {
      generation_chunk: (data) => {
        seen.chunk = data.content;
      },
      turn_completed: (data) => {
        seen.completed = data.turn_summary.output;
      },
      reset: (data) => {
        seen.reset = data.session_state_snapshot;
      },
    },
    {
      EventSourceImpl: class extends FakeEventSource {
        constructor(u) {
          super(u);
          es = this;
        }
      },
    },
  );

  assert.equal(es.url, "/api/sessions/abc/stream?from_seq=0");
  assert.equal(typeof control.close, "function");

  es.dispatch("generation_chunk", { data: JSON.stringify({ content: "hel" }) });
  es.dispatch("turn_completed", {
    data: JSON.stringify({ turn_summary: { output: "done" } }),
  });
  es.dispatch("reset", {
    data: JSON.stringify({ type: "reset", session_state_snapshot: { status: "idle" } }),
  });

  assert.equal(seen.chunk, "hel");
  assert.equal(seen.completed, "done");
  assert.deepEqual(seen.reset, { status: "idle" });
  assert.equal(control.live, true);
});

test("openStream falls back to text when JSON.parse fails", () => {
  const seen = {};
  const esHolder = {};
  const Fake = class extends FakeEventSource {
    constructor(u) {
      super(u);
      esHolder.es = this;
    }
  };
  openStream(
    "abc",
    0,
    { generation_chunk: (data) => { seen.r = data; } },
    { EventSourceImpl: Fake },
  );
  esHolder.es.dispatch("generation_chunk", { data: "not-json" });
  assert.deepEqual(seen.r, { text: "not-json" });
});

test("openStream listens for provider retries and plugin init waits", () => {
  const esHolder = {};
  const Fake = class extends FakeEventSource {
    constructor(u) {
      super(u);
      esHolder.es = this;
    }
  };
  const seen = [];
  openStream("abc", 0, {
    generation_retrying: (d) => seen.push(["retry", d.attempt]),
    plugin_init_wait: (d) => seen.push(["wait", d.tasks.length]),
  }, { EventSourceImpl: Fake });
  esHolder.es.dispatch("generation_retrying", { data: JSON.stringify({ attempt: 2 }) });
  esHolder.es.dispatch("plugin_init_wait", { data: JSON.stringify({ tasks: [{}] }) });
  assert.deepEqual(seen, [["retry", 2], ["wait", 1]]);
});

test("openStream only registers listeners for supplied handlers", () => {
  const seen = [];
  const esHolder = {};
  const Fake = class extends FakeEventSource {
    constructor(u) {
      super(u);
      esHolder.es = this;
    }
  };
  const control = openStream(
    "abc",
    3,
    { turn_started: () => { seen.push("turn_started"); } },
    { EventSourceImpl: Fake },
  );
  assert.equal(esHolder.es.url, "/api/sessions/abc/stream?from_seq=3");
  assert.equal(esHolder.es.listeners.has("generation_chunk"), false);
  assert.equal(esHolder.es.listeners.has("turn_started"), true);
  control.close();
  assert.equal(control.live, false);
  assert.equal(esHolder.es.closed, true);
});

test("non-integer from_seq defaults to 0", () => {
  const esHolder = {};
  const Fake = class extends FakeEventSource {
    constructor(u) {
      super(u);
      esHolder.es = this;
    }
  };
  openStream("abc", undefined, {}, { EventSourceImpl: Fake });
  assert.equal(esHolder.es.url, "/api/sessions/abc/stream?from_seq=0");
});

// A cursor from a worker's snapshot (`<seq>-<epoch>`): a Bridge of another
// worker answers it with a reset instead of skipping events.
test("streams from a string event id as it is", () => {
  const esHolder = {};
  const Fake = class extends FakeEventSource {
    constructor(u) {
      super(u);
      esHolder.es = this;
    }
  };
  openStream("abc", "40-1a2b3c4d", {}, { EventSourceImpl: Fake });
  assert.equal(esHolder.es.url, "/api/sessions/abc/stream?from_seq=40-1a2b3c4d");
});

test("onStreamError fires when connection closes before any events", () => {
  const esHolder = {};
  const Fake = class extends FakeEventSource {
    constructor(u) {
      super(u);
      esHolder.es = this;
    }
  };
  let errorFired = 0;
  const control = openStream("abc", 0, {}, { EventSourceImpl: Fake, onStreamError: () => errorFired++ });
  esHolder.es.fireError();
  assert.equal(errorFired, 1);
  assert.equal(esHolder.es.closed, true);
  assert.equal(control.live, false);
});

test("onStreamError does not fire after events were received", () => {
  const esHolder = {};
  const Fake = class extends FakeEventSource {
    constructor(u) {
      super(u);
      esHolder.es = this;
    }
  };
  let errorFired = 0;
  openStream("abc", 0, { generation_chunk: () => {} }, {
    EventSourceImpl: Fake,
    onStreamError: () => errorFired++,
  });
  esHolder.es.dispatch("generation_chunk", { data: JSON.stringify({ content: "x" }) });
  esHolder.es.fireError();
  assert.equal(errorFired, 0);
});

test("onStreamError does not fire after explicit close", () => {
  const esHolder = {};
  const Fake = class extends FakeEventSource {
    constructor(u) {
      super(u);
      esHolder.es = this;
    }
  };
  let errorFired = 0;
  const control = openStream("abc", 0, {}, { EventSourceImpl: Fake, onStreamError: () => errorFired++ });
  control.close();
  esHolder.es.fireError();
  assert.equal(errorFired, 0);
});
test("openStream delivers prompt_restored (a failed turn's prompt handed back)", () => {
  let es;
  let seen = null;
  openStream("abc", 0, { prompt_restored: (data) => { seen = data; } }, {
    EventSourceImpl: class extends FakeEventSource { constructor(url) { super(url); es = this; } },
  });

  es.dispatch("prompt_restored", { data: JSON.stringify({ prompt: "boom", origin: null }) });

  assert.deepEqual(seen, { prompt: "boom", origin: null });
});

test("openStream delivers the command and continue-offer events", () => {
  let es;
  const seen = [];
  const handlers = Object.fromEntries(["command_ran", "continue_offered", "continue_resolved"].map((t) => [t, () => seen.push(t)]));
  openStream("abc", 0, handlers, {
    EventSourceImpl: class extends FakeEventSource { constructor(url) { super(url); es = this; } },
  });

  ["command_ran", "continue_offered", "continue_resolved"].forEach((t) => es.dispatch(t, { data: "{}" }));

  assert.deepEqual(seen, ["command_ran", "continue_offered", "continue_resolved"]);
});

test("openStream hands a context_added (a note joined the conversation) to its handler", () => {
  let es;
  const seen = [];
  openStream("abc", 0, { context_added: (data) => seen.push(data.label) }, {
    EventSourceImpl: class extends FakeEventSource {
      constructor(url) {
        super(url);
        es = this;
      }
    },
  });

  es.dispatch("context_added", { data: JSON.stringify({ label: "slack", text: "x" }) });

  assert.deepEqual(seen, ["slack"]);
});

test("openStream hands a card (a plugin's) to its handler", () => {
  let es;
  const seen = [];
  openStream("abc", 0, { card: (data) => seen.push([data.id, data.title]) }, {
    EventSourceImpl: class extends FakeEventSource { constructor(url) { super(url); es = this; } },
  });

  es.dispatch("card", { data: JSON.stringify({ id: "c1", title: "Hello" }) });

  assert.deepEqual(seen, [["c1", "Hello"]]);
});

class ClosingEventSource {
  constructor() { this.listeners = new Map(); this.readyState = 1; this.onerror = null; }
  addEventListener(type, fn) { this.listeners.set(type, fn); }
  close() { this.readyState = 2; }
}

test("openStream closes and reports a dropped stream instead of letting the browser reconnect with its cursor", () => {
  let es;
  const Impl = class extends ClosingEventSource { constructor(u) { super(u); es = this; } };
  const closed = [];
  openStream("s1", 0, { turn_started: () => {} }, { EventSourceImpl: Impl, onStreamClosed: () => closed.push(true) });

  es.listeners.get("turn_started")({ data: "{}" });
  es.readyState = 0; // the worker left; the browser would reconnect with Last-Event-ID
  es.onerror();
  es.onerror();
  assert.deepEqual(closed, [true]);
  assert.equal(es.readyState, 2);
});

test("a reset resyncs and the stream reopens from the snapshot's id, without another reset", () => {
  const connects = [];
  class Server extends FakeEventSource {
    constructor(url) {
      super(url);
      connects.push(this);
    }
  }
  const open = (cursor) => {
    const stream = openStream("abc", cursor, {
      reset: () => {
        stream.close();
        open("5-e1"); // the resync read says the snapshot's id is 5-e1
      },
    }, { EventSourceImpl: Server });
    return stream;
  };
  open(0);
  connects[0].dispatch("reset", { data: "{}" });
  assert.deepEqual(connects.map((es) => es.url), [
    "/api/sessions/abc/stream?from_seq=0",
    "/api/sessions/abc/stream?from_seq=5-e1",
  ]);
  assert.equal(connects[0].closed, true);
  assert.equal(connects[1].closed, false);
});

// The handle's cursor (P2): where a dropped stream picks up. Seeded only with
// a real event id (`<seq>-<epoch>`): a plain seq can't be told from another
// worker's, and the woken worker's guessed 0 is no cursor at all.
const opened = (fromSeq, handlers = {}, opts = {}) => {
  let es;
  const handle = openStream("abc", fromSeq, handlers, {
    EventSourceImpl: class extends FakeEventSource { constructor(url) { super(url); es = this; } }, ...opts,
  });
  return { handle, es: () => es };
};

test("the handle's lastEventId starts at a real event id it opened from, else none", () => {
  assert.equal(opened("40-1a2b3c4d").handle.lastEventId, "40-1a2b3c4d");
  assert.ok(opened(40).handle.lastEventId === null);
  assert.ok(opened(0).handle.lastEventId === null);
  assert.ok(opened(undefined).handle.lastEventId === null);
});

test("each handled event moves lastEventId; an event with no id leaves it", () => {
  const { handle, es } = opened("4-e1", { turn_started: () => {}, generation_chunk: () => {} });
  es().dispatch("turn_started", { data: "{}", lastEventId: "5-e1" });
  assert.equal(handle.lastEventId, "5-e1");
  es().dispatch("generation_chunk", { data: "{}", lastEventId: "" });
  assert.equal(handle.lastEventId, "5-e1");
  es().dispatch("generation_chunk", { data: "{}", lastEventId: "7-e1" });
  assert.equal(handle.lastEventId, "7-e1");
});

test("opened: on the open event or the first event; false again once closed", () => {
  const first = opened("4-e1");
  assert.equal(first.handle.opened, false);
  first.es().open();
  assert.equal(first.handle.opened, true);
  first.handle.close();
  assert.equal(first.handle.opened, false);

  const second = opened("4-e1", { turn_started: () => {} });
  second.es().dispatch("turn_started", { data: "{}" });
  assert.equal(second.handle.opened, true);
});

test("a stream that opened and dropped with no event is closed (onStreamClosed), not a refusal", () => {
  const seen = [];
  const { handle, es } = opened("4-e1", {}, { onStreamClosed: () => seen.push("closed"), onStreamError: () => seen.push("error") });
  es().open();
  es().fireError();
  es().fireError();
  assert.deepEqual(seen, ["closed"]);
  assert.equal(es().closed, true);
  assert.equal(handle.live, false);
  assert.equal(handle.eventReceived, false);
});
