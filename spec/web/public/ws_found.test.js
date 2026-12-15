import "./dom_shim.js";
import test from "node:test";
import assert from "node:assert/strict";
import { render } from "../../../lib/samagotchi/web/public/vendor/lit-html.js";
import { foundTemplate } from "../../../lib/samagotchi/web/public/ws_found.js";

test("foundTemplate: current finding links to its tool row", () => {
  const host = document.createElement("div");
  host.innerHTML = '<details class="turn-work" data-turn="2"><div class="activity-row" data-tool-id="tool-7" data-at="1.0"></div></details>';
  const markHost = document.createElement("div");
  host.append(markHost);
  document.body.append(host);
  render(foundTemplate({ tool: "search", tool_id: "tool-7", step: 1 }, document), markHost);
  const mark = markHost.querySelector(".ws-found");
  assert.equal(mark.textContent.replace(/\s+/g, " ").trim(), "found by search · t3·s2");
  const tag = mark.querySelector("[data-ws=jump]");
  assert.equal(tag.dataset.at, "2.1.0");
  assert.equal(tag.className, "ws-step p");
  assert.equal(mark.querySelector(".ws-found-tag"), null);
  assert.equal(mark.querySelector(".ws-found-tool"), null);
});

test("foundTemplate: old finding keeps its saved step when the row is gone", () => {
  const host = document.createElement("div");
  render(foundTemplate({ tool: "search", tool_id: "old", step: 4 }, document), host);
  assert.equal(host.textContent.replace(/\s+/g, " ").trim(), "found by search · step 4");
  assert.equal(host.querySelector("[data-ws=jump]"), null);
  const tag = host.querySelector(".ws-step");
  assert.equal(tag.tagName, "SPAN");
  assert.equal(tag.title, "the search's row is not in the page");
  assert.equal(tag.className, "ws-step");
});
