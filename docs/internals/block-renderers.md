# Block renderers: bundles that draw fenced blocks in chi web

A bundle's JS turns a fenced block in an answer (```` ```mermaid ````) into a picture in the owner's page. No tool, no
toolkit. The bundle's side is [plugins.md](../plugins.md#block-renderers); this page is the mechanism and the security
model. The TUI is untouched: it shows a fence as source.

## The path

1. `MarkdownRenderer` keeps the language: syntect drops it from the HTML, so a second parse walks the `code_block` nodes
   in document order and zips them with the fragment's `<pre>`s, setting `data-lang` after sanitize's walk. Only the first
   word, downcased, matching `BlockRenderers::LANG`. A count that differs sets nothing. **`web.markdown` off means no
   `<pre data-lang>`, so nothing draws.**
2. `BlockRenderers.for_installed` (manifest `block_renderers:`, read through `InstalledBundles::Record#manifest`: the bundle's
   kept `manifest.yml`, else its record's mirror, so chi web needs no plugins, and a bundle installed by a chi that
   didn't know the key draws once a kept manifest is there) lists
   who draws what: `GET /api/block_renderers`, `block_renderers` (the owner's). `GET /api/block_renderers/:bundle/:file` serves a file, `block_renderers`:
   the URL's names go through `BlockRenderers.script_path` (membership in a listed renderer's `load` before any path is
   made), then `InstalledBundles::Dir#file_refusal(:scripts, …)` (the check a context provider's scripts get too); a file with no recorded sha, a missing one or a changed one is 409
   `renderer_changed`, each with its own reason. ETag + `no-cache`, as static files. A `block_renderers:` list that
   doesn't parse is logged once per bundle and problem (each list request and file fetch reads it); a bundle this chi is
   too old for (`requires_chi`) draws nothing, logged once per bundle and version (`block_renderers_too_new`).
3. `block_watch.js` (`createBlockWatch`, made by `block_host.js`'s `createBlockHost`, wired by `diagram_wiring.js wireDiagrams` from `app.js`; a participant's page
   gets the core drawers only, no bundle's renderers: `block_renderers`) finds and watches the blocks; `block_host.js` is its frame drawer (`createFrameDrawer`). The watcher asks an
   ordered list of drawers, core ones first (`inline_widgets.js` for `chi-ui`: [inline-widgets.md](inline-widgets.md)), then the frame drawer, which waits for `/api/block_renderers`;
   the first that `claims` the block's language draws it, and a language none claims is left alone. The list is the
   machine's; the frame drawer claims nothing for a bundle that is out of the open session (`leftOut`: the
   store's `outBundles`, the show's and `GET …/context`'s `out_bundles`), so its blocks stay plain code. When it changes
   (`/bundle NAME`: the store's `blocks` redraw, in `wireDiagrams`) the turn roots are scanned again. The contract
   (`claims`, `needsDraw`, `draw`, its `reconsider`, `sessionChanged`) is in the module's header. The shared DOM
   helpers live there too: `failBlock` and its `.block-note` (a click copies it), `holdingView`, `rejoin`, the
   toggle's listener; frames, the cache, hang marks, size checks, the click that opens the picture viewer and the theme
   redraw stay in `block_host.js`. One `MutationObserver` per turn root,
   filtered to `TEXTS` (`text_roots.js`), so cards, a lead-in bubble, question replies and delegate reports never draw, and
   every path that adds a block to a root is seen the same way. One `IntersectionObserver` per scroller, with an explicit `root`
   (with `root: null`, `rootMargin` doesn't pass an `overflow: auto` in between). Closed `<details>` fire on open. **A
   move isn't over when it is seen:** a block waiting to come near is watched by its scroller's observer, so one that moves
   to another scroller (the stage's `.ts-scroll` hands a long answer to `#history`) is watched there, or it never draws.
4. `block_frame.js` (`createBlockFrame`): one hidden frame per language, made on first need, one render at a time, 15 s per
   call, the renderer files' fetch included (browser `fetch` has no timeout; a fetch past it is a failed load). A timeout, a
   dead frame or a session switch drops it, and a drop rejects whatever is pending, the load too. Handshake `loaded` → `code {files}` → `ready | failed`,
   then `render {id, source, theme}` → `done {id, svg, regions?} | error {id, message, bundle?}`. The bootstrap's
   `window.chi` is `{ defineRenderer, features: { regions: true } }`: a renderer returns the SVG, or `{ svg, regions }`
   ([Regions](#regions)). An object without a string `svg` is the bundle's bug, `error {bundle: true}`: its
   `FrameError` isn't `renderer`, so the block fails with its line and no fix is asked; a renderer that throws, or
   returns no object at all (`undefined`, `null`, a number), is as before: a failed render that may be the model's
   (a renderer can return nothing for a source it can't draw), so `renderer` and fixable. Kept so on purpose: the
   bundle flag is for what only a bundle returns (an object), and a bundle's measuring stays inside its own `try`.
   `createBlockFrame`'s `draw` resolves `{svg, regions}` (`render` returns its SVG alone); `block_host.js` uses `draw`.
5. On success a `<figure class="block-drawn">` goes right before the `<pre>`, which stays in the DOM, `hidden`, so whatever
   reads text (copy, a claim's walk, fold thresholds) sees what it did. **The DOM is the state** (`block_source.js`): a Revise
   clone arrives with both. On failure the `<pre>` stays, marked `data-block-failed`, with one muted line: an attribute CSS
   shows, never markup, and not in the bubble's `textContent`, which the page's dedupe and an annotation read (`copy.js`'s rule). CSS content can't be selected, so a click on the line copies its words.
   The toggle has an icon and an `aria-label`, no text (`copy.js`'s rule). A jump into the source shows it (`revealInHistory`).
   For a screen reader: the hidden `<pre>` isn't read, so the `<img>`'s alt names the toggle that shows it ("mermaid
   diagram, its source under the Show the source button"). In the answer the picture is always fitted to the column. A
   click on it opens the page's picture viewer (`createBlockHost`'s `openPicture`, app.js's `picture_viewer.js`;
   [web-frontend.md](web-frontend.md#picture-viewer)) with its `data:` URL and its size from the viewBox, zoomable and
   movable there. The same is a `.block-zoom` button
   ("Open in the viewer": icon, `aria-label`) for the keyboard: before the toggle, shown on keyboard focus only, and
   taking no pointer while hidden; Esc in the viewer gives it the focus back.
6. Cache: a `Map` on `lang + theme + source`, about 200 entries, holding the `data:` URL and, when the renderer reported
   some, the cleaned regions (so a cache hit, a Revise clone and a theme's redraw carry their own; a click finds the
   entry by the `<img>`'s `src`, `pictureOfFigure`, at most 200 compares: an evicted entry gives the picture alone); a later `bubble.innerHTML` wipes the
   figure and the observer redraws in the same pass. No `crypto.subtle`: it's undefined on a plain-http LAN address. A system
   theme change redraws through the figure (a hidden `<pre>` never intersects).
7. The view: a viewer at the bottom stays there (`scroll.js keepFollowing`); a block drawn above a reader's view keeps
   what they read in place (checked in Chromium and WebKit).
8. **A maximum picture, in the page, for any renderer** (`block_host.js oversize`): 50,000 px a side and 100M px. Mermaid's
   secure keys don't cover diagram sizes, so a model's `%%{init:{"sequence":{"height":50000000}}}%%` otherwise gives an image
   33M px tall, which breaks the session's scrolling. Eval 0012's real diagrams reach about 2,600 px a side and 3.5M px;
   a chain of 240 edges or a sequence of 1,000 messages still fits. **The decoded and displayed size is what counts.** The root's box comes
   from `DOMParser`, never a regex over model-influenced XML (exponents, a comment holding `<svg`, a `>` in an attribute, entities and
   prefixes all fooled one), and a vast one isn't decoded. Then the decoded size is checked: over the maximum, or a width or
   height of 0 (WebKit's 0 x 150 for a viewBox it can't hold), the block stays source with its line. `.block-img`'s CSS
   `max-height` says the same number, a backstop whatever the parsing gets wrong. The decode is bounded too
   (15 s, the mark on until it ends). A very wide picture stays at least 120 px tall and scrolls sideways instead of a sliver.

## Regions

A renderer may report where a diagram's parts are, so the picture viewer can make them tappable
([web-frontend.md](web-frontend.md#picture-viewer)). What it returns beside its SVG, and what the page keeps:

```js
{ kind: "node" | "group" | "edge" | "note",
  id: "BR",            // the source's own name, text; "" when none
  label: "Bridge",     // what the picture shows, text; "" when none
  box: [x, y, w, h],   // fractions of the picture, 0..1; required but for an edge (its label's box)
  points: [[x, y], …], // edge only: 2..16 points along its line
  from: "BR", to: "EN" // edge only, optional: its ends' ids
}
```

**Regions are untrusted**: the bundle is trusted, its input is model-written, and a renderer bug must not reach the
page or stall it. Two gates:

1. **In the frame** (`BOOTSTRAP`): `regions` is sent only when it is an array of at most 600 (`MAX_REGIONS`); otherwise
   the `done` carries none and nothing of it is cloned (a 2M-entry array took 0.4 s in Chromium and 1.4 s in WebKit to
   post, on the page's thread). And what is posted is the frame's **bounded copy** of each entry: its known keys only,
   strings cut to 200 characters (anything else `""`), a box only of 4, at most 16 points, numbers only (else `NaN`),
   a non-object entry `null`; so nothing vast or uncloneable is ever cloned (600 regions with one-megabyte labels,
   posted as they were, crashed a Chromium tab; copied, the render took 2.6 ms in Chromium and 1 ms in WebKit against
   0.2 and 0 without regions). Regions that throw when read (a proxy) are dropped, and a post that throws anyway is
   sent again without them.
2. **In the page**, `block_regions.js cleanRegions` (pure), before the picture is cached: not an array, or over 600 →
   none; a running budget of 128 KB over the *cleaned* fields (kept strings' lengths, 12 per number), past it → none
   (`MAX_REGION_BYTES`); an entry that isn't a plain object or whose `kind` isn't one of the four → skipped; `box`
   exactly 4 finite numbers, clamped to 0..1 and cut to the picture, no area → skipped (an edge loses its box);
   `points` 2..16 pairs of finite numbers, clamped, else the edge is skipped; `id`, `label`, `from`, `to` strings only
   (never `String()` of an object), controls and line separators a space, bidi, zero-width and lone surrogates gone,
   whitespace runs one space, cut by code points to 80 (`label` 120); only own keys of known names are read, and the
   result is new objects. A region left with no name is skipped (a node, note or group with neither `label` nor
   `id`; an edge with no `label` and not both ends): the card and a button name a region by the diagram's own text
   only, and the page never makes one up (a "node 3" means nothing in the source, nor to the model). Nothing stringifies the raw data (structured clone keeps cycles and BigInt). A list dropped
   whole is said once per language (`console.warn`, its count, no model text). **Never cut**: past a cap the picture
   shows with nothing tappable.

**What the page does with a region's text: `textContent`, an `aria-label`, composer text. Never markup, a selector, a
URL, a `data-*` value another module reads back, or a key into an object.** Numbers become percent offsets in
`style` and the points of the page's own `<polyline>`, through lit bindings. Nothing reaches the server, a session
file, the DOM of an answer or the model. Cost: 1–2 ms per render in the frame (measuring is the bundle's), one
`cleanRegions` per render in the page, 1–4 KB a real diagram in the cache.

## A failed block is asked for again

One mechanism for every drawn block, a `chi-ui` picks or walk (core's drawer) and a bundle's renderer (chi-mermaid's
`mermaid`): a block the owner's page can't draw **in the newest answer**, for a reason that is the model's (a refused
`chi-ui` block, a renderer's own `error`), is asked for once more as a side request, and the answer is patched. No
message is sent and no turn runs. `web.block_fix: off` ([configuration.md](../configuration.md)) is the page as before:
the web route answers `404` instead of relaying a block fix.

```
page: a drawer fails a block in the newest answer, marked fixable
  └─ POST /api/sessions/:id/blocks/fix {turn_id, lang, source, reason}   (chi web, block_renderers: Web::BlockFixRoutes)
       → Bridge POST /session/:id/blocks/fix (Bridge::BlockFixRoute) → Engine#fix_block
         ├─ the answer's stamp knows this block → 200 {state: "fixed" | "failed"}
         └─ else 202 {state: "running", key}; a side thread asks the model, checks the answer,
            queues the result and wakes the worker's loop
worker loop, between turns (before any queued prompt): Engine#apply_block_fixes
  └─ patches the answer (its text, or its display), stamps it, saves, announces :block_fix
page: on :block_fix → re-reads that answer; the patched block draws as any block
reload: the answer is the patched text; the render marks the block from the stamp
```

**The request** (`BlockFix.request`, `Engine::BlockFixPart`): `ask_side_model`, as `/btw` and ctx.ask_model, on the
session's model: the conversation up to and including the answer as the side transcript (`Plugin::SideQuestion`, its
last 32,000 characters; display-only keys gone), then the failed block, its language and its error (cut to 300
characters, in the user part only). `BlockFix::SYSTEM` asks for the corrected block only, in one fence; for `chi-ui` the
schemas follow (`InlineWidgets::FIX_RULES`: core can't read the inline-widgets bundle's prompt sections). No tools,
thinking off, 25 s, 6,000 tokens out. It shows as `block-fix` in `/stats`' side line, always the owner's.
`BlockFix.extract` takes the first fence of the answer (else the whole answer); it is refused when the answer was cut
off at its limit, empty, the same block, or over 16 KB, and a `chi-ui` fix must parse (`BlockFix.check`). Any other
language passes: only the page can draw it.

**Where the block is** (`BlockFix.locate`, `locate_all`, `replace`, `replace_all`): commonmarker, the page's render's
parser (`MarkdownParser` loads it for the render and the worker), walks the `code_block` nodes; each in that language
whose normalised source is the block's is a copy of it (an answer may repeat a block: a fix patches every copy, so none
is left to fail and be asked for again), and its `source_position` gives its body's lines. `replace` keeps the fence lines and gives each
new line the old body's indent (a list item's) and the text's own line ends. A block in a blockquote isn't fixed (its
lines carry `> `). A block's identity is `BlockFix.key`: SHA-256 of the language and the normalised source, 32 hex
characters.

**The route's answers** (`Engine#fix_block`): 409 `fix_unavailable` (no session, a scratch one, no commonmarker), 413
`block_too_large` (over 16 KB), then the turn's answer (`AnswerTail.find` by turn id; none: 409 `block_not_found`; one
you or a plugin hid or masked: 409 `answer_not_sent`, the request would carry its text, and the page's line
shows the refusal's own words (`block_fix_note.js` state `refused`, no Ask in chat); the conversation sent goes
through `LLMContextView.side`) and
**its stamp before its text**: 200 with the stamp's state when the stamp knows the block, even when the block is no
longer in the answer (a page that drew the answer before its fix, a second tab: `fixed`, and it reads the answer
again); a block that is a fix and fails again, or a `fixed` block still in the shown text (a copy no fix reached),
answers `failed`, never `fixed`, so a page can't redraw and ask again. The 202's `key` is the block's
`BlockFix.key(lang, source)`; the page stores it so a `:block_fix` event settles only that block while another is still
running. A pre-202 event or an older worker without a key keeps the page's all-asked fallback. Then 409 `block_not_found` (the source isn't a
block of the answer), 202 `running` while that answer's block is asked (in flight per answer and block: the same block
in a newer answer is that answer's own ask), 429 `fix_limit` past 2 blocks of one answer (`BlockFix::PER_ANSWER`: its
stamp and its asks in flight or waiting, so a reload's page can't ask for a third), 429 `fix_busy` past 2 in flight
(`MAX_RUNNING`). The answer is resolved once, there: the result carries its **anchor** (its index in the conversation, its digest as `Bridge::TurnDrawings`
computes one, and the turn counter: `Engine#turn_messages` counts each turn).

**The write: on the worker's loop, between turns, never from the request's thread.** A running turn holds its own copy
of the conversation and writes it back at its end. `Worker::BlockFixesPart#apply_block_fixes` runs in each pass that
runs the queued commands, after them and before the notes and the next prompt (the idle pass and each input file's
step); the result's thread wakes the loop (`Engine#block_fix_ready=`, `Waker#wake`). Under the event lock, four
outcomes:

- **No turn started since the ask, and the answer is still the newest** (`AnswerTail.find`; notes, a `!cmd` line and
  `/continue no` land after an answer without a request, so "the last message" isn't the test): its `content` is
  patched, its `display` too when a hook set one, and on `api: anthropic` its saved blocks (`anthropic_content`, which
  `AnthropicWire#assistant_blocks` sends as they are): the text block that holds the block whole, else the blocks are
  dropped and the answer goes as its text. A thinking block is never touched (with the blocks dropped, the answer's
  thinking blocks go with them: the `thinking` text stays on the message, a final answer with no `tool_use` is valid
  without them, and `ReasoningHistory.earlier_thought?` reads `thinking` too). The next turn sends the patched answer.
  A fix asked as its own turn ends (the page asks on the end event, before the turn's hooks are done) counts as no turn
  since.
- **A turn started since** (or was running at the ask): only `display` (`AnswerDisplay::KEY`, what the page renders in
  place of `content`; never sent to a model). No message a model has been sent is rewritten, so no prompt cache is
  invalidated.
- **The answer is still there but the fix can't land** (the block left its shown text, say a hook's new display; or the
  patched display would pass `AnswerDisplay::MAX_CHARS`, on either path): the block is stamped `failed` with the
  reason ("the answer changed", "the fix is too long"), so a reload doesn't ask again.
- **The answer is gone** (its digest changed: a rollback, a new text; the turn id now names another answer: a reminder
  turn's id names no prompt, so it falls back to the newest answer): the fix is dropped (`state: "dropped"`), no stamp.

A fix in an answer's text moves its digest; the engine keeps the move (`@block_fix_moved`), so the answer's other
block, asked before that fix landed, still finds its answer (and its event's `was_digest` is the digest it patched).
The move map is capped at `MOVED_DIGEST_LIMIT = 64`: the oldest move is evicted, so a fix landed after 64 later
text-changing moves no longer finds and patches the older answer.

A failed ask stamps the answer only. Each outcome is one `Log.info(:model, "block_fix_<state>", lang:, key:, bytes:, ms:,
landed:, reason:)` line (never the source) and one `:block_fix` event (`turn_id`, `key`, `lang`, `state`, `landed`,
`reason`, and the answer's digest before and after: `was_digest`, `digest`). A participant never gets it
(`ParticipantView::DROPPED`). A pending result doesn't keep a worker alive: an idle exit or a stop loses it, and the
page's give-up shows "Ask in chat".

**The stamp** (`BlockFix::STAMP`, `block_fixes` on the answer's model message: `{key, fixed_key, state, reason, at}`
per block asked) is display only (`AnswerDisplay::DISPLAY_ONLY`) and rides both loops' allowlists (`ChatLoop#plain`,
`KernelLoop#sanitize_history`). It is why nothing is asked twice: a reload, a second tab and a re-rendered bubble get the
stamp's answer. `Web::MarkdownRenderer#render(block_fixes:)`, from `MessageDisplay`'s answer render only, marks a block
that is a fix `data-block-fixed` and one whose fix failed `data-block-fix-failed`; an unstamped answer's HTML is as
before.

**The page** (`block_fix.js`, `block_fix_note.js`; [web-frontend.md](web-frontend.md#a-failed-block-asked-for-again)):
a block failed by the model's input (a refused `chi-ui` block, a renderer's own `error`: `FrameError.renderer`) is
marked fixable; a failure that isn't the model's (the renderer didn't load, a hang, a timeout, over 64 KB, a picture
too large) keeps today's line, with no button. In the newest answer the line reads "· asking for a fix…" with a
pulsing dot; the fixed block draws as any block, with "Drawn after a fix" under it. A fix that didn't help says so
with an **Ask in chat** button (it fills the composer with "The X block in your answer didn't draw: reason. Please
send it again, corrected."; never sends), as does an older answer's failed block and an answer's third. A live worker
without the feature (`workerPredates`, with the store's `bridgeUp`): "· restart this session to fix"; a worker that
isn't up is asked, and chi web's 503 `not_live` gives the plain line. An answer is read again at most once per block
for the page's life, so a copy still failing after the redraw says a fix didn't help. No word within `GIVE_UP_MS`
(60 s) of a 202 and the page gives up on the blocks it asked for; a redraw it can't show (the answer's re-read fails or
finds no bubble to write) settles them the same way: the plain line with Ask in chat
([web-frontend.md](web-frontend.md#a-failed-block-asked-for-again)). The terminal and a participant's page show nothing new.

**The turn's drawing.** A patched `content` changes the digest the turn's drawing line ends on (`TurnDrawings#holds?`),
so the Bridge's `TurnDrawings` (an observer of `:block_fix` with `landed: "answer"`) writes that turn's line again with
the new end digest, when the old one ended on the answer as it was (`was_digest`). A `display` patch keeps the digest.

**What a content patch costs**: nothing on a remote prefix cache or on Anthropic's Messages API (the cached prefix ends
before the answer); on llama.cpp the slot re-evaluates from the patched block, a few hundred tokens, and the turn-end
warm-up's gain is lost for that one turn ([prompt-caching.md](prompt-caching.md#the-turn-end-warm-up)). A `!rollback` or
a canceled Continue can restore a checkpoint from before the patch: the answer comes back unpatched and unstamped and may
be asked for once more.

## Security model

The bundle's JS is trusted (installing a bundle already means trusting it, [plugins.md](../plugins.md#trust)). **Its input
is model-written**, so a renderer bug or an injected diagram must not reach a page that controls sessions.

| Layer | What it stops |
|---|---|
| `<iframe sandbox="allow-scripts">`, never `allow-same-origin` | reading the parent; reading gated responses |
| CSP meta in the srcdoc (`block_frame.js FRAME_CSP`) | fetch, POST, beacon, image, CSS url, prefetch/preload. Without it WebKit sent the session cookie on the frame's GET |
| Page header `frame-src 'none'` (`App::FRAME_HEADERS`; srcdoc frames still load and run under it) | self-navigation, meta refresh, anchor click, which leak past the frame's CSP in both browsers |
| `delete window.RTCPeerConnection` + `webkitRTCPeerConnection` in the bootstrap, before any bundle code | the plain WebRTC call only |
| Output only as `<img src="data:…">` | scripts and remote images inside the SVG don't run or load |
| Regions capped in the frame, cleaned in the page (`block_regions.js`), used as text and numbers only | a renderer's regions as markup, a selector or a URL; a vast or uncloneable list stalling the page |

**Hard rules.**

1. Never `allow-same-origin`. Never `innerHTML` the frame's output. SVG goes only into a `data:` URL for an `<img>`.
2. **Never `blob:` for the SVG.** A blob inherits chi web's origin, and the browser's own "Open Image in New Tab" and drag-to-tab
   navigate to it, where its script reads a gated route with chi's origin and cookie. Opened as a document, a `data:` SVG
   has origin `null` and can't read chi's API; WebKit may still attach a same-host cookie to a request it makes (seen with a
   test cookie to another port), so what holds is that the answer stays unreadable, not that no cookie is ever sent.
3. The page accepts messages only where `e.source === frame.contentWindow`, of known types, and treats them as data
   (`frameMessage`). No other window `message` listener exists on the page (`spec/web/public/message_listeners.test.js` keeps it so).
4. Code enters the frame by postMessage from the page's own authenticated fetch (the frame's CSP closes its network but for
   WebRTC, the residual risk below, and it has no cookie),
   then as `script.text = code`. `eval` doesn't work: a library's `"use strict"` keeps its global local. A syntax error doesn't
   throw: it reaches the frame's error event, as a failed load. `fetchRendererFile` requires `res.ok` and a JS content type, so a
   proxy's sign-in HTML is never passed in as code.

**Residual risk, accepted for v1.** Code running in the frame can send what the frame holds over WebRTC: the diagram sources it
has rendered. A nested `srcdoc` frame gets a fresh `RTCPeerConnection` and still sends packets, in both browsers, and no CSP
stops WebRTC. It can't reach the page, cookies or sessions, and it needs a renderer compromised through its input. To limit
what it holds, the frame is dropped on a session switch.

**The hang.** The frame shares the page's thread, so a timer can't fire during a hang, and the model's input drives the
renderer's runtime. So a source over 64 KB stays source, and before each render a `sessionStorage` mark (`chi_block_rendering:`,
per block) is written and cleared after; a block whose mark is still there on load stays source with its muted line. A timeout
keeps the mark too. It is per tab: a new tab tries again. A reload during a render isn't a hang: `pagehide` clears the marks of renders
under 15 s old. A page truly hung never runs it. A render that ends after holding on over 10 s (`SLOW_RENDER_MS`) draws now and keeps its
mark, so it stalls the page once and not on every load; several such blocks still stall once each, and one under the bound stalls every
load. Real Mermaid's worst was about 1 s, so that takes a bad renderer. A mark of a render still running isn't a leftover: a bubble
rewritten or cloned meanwhile has its blocks wait for that render (`coming`), and each draws into whichever is connected.
No real hang has been produced; this is a guard.

A navigation a hostile renderer tries is blocked, but in Chromium it leaves the frame on an error page, so that render times out at
15 s and the frame is dropped. Not a concern for a working renderer, and the page stays usable meanwhile.

## Not done

Firefox isn't tested: if its CSP blocks srcdoc under `frame-src 'none'`, the frame never answers and blocks stay source.
Interactive output (a visible frame running the model's own code) isn't built: nothing secret could be in such a frame, and a busy
loop would stall the page.
