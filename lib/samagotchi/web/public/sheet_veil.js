// The veil under a phone's bottom sheet (chip_popover.js, context_chips.js):
// a clear layer over the rest of the page while the sheet is open, so a tap
// outside only closes the sheet. A sheet's dim is its own shadow, which takes
// no taps: without the veil the tap also pressed what was under it (+, Stop
// turn, a card). A popover beside its chip has none: there a click outside is
// the page's too.
//
// A module of its own: the page's modules are cached at unversioned URLs,
// and a new export on an old module would blank the page.

// @param pop the sheet's element: the veil goes right before it, at the same
//   z-index (index.html .sheet-veil), so what is over the sheet stays over both
// @param onTap closes the sheet, the focus back at its opener
// @return (on) => puts it there, or takes it away; the same twice is fine
export function createSheetVeil(pop, { doc = document, onTap }) {
  const veil = doc.createElement("div");
  veil.className = "sheet-veil";
  veil.setAttribute("aria-hidden", "true");
  // On the veil itself: Safari on a phone sends no click for a plain element without a listener.
  veil.addEventListener("click", onTap);
  return (on) => {
    if (!on) veil.remove();
    else if (!veil.isConnected) pop.before(veil);
  };
}
