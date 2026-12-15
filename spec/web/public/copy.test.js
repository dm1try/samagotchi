import "./dom_shim.js";
import test from "node:test";
import assert from "node:assert/strict";
import { bubbleCopyText, codeText, copySource, installCopy, showsAnswer, visibleText } from "../../../lib/samagotchi/web/public/copy.js";

// Just enough of an Element for the copy rules: children, classes, a
// selector test by class names, attributes.
function el(cls, children = [], attrs = {}) {
  const classes = cls ? cls.split(" ") : [];
  const node = {
    nodeType: 1,
    childNodes: children.map((c) => (typeof c === "string" ? { nodeType: 3, nodeValue: c } : c)),
    classList: { contains: (c) => classes.includes(c) },
    getAttribute: (name) => (name in attrs ? attrs[name] : null),
    // ".a, .b" or "tag" selectors, enough for the ones copy.js uses.
    matches: (sel) => sel.split(",").map((s) => s.trim()).some((s) => (s.startsWith(".") ? classes.includes(s.slice(1)) : s === node.tag)),
    querySelector: (sel) => find(node, sel),
  };
  return node;
}
function find(root, sel) {
  for (const c of root.childNodes) {
    if (c.nodeType !== 1) continue;
    if (c.matches(sel)) return c;
    const hit = find(c, sel);
    if (hit) return hit;
  }
  return null;
}
function tagged(tag, children) {
  const node = el("", children);
  node.tag = tag;
  return node;
}

test("an answer with rendered markdown copies its kept source", () => {
  const bubble = el("bubble output markdown", [tagged("p", ["Hello ", tagged("em", ["there"])]), el("copy-btn")],
    { "data-copy-source": "Hello *there*\n\n- a" });
  assert.equal(bubbleCopyText(bubble), "Hello *there*\n\n- a");
});

test("a plain answer copies its text, without the timing line or the button", () => {
  const bubble = el("bubble output", ["PONG\n  two", el("turn-timing", ["turn 1 · 0.5s"]), el("copy-btn")]);
  assert.equal(bubbleCopyText(bubble), "PONG\n  two");
});

test("a prompt copies the text as typed: its kept source, else its message without label and badge", () => {
  const kept = el("bubble user", [el("user-message", ["quoted"])], { "data-copy-source": "> quoted\n\nnote" });
  assert.equal(bubbleCopyText(kept), "> quoted\n\nnote");
  const bare = el("bubble user", [el("origin-label", ["web"]), el("user-message", ["hi", el("thumbs", ["x.png"])]), el("state-badge", ["queued"])]);
  assert.equal(bubbleCopyText(bare), "hi");
});

test("an empty kept source is still the source", () => {
  assert.equal(bubbleCopyText(el("bubble output", ["shown"], { "data-copy-source": "" })), "");
});

test("codeText: the code of the block, without the renderer's last newline or the button", () => {
  const pre = tagged("pre", [tagged("code", [tagged("span", ["def "]), "x\n  1\nend\n"]), el("copy-btn")]);
  assert.equal(codeText(pre), "def x\n  1\nend");
  assert.equal(codeText(tagged("pre", ["no code tag\n\n"])), "no code tag\n");
});

test("visibleText skips the matching subtrees", () => {
  assert.equal(visibleText(el("", ["a", el("x", ["b"]), el("y", ["c"])]), ".x"), "ac");
});

test("copySource: a presented answer copies its display, else its content", () => {
  assert.equal(copySource({ role: "assistant", content: "see JIRA-1", display: "see [JIRA-1](u)" }), "see [JIRA-1](u)");
  assert.equal(copySource({ role: "assistant", content: "plain" }), "plain");
});

test("showsAnswer: the streamed bubble by its text, a rendered one by its kept source (content or display)", () => {
  const norm = (t) => String(t).replace(/\s+/g, " ").trim();
  const bubble = (text, attrs) => Object.assign(el("bubble output", [text], attrs), { textContent: text });
  const message = { content: "see **JIRA-1**", display: "see **[JIRA-1](u)**" };
  const streamed = bubble("see **JIRA-1**");
  const rendered = bubble("see JIRA-1", { "data-copy-source": "see **JIRA-1**" });
  const presented = bubble("see JIRA-1", { "data-copy-source": "see **[JIRA-1](u)**" });
  const other = bubble("other", { "data-copy-source": "other" });

  assert.equal(showsAnswer(streamed, message, norm), true);
  assert.equal(showsAnswer(rendered, message, norm), true);
  assert.equal(showsAnswer(presented, message, norm), true);
  assert.equal(showsAnswer(other, message, norm), false);
});

test("installCopy: a block's lines right after its <pre> go into its wrap, before the copy button; a wrap is never wrapped again", () => {
  const history = document.createElement("div");
  history.innerHTML = '<div class="bubble output"><pre><code>a</code></pre><div class="block-note"></div><div class="block-note fixed"></div><p>after</p></div>';
  document.body.appendChild(history);
  const had = globalThis.MutationObserver;
  globalThis.MutationObserver = had || class { observe() {} };
  try {
    installCopy(history);
    installCopy(history);
  } finally { globalThis.MutationObserver = had; }
  const wraps = history.querySelectorAll(".code-wrap");
  assert.equal(wraps.length, 1);
  assert.deepEqual([...wraps[0].children].map((el) => el.className), ["", "block-note", "block-note fixed", "copy-btn copy-code"]);
  assert.equal(wraps[0].nextElementSibling.tagName, "P");
  history.remove();
});

test("installCopy: code blocks get a copy button in answers and delegate reports, not in a typed prompt", () => {
  const history = document.createElement("div");
  history.innerHTML = '<div class="bubble output"><pre><code>a</code></pre></div>'
    + '<div class="bubble user" data-source="delegate_report"><div class="user-message"><pre><code>b</code></pre></div></div>'
    + '<div class="bubble user"><div class="user-message"><pre><code>c</code></pre></div></div>';
  document.body.appendChild(history);
  const had = globalThis.MutationObserver;
  globalThis.MutationObserver = had || class { observe() {} };
  try { installCopy(history); } finally { globalThis.MutationObserver = had; }
  const [answer, report, prompt] = history.querySelectorAll(".bubble");
  assert.ok(answer.querySelector(".code-wrap > .copy-code"));
  assert.ok(report.querySelector(".code-wrap > .copy-code"));
  assert.ok(prompt.querySelector(".copy-code") === null);
  history.remove();
});

test("an edited bubble copies its original in Everything and what the Model's view shows in it (its form)", () => {
  const bubble = document.createElement("div");
  bubble.className = "bubble output markdown llm-edited";
  bubble.setAttribute("data-copy-source", "Use sk-1");
  bubble.innerHTML = '<p>Use sk-1</p><div class="llm-form"><span class="llm-by">(edited by redact: masked)</span>\nUse [r]</div>';
  document.body.appendChild(bubble);
  try {
    assert.equal(bubbleCopyText(bubble), "Use sk-1");
    document.body.classList.add("llm-model");
    assert.equal(bubbleCopyText(bubble), "(edited by redact: masked)\nUse [r]");
    bubble.removeAttribute("data-copy-source");
    document.body.classList.remove("llm-model");
    assert.equal(bubbleCopyText(bubble), "Use sk-1", "no source: its text without the hidden form");
  } finally {
    document.body.classList.remove("llm-model");
    bubble.remove();
  }
});
