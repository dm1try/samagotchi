// A change that restarts the prompt cache asks first (CacheConfirm): this
// tab's own command bubble then is a warning block, its title ("Switch to
// qwen-3.5?"), its body (when the cost lands and how much; "Nothing has
// changed yet.") and one solid button that sends the --yes line. It stays a
// `.bubble.command` (the kept bubbles, the resync and the anchors find it by
// that class and its .command-line): commands.js drawCommandBubble draws it.
// An older worker's confirm has no title: today's bubble and Apply.
//
// A new module: the page's modules are cached at unversioned URLs, and a new
// export of an old one leaves a cached copy without it
// (docs/internals/web-frontend.md). Plain DOM, no lit: commands.js loads
// without a DOM.

const SVG = "http://www.w3.org/2000/svg";

// The block's words from a command_ran's confirm, or null for an older
// worker's (no title or body).
export function confirmBlockOf(confirm) {
  if (!confirm || typeof confirm.title !== "string" || typeof confirm.body !== "string") return null;
  return { title: confirm.title, body: confirm.body, button: typeof confirm.button === "string" && confirm.button ? confirm.button : "Apply" };
}

// The warning triangle before the title (decor: the title says it).
function warnIcon(doc) {
  const svg = doc.createElementNS(SVG, "svg");
  svg.setAttribute("class", "cc-icon");
  svg.setAttribute("viewBox", "0 0 14 14");
  svg.setAttribute("aria-hidden", "true");
  for (const d of ["M7 1.5l6 11H1z", "M7 5.5v3.2M7 10.4v.1"]) {
    const path = doc.createElementNS(SVG, "path");
    path.setAttribute("d", d);
    svg.appendChild(path);
  }
  return svg;
}

// Draws +block+ into +div+ (a command bubble, its .command-line already in
// it): the title, the body and the button that sends +confirm+ (the --yes
// line; app.js's delegated click on [data-confirm-line]).
export function drawConfirmBlock(div, { block, confirm }) {
  const doc = div.ownerDocument;
  div.classList.add("cache-confirm");
  div.setAttribute("role", "group");
  const title = doc.createElement("div");
  title.className = "cc-title";
  title.append(warnIcon(doc), doc.createTextNode(block.title));
  const body = doc.createElement("div");
  body.className = "cc-body";
  body.textContent = block.body;
  const apply = doc.createElement("button");
  apply.type = "button";
  apply.className = "command-confirm cc-apply";
  apply.dataset.confirmLine = confirm;
  apply.title = confirm;
  apply.textContent = block.button;
  div.setAttribute("aria-label", block.title);
  div.prepend(title, body);
  div.appendChild(apply);
}
