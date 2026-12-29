// The drawn diagrams' wiring, so app.js holds one line of it (its size cap):
// the block host (block_host.js) with the picture viewer as its openPicture, and
// the viewer closed on a system theme change (the diagram behind is redrawn; the
// viewer holds the old picture). docs/internals/block-renderers.md.
//
// The viewer is made by app.js, not here: createSessionView reads it at once,
// before this runs (boot order). Its regions' layer (picture_regions.js) is made
// here and given to it.
//
// A module of its own: static JS is cached at unversioned URLs.

import { createBlockHost } from "./block_host.js";
import { createRegionLayer } from "./picture_regions.js";

// @param roots the turn roots
// @param sessionId () => the open session's id
// @param drawers the core drawers (inline_widgets.js), asked before the bundles'
// @param renderers false for a page without the bundles' renderers (a participant's)
// @param store the session store: the bundles that are out of the open session
//   draw nothing in it, and one brought in draws its blocks at once
// @param pictures the picture viewer (picture_viewer.js createPictureViewer)
// @return {host, layer} the block host and the regions' layer
export function wireDiagrams({ roots, sessionId, drawers = [], renderers = true, store = null, pictures, win = window, doc = document, ...hostOpts }) {
  const leftOut = () => store?.current.outBundles || [];
  const host = createBlockHost({ roots, sessionId, drawers, renderers, leftOut, win, openPicture: (p, o) => pictures.open(p, o), ...hostOpts });
  win.matchMedia?.("(prefers-color-scheme: dark)").addEventListener?.("change", () => pictures.close());
  let out = leftOut().join();
  store?.on("blocks", () => {
    const now = leftOut().join();
    if (now === out) return;
    out = now;
    for (const root of roots) host.scan(root);
  });
  const layer = createRegionLayer({ doc, win });
  pictures.useLayer(layer);
  return { host, layer };
}
