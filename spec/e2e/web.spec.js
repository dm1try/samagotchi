// Happy paths of the web UI against a scripted fake model (support/scripts).
// Assertions are on page state only; every wait is on the DOM, no sleeps.
import crypto from "node:crypto";
import fs from "node:fs";
import net from "node:net";
import path from "node:path";
import { test, expect } from "./support/fixtures.js";
import { PROMPT_LINE_PX } from "../../lib/samagotchi/web/public/composer_size.js";
import { barItemOnRow, clickBarItem, expectNoHorizontalOverflow } from "./support/layout.js";
import { expectSameAfterReload } from "./support/history_shape.js";
import { APPROVAL_COMMAND, EDIT_ASK_FILE, chiCli, seedDelegate, seedFamily, seedSession, useModelNote } from "./support/env.js";
import { startCutProxy } from "./support/cut_proxy.js";
import { momentAt, pageNow, shiftSum, snaps, stageMarks, startSnaps, watchShifts, watchStage } from "./support/shifts.js";

// The stage: a running turn's rows are in #turnStage until the hand-off
// moves them into #history. H is where a live row can be; HC the
// containers a card sits directly in.
const H = ":is(#history, #turnStage)";
// The live timing line: "turn N · …" in the stage's status row (which
// already says the turn runs).
const LIVE_LINE = (n) => new RegExp(`^turn ${n} · `);
const HC = ":is(#history, #turnStage .ts-extras, #turnStage .ts-tail, #turnStage .ts-queued)";

// For a script whose model calls by name a tool the default toolkit (lean)
// doesn't declare (delegate, objectives, plugin_reload): configExtra's YAML.
const FULL_TOOLKIT = "toolkit:\n  default: full\n";

// Types into the composer and sends (Start on the start page, Send in a session).
async function send(page, prompt) {
  await page.locator("#prompt").fill(prompt);
  await page.locator("#actionBtn").click();
  // Contains, not equals: a fast failure adds its "failed" badge to the
  // bubble's text before this check runs.
  await expect(page.locator(`${H} .bubble.user`).last()).toContainText(prompt);
}

// The turn is over: its timing line is final, Cancel is gone, Send is enabled.
// Handed off into the history too (the pointer leaves the stage first: a
// click in it holds the hand-off, as it would a reader).
async function turnEnded(page, turns, { timeout } = {}) {
  await page.mouse.move(0, 0);
  await expect(page.locator("#history .turn-timing:not(.live)")).toHaveCount(turns, timeout ? { timeout } : {});
  await expect(page.locator("#turnStage .ts-cancel")).toBeHidden();
  await expect(page.locator("#actionBtn")).toHaveText("Send");
  await expect(page.locator("#actionBtn")).toBeEnabled();
  await expect(page.locator("#prompt")).toBeEditable();
}

const answer = (page) => page.locator(`${H} .bubble.output`).last();

// The turns are over and drawn in #history: +turns+ ended (turnEnded), and
// the last answer, if the turn has one, has its copy button (an observer
// adds it after the answer renders). For expectSameAfterReload.
const ended = (turns, { answered = true, timeout } = {}) => async (page) => {
  await turnEnded(page, turns, { timeout });
  if (answered) await expect(answer(page).locator(":scope > .copy-btn")).toHaveCount(1);
};

test("a prompt from the start page streams an answer and the turn ends", async ({ page, script }) => {
  script("plain");
  await expect(page.locator("#actionBtn")).toHaveText("Start");
  // Records each text a live (.streaming) element shows the answer with,
  // however fast the turn runs: streamed means more than one.
  await page.evaluate(() => {
    window.streamed = new Set();
    new MutationObserver(() => {
      for (const el of document.querySelectorAll(":is(#history, #turnStage) .streaming")) {
        if (el.textContent.includes("PONG")) window.streamed.add(el.textContent);
      }
    }).observe(document.querySelector("#center"), { subtree: true, childList: true, characterData: true, attributes: true });
  });
  await send(page, "Say pong");
  await expect(page).toHaveURL(/#\/s\/[0-9a-f-]+$/);
  await expect(answer(page)).toHaveText("PONG from the fake model. It streams word by word. Then the turn ends.");
  await turnEnded(page, 1);
  await expect(answer(page)).toBeVisible();
  // It streamed, then ended as rendered markdown.
  expect(await page.evaluate(() => window.streamed.size)).toBeGreaterThan(1);
  await expect(answer(page)).toHaveClass(/markdown/);
  await expect(answer(page)).not.toHaveClass(/streaming/);
  // Revise (revise_stack.js): the answer's Revise arms the composer's chip;
  // the next message rewrites it, and once that turn completed (the server's
  // stamp) the first version folds to a stub and the new answer has the
  // version chip, live and after a reload.
  await answer(page).hover();
  await page.locator("#history .revise-btn").click();
  await expect(page.locator("#reviseChip .revise-chip")).toContainText("Revising: PONG from the fake model.");
  await send(page, "Shorter");
  await expect(page.locator("#reviseChip")).toBeHidden();
  await turnEnded(page, 2);
  const stacked = async () => {
    const stub = page.locator("#history .stack-stub");
    await expect(stub).toHaveCount(1);
    await expect(stub).toContainText(/^v1 · “PONG from the fake model\. .*” · 1 line — superseded by v2/);
    await expect(page.locator("#history .bubble.output:visible")).toHaveCount(1);
    await expect(page.locator("#history .bubble.user:visible")).toHaveText(["Shorter"]);
    await expect(page.locator("#history .stack-versions > summary")).toHaveText("v2 · 1 earlier");
  };
  await stacked();
  await page.reload();
  await turnEnded(page, 2);
  await stacked();
  // The ‹ › switcher (revise_switch.js): v1's answer read in the top's
  // place (the keyboard's Enter), its copy dashed; › back to the latest.
  const switcher = page.locator("#history .stack-switch");
  await expect(switcher.locator(".stack-switch-sr")).toHaveText("version 2 of 2");
  await switcher.getByRole("button", { name: "Previous version" }).focus();
  await page.keyboard.press("Enter");
  await expect(switcher.locator(".stack-switch-sr")).toHaveText("version 1 of 2");
  await expect(page.locator("#history .bubble.output:visible")).toHaveCount(1);
  await expect(page.locator("#history .bubble.output.stack-view")).toBeVisible();
  await expect(page.locator("#history .bubble.output.stack-view")).toHaveAttribute("data-copy-source", /^PONG from the fake model\./);
  await switcher.getByRole("button", { name: "Next version" }).click();
  await expect(page.locator("#history .stack-view")).toHaveCount(0);
  await expect(switcher.locator(".stack-switch-sr")).toHaveText("version 2 of 2");
  // On a phone only the stub's opening clips: "superseded by vN" stays whole.
  await page.setViewportSize({ width: 390, height: 800 });
  const by = page.locator("#history .stack-stub-by");
  await expect(by).toHaveText(" — superseded by v2");
  const inside = await by.evaluate((el) => {
    const span = el.getBoundingClientRect();
    return span.width > 0 && span.right <= el.parentElement.getBoundingClientRect().right + 0.5;
  });
  expect(inside).toBe(true);
  await page.setViewportSize({ width: 1100, height: 800 });
  // Unfolded from its stub: the first version is back in place.
  await page.locator("#history .stack-stub").click();
  await expect(page.locator("#history .bubble.output:visible")).toHaveCount(2);
  // An anchor's fragment keeps the session; the start page's own hash leaves it.
  await page.evaluate(() => { location.hash = "#some-heading"; });
  await expect(page.locator("#history .bubble.output:visible")).toHaveCount(2);
  await page.evaluate(() => { location.hash = "#/"; });
  await expect(page.locator("#history .bubble")).toHaveCount(0);
  await expect(page).not.toHaveURL(/#\/s\//);
});

test("a multi-step turn shows its steps, tool rows and the markdown answer", async ({ page, script }) => {
  script("turn");
  await send(page, "Check the shell and the README");
  await turnEnded(page, 1);
  const work = page.locator("#history .turn-work.done");
  await expect(work.locator("> summary .turn-steps")).toHaveText("3 steps · 2 tool calls");
  const rows = work.locator(".activity-row");
  await expect(rows).toHaveCount(2);
  await expect(rows.nth(0).locator(".activity-tool")).toHaveText("execute");
  // The model's description is the row's title; the command is its hover.
  await expect(rows.nth(0).locator(".activity-params")).toHaveText("See that the shell answers");
  await expect(rows.nth(0).locator(".activity-params")).toHaveAttribute("title", "true");
  await expect(rows.nth(0).locator(".activity-status")).toHaveAttribute("aria-label", "done");
  await expect(rows.nth(1).locator(".activity-tool")).toHaveText("read");
  await expect(rows.nth(1).locator(".activity-output")).toContainText("# e2e project");
  await expect(answer(page).locator("li")).toHaveText(["the shell answers (true exited 0)", "README.md is readable"]);
  await expect(answer(page).locator("strong")).toHaveText("good");
  await expect(answer(page)).toBeVisible();
});

test("a reload after the turn shows the same turn and answer", async ({ page, script }) => {
  script("turn");
  await send(page, "Check the shell and the README");
  await ended(1)(page);
  const before = await answer(page).innerHTML();
  await test.step("the turn reads the same after a reload", async () => {
    const { live } = await expectSameAfterReload(page, ended(1));
    expect(live.filter((item) => item.kind === "row").map((item) => item.text.split(" · ").slice(0, 2)))
      .toEqual([["execute", "See that the shell answers"], ["read", "README.md"]]);
  });
  expect(await answer(page).innerHTML()).toBe(before);
  // Nothing streams after the turn: the meter and the card read the saved
  // context (its rules: ctx.test.js).
  await expect(page.locator("#infoBar .meta")).toContainText(/ctx ~?\d+%/);
  await expect(page.locator("#topStrip .card .ctx").first()).toHaveText(/^\d+%$/);
});

// The first generation has thinking only: the loop asks again in the same
// turn, the empty step says so, and a reload draws the turn as live did
// (its drawing): the asking-again row in the step that retried.
test("an empty answer is asked again in the same turn, and a reload shows one turn with its retry row", async ({ page, script }) => {
  script("empty_retry");
  await send(page, "Say pong");
  await expect(answer(page)).toHaveText("PONG after the retry.");
  await turnEnded(page, 1);
  await expect(page.locator("#history .turn-work .hook-notice")).toHaveText("↻ empty answer, asking again (1/1)");
  await expect(page.locator("#history .bubble.output")).toHaveCount(1);
  await test.step("the turn reads the same after a reload, the retry row in its step", async () => {
    await expectSameAfterReload(page, ended(1));
  });
  await expect(page.locator("#history .turn-work .hook-notice")).toHaveText("↻ empty answer, asking again (1/1)");
  await expect(page.locator("#history .bubble.user")).toHaveCount(1);
  await expect(answer(page)).toHaveText("PONG after the retry.");
  await expect(page.locator("#history .bubble.output")).toHaveCount(1);
  await expect(page.locator("#history .hook-notice")).toHaveText(["↻ empty answer, asking again (1/1)"]);
});

// The retry is empty too: the turn ends with no answer. The stage's status
// row reads "no answer", not "answered" (held there by the pointer), then
// one muted notice where the answer goes (no answer bubble), live and after
// a reload, which keeps both empty steps and the retry row in them.
test("a turn with no answer ends in the stage as no answer, then one notice, live and after a reload, with its steps", async ({ page, script }) => {
  script("empty_answer");
  await send(page, "Say pong");
  await page.locator("#turnStage").hover();
  await expect(page.locator("#turnStage")).toHaveAttribute("data-phase", "no answer");
  await expect(page.locator("#turnStage .ts-phase")).toHaveText("no answer");
  await turnEnded(page, 1);
  const notice = page.locator("#history .empty-answer");
  await expect(notice).toHaveText("no answer: the model returned nothing (after 1 retry)");
  await expect(page.locator("#history .bubble.output")).toHaveCount(0);
  await test.step("the turn reads the same after a reload", async () => {
    await expectSameAfterReload(page, ended(1, { answered: false }));
  });
  await expect(notice).toHaveText("no answer: the model returned nothing (after 1 retry)");
  await expect(page.locator("#history .bubble.output")).toHaveCount(0);
  await expect(page.locator("#history .turn-work > summary")).toHaveText("2 steps");
  await expect(page.locator("#history .turn-work .hook-notice")).toHaveText("↻ empty answer, asking again (1/1)");
  // Where the answer goes: after the steps, before the timing line.
  await expect(page.locator("#history .turn-work + .empty-answer + .turn-timing")).toHaveCount(1);
});

// A turn's own rows come back where they were, on a mid-turn join and after
// the turn: the empty answer's retry row, the answered question card, and
// a line sent while the turn ran (the steered bubble, not a turn of its own).
test("a reload mid-turn and after it keeps the retry row, the answered card and the steered line in the turn", async ({ page, script, browser, chi }) => {
  test.setTimeout(60_000);
  script("reload_rows");
  await send(page, "Read a file of my choice");
  const card = page.locator(`${H} .bubble.question`);
  await expect(card).toHaveCount(1);
  await card.locator(".question-option input").first().check();
  await card.locator(".question-submit").click();
  await expect(page.locator(`${H} .bubble.question.answered`)).toHaveCount(1);
  // Sent while the read holds: merged into this turn after it.
  await page.locator("#prompt").fill("mind the typos");
  await page.locator("#actionBtn").click();
  await expect(page.locator(`${H} .bubble.user.steered`)).toHaveCount(1);
  await expect(page.locator(`${H} .activity-row`).filter({ hasText: "README.md" }).last().locator(".activity-status.ok")).toHaveCount(1);

  const rows = async (where) => ({
    retry: await page.locator(`${where} .hook-notice`).allTextContents(),
    card: await page.locator(`${where} .bubble.question.answered summary`).allTextContents(),
    steered: await page.locator(`${where} .bubble.user.steered .user-message`).allTextContents(),
    prompts: await page.locator(`${where} .bubble.user:not(.steered)`).count(),
  });
  const expected = {
    retry: ["↻ empty answer, asking again (1/1)"],
    card: ["Which file should I read? → README.md"],
    steered: ["mind the typos"],
    prompts: 1,
  };
  // The last step holds: join the running turn.
  await page.reload();
  await expect(page.locator(`${H} .bubble.question.answered`)).toHaveCount(1);
  expect(await rows(H)).toEqual(expected);
  await expect(page.locator("#turnStage .ts-cancel")).toBeVisible();
  await turnEnded(page, 1);
  expect(await rows("#history")).toEqual(expected);
  await test.step("the turn joined mid-way reads the same after a reload", async () => {
    await expectSameAfterReload(page, ended(1));
  });
  expect(await rows("#history")).toEqual(expected);
  // In the turn's order: the steered line and the card after its steps,
  // before its answer and its one timing line (the answer's Revise row aside).
  const order = await page.locator("#history > :not(.revise-row)").evaluateAll((els) => els.map((e) =>
    e.matches(".bubble.user.steered") ? "steered" : e.matches(".bubble.user") ? "user" : e.matches(".turn-work") ? "block"
      : e.matches(".bubble.question") ? "card" : e.matches(".bubble.output") ? "answer" : e.matches(".turn-timing") ? "timing" : e.className));
  expect(order).toEqual(["user", "block", "card", "steered", "answer", "timing"]);

  // A line sent while a text-only step streams: that step's whole reply stays
  // reachable under the block's summary, live, after a reload and at 390 px.
  // The variants (a tool step after it, the control): turn_block_chrome.test.js.
  const opensToReply = async (on) => {
    const block = on.locator("#history > .turn-work").last();
    await expect(block.locator("> summary")).toHaveText("1 step");
    await expect(block).toHaveJSProperty("open", false);
    await block.locator("> summary").click();
    // Their motion's end: a click during it is dropped (details_motion.js).
    await expect(block).toHaveJSProperty("open", true);
    await block.evaluate((el) => Promise.all(el.getAnimations().map((anim) => anim.finished)));
    const step = block.locator("> .gen");
    await expect(step.locator("> summary")).toContainText("First reply that the steer interrupted.");
    await step.locator("> summary").click();
    await expect(step).toHaveJSProperty("open", true);
    await step.evaluate((el) => Promise.all(el.getAnimations().map((anim) => anim.finished)));
    await expect(step.locator("> .gen-text")).toContainText("A second paragraph of the first reply");
    await expect(step.locator("> .gen-text")).toBeVisible();
    expect((await step.locator("> .gen-text").boundingBox()).height).toBeGreaterThan(20);
    // The steered line and the answer stay after the block.
    await expect(on.locator("#history > .turn-work + .bubble.user.steered + .bubble.output").last()).toContainText("Second reply");
  };
  await test.step("a line sent during a text-only step", async () => {
    // The step's stream stays open until the line is in: once it has ended
    // the line is a turn of its own, with no block.
    const streamEnd = path.join(chi.dirs.fake, "steer_text_go");
    fs.rmSync(streamEnd, { force: true });
    script("steer_text");
    await send(page, "Say something long");
    await expect(page.locator(H).getByText("First reply that the steer").first()).toBeVisible();
    const posted = page.waitForResponse((res) => res.url().endsWith("/turn") && res.request().postData()?.includes("ANSWER-NOW"));
    await send(page, "ANSWER-NOW");
    expect((await posted).status()).toBe(202);
    fs.writeFileSync(streamEnd, "");
    await expect(page.locator(`${H} .bubble.user.steered`).filter({ hasText: "ANSWER-NOW" })).toHaveCount(1);
    await turnEnded(page, 2);
    await opensToReply(page);
    await page.reload();
    await turnEnded(page, 2);
    await opensToReply(page);
    const phone = await browser.newContext({ viewport: { width: 390, height: 844 } });
    try {
      const small = await phone.newPage();
      await small.goto(page.url());
      await expect(small.locator("#history .bubble.output").last()).toContainText("Second reply");
      await opensToReply(small);
      await expectNoHorizontalOverflow(small);
    } finally {
      await phone.close();
    }
  });
});

// LLM context edits (llm_context.strategy stale, apply next_request): the
// second read of a file stubs the first from the next request, a ✂ row of
// the step that read it again, live and after a reload. The stubbed read's
// row has no mark (messages-edit P4b: Everything shows the conversation as
// it happened); chi's own stub alone gives the bar a bare ✂ chip.
test("a stale read's stub shows as a ✂ row live and after a reload; the stubbed read's row has no mark, the bar a bare ✂", async ({ page, script, configExtra, projectFile }) => {
  projectFile("e2e-notes.txt",
    Array.from({ length: 40 }, (_, i) => `${i + 1}: a note line long enough to be worth a stub`).join("\n") + "\n");
  configExtra("llm_context:\n  strategy: [stale]\n  apply: next_request\n");
  script("llm_context");
  await send(page, "Read the notes twice");
  const LINE = /^✂ stubbed 1 stale read · frees ~\d+ tokens$/;
  // The answer holds: the row is in, before it.
  const live = page.locator(`${H} .hook-notice.llm-context`);
  await expect(live).toHaveCount(1);
  await expect(live).toHaveText(LINE);
  await expect(live).toHaveAttribute("title", /^Stubbed as stale:\n {2}t1 read e2e-notes\.txt — e2e-notes\.txt: superseded by a later read\n/);
  await turnEnded(page, 1);

  await page.reload();
  await turnEnded(page, 1);
  const work = page.locator("#history .turn-work.done");
  await expect(work.locator(".gen").nth(1).locator(".activity-body > .hook-notice.llm-context")).toHaveText(LINE);
  await expect(page.locator("#history .hook-notice.llm-context")).toHaveCount(1);
  const rows = work.locator(".activity-row");
  await expect(rows).toHaveCount(2);
  await expect(work.locator(".activity-edit")).toHaveCount(0);
  await expect(rows.nth(0).locator(".llm-row-text")).toBeHidden();
  await expect(page.locator("#infoText .edits-chip")).toHaveText("✂");
});

// The two views (messages-edit P4b): the agent forgets two steps and an old
// answer of an earlier turn (forget_outputs, applied at the turn's end: the
// first step keeps its call and the note, the second is left out). With no
// reload, Everything shows no mark; the Model's view (the chip's panel) shows
// the step's note, not the left-out step, and the answer's stub, the line
// pinned above the history; Restore in the list brings them back. With the
// Model's view on, a later turn's forget shows at its end with no click.
test("the Model's view shows a forgotten step's note and an old answer's stub with no reload; Everything shows no mark; Restore brings both back", async ({ page, chi, configExtra }) => {
  test.setTimeout(60_000);
  configExtra("llm_context:\n  strategy: [forget]\n  protect_steps: 0\n");
  const scriptFile = path.join(chi.dirs.fake, "script.json");
  const write = (iterations) => fs.writeFileSync(scriptFile, JSON.stringify({ delay: 0.02, iterations }));
  // An answer's ref (LLMContextRefs.entry_ref): its place and 4 hex of its role and text, from the session file.
  const refOf = (prefix) => {
    const id = page.url().match(/#\/s\/([0-9a-f-]+)$/)[1];
    const dir = path.join(chi.dirs.state, "samagotchi", "sessions");
    const meta = JSON.parse(fs.readFileSync(path.join(dir, `${id}.json`), "utf8"));
    const entries = meta.messages_log
      ? fs.readFileSync(path.join(dir, id, meta.messages_log.file), "utf8").split("\n").filter(Boolean).map((l) => JSON.parse(l)).filter((e) => e && e.role)
      : meta.messages;
    const at = entries.findIndex((e) => e.role === "model" && String(e.content).startsWith(prefix));
    const head = entries[0]?.role === "system" && !entries[0]?.kind;
    return `#${head ? at : at + 1}:${crypto.createHash("sha256").update(`model\n${entries[at].content}`).digest("hex").slice(0, 4)}`;
  };
  const openWork = async (work) => {
    await work.locator(":scope > summary").click();
    for (const gen of await work.locator("details.gen > summary").all()) if (await gen.isVisible()) await gen.click();
  };
  write([{ tools: [{ name: "execute", arguments: { command: "echo E2E_SURVEY_OUT" } }] },
         { tools: [{ name: "execute", arguments: { command: "echo E2E_SECOND_OUT" } }] },
         { text: "E2E_OLD_ANSWER the first survey." }]);
  await send(page, "Survey the folder");
  await turnEnded(page, 1);
  // A newer answer (the agent's last answer stays: LLMContextForget).
  write([{ text: "E2E_NEWER_ANSWER the plan." }]);
  await send(page, "Plan it");
  await turnEnded(page, 2);
  write([{ tools: [{ name: "forget_outputs", arguments: { steps: ["step:t1", "step:t2"], ids: [refOf("E2E_OLD_ANSWER")], note: "E2E_NOTE dead end: the survey" } }] },
         { text: "Cleaned up." }]);
  await send(page, "Clean up");
  await turnEnded(page, 3);

  // Everything: no mark, the old answer as it was, the forgotten steps' rows
  // (their turn's work opened) as they ran; the chip counts the edit.
  const chip = page.locator("#infoText .edits-chip");
  await expect(chip).toHaveText("✂ 1");
  const old = page.locator("#history .bubble.output").first();
  await expect(old).toContainText("E2E_OLD_ANSWER");
  const work = page.locator("#history .turn-work").first();
  await openWork(work);
  await expect(work.locator(".activity-row:visible")).toHaveCount(2);
  await expect(page.locator("#history .llm-form:visible")).toHaveCount(0);
  await expect(page.locator("#llmViewLine")).toBeHidden();

  // The Model's view from the chip's panel: the first step's note, the second
  // step gone, the answer's stub, the pinned line.
  await chip.click();
  const panel = page.locator("#editsPopover");
  await expect(panel.locator(".edits-sum")).toContainText("1 edit in force");
  await panel.getByRole("button", { name: "Model's view" }).click();
  await expect(page.locator("#llmViewLine")).toHaveText(/Model's view · all 1 edit/);
  // The switch read the session again (a ✂ event since the rows were drawn): the turn's work is drawn folded.
  await page.keyboard.press("Escape");
  await openWork(work);
  await expect(work.locator(".activity-row:visible")).toHaveCount(1);
  await expect(work.locator(".llm-row-text:visible")).toContainText("E2E_NOTE");
  await expect(page.locator("#history .bubble.llm-edited.llm-stub .llm-form")).toBeVisible();
  await expect(page.locator("#history .bubble.llm-edited.llm-stub > :not(.llm-form, .copy-btn)").first()).toBeHidden();

  // Restore in the list (the pinned line's List): they come back, the chip goes.
  await page.locator("#llmViewLine").getByRole("button", { name: "List" }).click();
  await panel.locator(".ed").first().click();
  await expect(panel.locator(".ed-cost")).toContainText("Restore sends");
  await panel.getByRole("button", { name: "Restore" }).click();
  await expect(chip).toHaveCount(0);
  await expect(page.locator("#history .llm-form")).toHaveCount(0);
  await expect(page.locator("#history .bubble.output").first()).toContainText("E2E_OLD_ANSWER");
  await expect(page.locator("#history .bubble.output").first()).toBeVisible();
  await page.keyboard.press("Escape");

  // The Model's view stays on: a turn that forgets an answer shows its stub at its end, no click.
  write([{ tools: [{ name: "forget_outputs", arguments: { ids: [refOf("E2E_NEWER_ANSWER")], note: "E2E_NOTE2 the plan is done" } }] },
         { text: "Done." }]);
  await send(page, "Forget the plan");
  await turnEnded(page, 4);
  await expect(page.locator("#history .bubble.llm-edited.llm-stub .llm-form")).toContainText("E2E_NOTE2");
  await expect(chip).toHaveText("✂ 1");
});

// messages-edit P4c (mock-up sections 3 and 4): selecting text in an answer
// drawn live (its ref from the turn's tail read, no reload) offers "Don't
// send to the model…"; its question counts on the worker ("counting…" first),
// "Don't send" runs `/edits drop REF "NOTE"`; the next request sends the note's
// stub, not the answer; the list shows the edit, and Show in the conversation
// walks to it ("after edit 1 of 1", the answer ringed); the pill on it now
// reads "Not sent: show the edit".
test("dropping an answer from the selection bar: the next request doesn't send it, the list shows the edit and walks to it", async ({ page, chi }) => {
  test.setTimeout(60_000);
  const scriptFile = path.join(chi.dirs.fake, "script.json");
  const write = (iterations) => fs.writeFileSync(scriptFile, JSON.stringify({ delay: 0.02, iterations }));
  write([{ text: "E2E_OLD_ANSWER the first plan." }]);
  await send(page, "Plan it");
  await turnEnded(page, 1);
  write([{ text: "E2E_NEWER_ANSWER the second plan." }]);
  await send(page, "Plan again");
  await turnEnded(page, 2);
  const old = page.locator("#history .bubble.output", { hasText: "E2E_OLD_ANSWER" });
  await expect(old).toHaveAttribute("data-ref", /^#\d+:[0-9a-f]{4}$/);
  const select = (bubble) => bubble.evaluate((el) => {
    const range = document.createRange();
    range.selectNodeContents(el.querySelector("p") || el);
    getSelection().removeAllRanges();
    getSelection().addRange(range);
  });
  await select(old);
  const pill = page.locator("#annotateBar .annotate-extra");
  await expect(pill).toHaveText("Don't send to the model…");
  await pill.click();
  const ask = page.locator("#editAsk");
  await expect(ask.locator("strong")).toHaveText("Don't send this answer to the model");
  await expect(ask.locator(".ea-cost")).toHaveText(/^Frees about \d+ tokens\. The next turn reads what comes after the first change again/);
  await ask.locator(".ea-why").fill("E2E_DROP_NOTE replaced by the second plan");
  await ask.getByRole("button", { name: "Don't send" }).click();
  await expect(page.locator("#history .bubble.command").last()).toContainText(/\/edits drop #\d+:[0-9a-f]{4} "E2E_DROP_NOTE replaced by the second plan"/);
  await expect(page.locator("#history .bubble.command").last()).toContainText("dropped 1 answer");
  await expect(page.locator("#infoText .edits-chip")).toHaveText("✂ 1");

  // The next request: the note's stub in the answer's place, not the answer.
  const log = path.join(chi.dirs.fake, "requests.log");
  const before = fs.readFileSync(log, "utf8").split("\n").filter(Boolean).length;
  write([{ text: "Done." }]);
  await send(page, "Go on");
  await turnEnded(page, 3);
  const chat = fs.readFileSync(log, "utf8").split("\n").filter(Boolean).slice(before).map((l) => JSON.parse(l))
    .filter((r) => r.p.endsWith("/chat/completions"));
  const body = chat.at(-1).body;
  expect(body).toContain("E2E_DROP_NOTE");
  expect(body).not.toContain("E2E_OLD_ANSWER");
  expect(body).toContain("E2E_NEWER_ANSWER");

  // The list shows it; Show in the conversation walks to it.
  await page.locator("#infoText .edits-chip").click();
  const panel = page.locator("#editsPopover");
  await panel.locator(".ed", { hasText: "E2E_DROP_NOTE" }).click();
  await panel.getByRole("button", { name: "Show in the conversation" }).click();
  await expect(page.locator("#llmViewLine")).toHaveText(/Model's view · after edit 1 of 1 · the user/);
  await expect(page.locator("#history .bubble.llm-sel")).toContainText("E2E_DROP_NOTE");
  await page.locator("#llmViewLine").getByRole("button", { name: "Everything" }).click();
  await expect(page.locator("#history .llm-sel")).toHaveCount(0);
  await select(page.locator("#history .bubble.output", { hasText: "E2E_OLD_ANSWER" }));
  await expect(pill).toHaveText("Not sent: show the edit");
});

// A price under hosts.<name>.models: the fake reports usage without
// usage.cost, so the info bar's ctx tooltip shows the estimate with "~".
test("a configured price estimates the cost the provider doesn't report: ~$ in the info bar's ctx tooltip", async ({ page, script, hostModels }) => {
  hostModels("fake-script:\n  price: {input: 1000, output: 2000}\n");
  script("plain");
  await send(page, "Say pong");
  await turnEnded(page, 1);
  await expect(page.locator("#infoBar .meta .ctx")).toHaveAttribute("title", /\ncost: ~\$\d+\.\d{2} \(estimated\)\n/);
});

test("a session whose prompt carried a model note names it in the info bar", async ({ page, script, chi }) => {
  script("plain");
  useModelNote(chi, "e2e", "Keep answers short.");
  try {
    await send(page, "Say pong");
    await turnEnded(page, 1);
    // The turn-end re-read brings them (the first turn's build recorded them).
    const chip = page.locator("#infoBar .meta .notes-chip");
    await expect(chip).toHaveText("notes: e2e");
    await expect(chip).toHaveAttribute("title", "model notes in this session's prompt: model_notes_e2e (system, 19 chars)");
    // And a reload: the live worker's snapshot.
    await page.reload();
    await turnEnded(page, 1);
    await expect(chip).toHaveText("notes: e2e");
  } finally {
    useModelNote(chi, "e2e", null);
  }
});

// The history's order as the openings and a card read it: each prompt (or
// reason line) by its text, the card as "card". A reload must draw it as live.
async function openingsAndCard(page) {
  return page.locator("#history > :is(.bubble.user:not(.steered):not(.failed), .bubble.note.turn-start, .plugin-card)")
    .evaluateAll((els, title) => els.filter((el) => !el.matches(".plugin-card") || el.textContent.includes(title))
      .map((el) => (el.matches(".plugin-card") ? "card" : el.querySelector(".user-message")?.textContent.trim().split("\n")[0] ?? el.textContent.trim())), STAMP_CARD);
}
const STAMP_CARD = "Proposal dismissed";

// A card a command shows between turns (an objectives proposal's fold).
async function showIdleCard(page) {
  await page.locator("#prompt").fill("/objectives --card e2e-stamp dismiss");
  await page.locator("#actionBtn").click();
  await expect(page.locator("#history > .plugin-card", { hasText: STAMP_CARD })).toHaveCount(1);
}

// A card whose action opens an address (ctx.sign_in's, from the sign-in-echo
// fixture bundle): a link to a new tab, never a command button, with the
// host it leads to named under it; the card asks nothing.
test("a sign-in card's button is a link to its address in a new tab", async ({ page, script }) => {
  // A turn first: the page learns the bundle's commands from its worker.
  script("plain");
  await send(page, "Say pong");
  await turnEnded(page, 1);
  await page.locator("#prompt").fill("/echo-login");
  await page.locator("#actionBtn").click();
  const card = page.locator("#history > .plugin-card", { hasText: "Sign in to Echo" });
  await expect(card).toHaveCount(1);
  const link = card.locator("a.card-link");
  await expect(link).toHaveText("Open sign-in page");
  await expect(link).toHaveAttribute("href", /^http:\/\/127\.0\.0\.1:9100\/authorize\?redirect_uri=http%3A%2F%2F127\.0\.0\.1%3A\d+%2Fcallback&state=[0-9a-f]{32}$/);
  await expect(link).toHaveAttribute("target", "_blank");
  await expect(link).toHaveAttribute("rel", "noopener noreferrer");
  await expect(card.locator(".card-opens")).toHaveText("opens 127.0.0.1:9100");
  await expect(card.locator(".card-action")).toHaveCount(0);
  await expect(card.locator(".card-body")).toContainText("/callback <address>");
});

test("cancel mid-turn shows the canceled turn (its timing line too), and the next send works", async ({ page, script }) => {
  script("hold");
  await send(page, "Take your time");
  await expect(page.locator("#turnStage .ts-cancel")).toBeVisible();
  await page.locator("#turnStage .ts-cancel").click();
  await expect(page.locator(`${H} .bubble.cancel`)).toContainText("canceled");
  await expect(page.locator("#turnStage .ts-cancel")).toBeHidden();
  // The timing line says so live, as a reload has it.
  await expect(page.locator(`${H} .turn-timing`).first()).toHaveText(/^turn 1 · .+ · canceled$/);

  script("plain");
  await send(page, "Say pong");
  await expect(answer(page)).toHaveText("PONG from the fake model. It streams word by word. Then the turn ends.");
  await turnEnded(page, 2);

  // Canceled again, a card, then !rollback takes that turn back: the card
  // stays after the turn before it (CardStore's rule), and a reload draws it
  // where it was live, by its stamp (card_stamps.js).
  script("hold");
  await send(page, "Take your time again");
  await page.locator("#turnStage .ts-cancel").click();
  await expect(page.locator(`${H} .bubble.cancel`)).toHaveCount(2);
  await showIdleCard(page);
  await page.locator("#prompt").fill("!rollback");
  await page.locator("#actionBtn").click();
  await expect(page.locator("#history .bubble.user", { hasText: "Take your time again" })).toHaveCount(0);
  const rolledBack = ["Take your time", "Say pong", "card"];
  await expect.poll(() => openingsAndCard(page)).toEqual(rolledBack);
  await page.reload();
  await expect.poll(() => openingsAndCard(page)).toEqual(rolledBack);
  script("plain");
  await send(page, "Say pong once more");
  await expect(page.locator("#history .turn-timing:not(.live)")).toHaveCount(3);
  const after = ["Take your time", "Say pong", "card", "Say pong once more"];
  await expect.poll(() => openingsAndCard(page)).toEqual(after);
  await page.reload();
  await expect.poll(() => openingsAndCard(page)).toEqual(after);
});

// The cards' line 2 (now_line.js): the worker's now.json and the session
// file's question, through the hub, on the session's own card.
test("a session card says where it stands: the running step, then the answer's first sentence", async ({ page, script, chi }) => {
  script("now_line");
  fs.rmSync(path.join(chi.dirs.fake, "now_line_go"), { force: true });
  await send(page, "Read the README");
  const line = page.locator("#topStrip .card.active .recap");
  await expect(line).toHaveClass(/now-running/);
  await expect(line).toContainText(/^\u25b8 read .*README\.md · \d+s$/);
  fs.writeFileSync(path.join(chi.dirs.fake, "now_line_go"), "");
  await turnEnded(page, 1);
  await expect(line).toHaveText("\u2713 The README describes the project.");
  await expect(line).toHaveAttribute("title", "The README describes the project.");
});

test("a question card: the answer lets the turn go on", async ({ page, script }) => {
  script("question");
  await send(page, "Read a file of my choice");
  const card = page.locator(`${H} .bubble.question`);
  await expect(card.locator(".question-text")).toHaveText("Which file should I read?");
  // Its session card says it waits on the user (the hub's pending_question) until answered.
  await expect(page.locator("#topStrip .card.waiting .attn")).toHaveText("question");
  await card.locator(".question-option", { hasText: "README.md" }).click();
  await card.locator(".question-submit").click();
  await expect(card.locator(".question-result")).toContainText("README.md");
  await expect(page.locator("#topStrip .card.waiting")).toHaveCount(0, { timeout: 1000 });
  await expect(answer(page)).toHaveText("Read the file you picked. Done.");
  await turnEnded(page, 1);
  await expect(page.locator("#history .activity-tool")).toHaveText(["ask_user_question", "read"]);
  // The answered card keeps the reply that asked it, under its "Q → A" line, as plain text (no
  // "##", its heading set off by " · "); after a reload too.
  const said = page.locator("#history .bubble.question .question-said");
  await expect(said).toContainText("Two files · I can start from either file: README.md describes the project");
  await page.reload();
  await expect(page.locator("#history .bubble.question summary")).toContainText("Which file should I read? → README.md");
  await expect(said).toContainText("I can start from either file: README.md describes the project");
  // Opened, the whole reply is in the card's body (selectable), not in its summary.
  await page.locator("#history .bubble.question summary").click();
  await expect(said).toBeHidden();
  // With web.markdown on, rendered at that first open: its heading, its link in a new tab.
  const full = page.locator("#history .bubble.question .question-said-full");
  await expect(full.locator("h2")).toHaveText("Two files");
  await expect(full).toHaveText(
    "Two files I can start from either file: README.md describes the project and Gemfile lists its gems. JIRA-7 asks different questions (why).");
  await expect(full.locator('a[target="_blank"]')).toHaveAttribute("href", "https://example.com/files");
  // A plugin's ref on that reply (e2e-answer-refs, :question_asked): paired in the card's body and on the
  // step's text in the history (the reload's), its action in the ref's menu.
  await expect(full.locator('[data-ref-kind="issue"]')).toHaveText("JIRA-7");
  const stepRef = page.locator("#history .gen > .gen-text [data-ref-kind=\"issue\"]");
  await expect(stepRef).toHaveText("JIRA-7");
  // Its one action: a click opens it in a new tab.
  await page.evaluate(() => {
    window.__opened = [];
    window.open = (...args) => { window.__opened.push(args); return null; };
  });
  await full.locator('[data-ref-kind="issue"]').click();
  expect(await page.evaluate(() => window.__opened)).toEqual([["https://example.test/JIRA-7", "_blank", "noopener,noreferrer"]]);
});

// The step limit asks as a question (kind continue) between turns: its card,
// the session card's badge, a reload, and Continue running the turn on.
// Stop and its reason are unit specs (question_cards.test.js, worker_spec).
test("a turn at its step limit asks to continue: the card survives a reload, Continue finishes the turn", async ({ page, script, turnLimit }) => {
  script("step_limit");
  turnLimit(3);
  await send(page, "Do a long task");
  // Live as after a reload: the ended turn in the conversation at once, the
  // card right under it, no box; in view for a reader at the end.
  const card = page.locator("#history > .bubble.question.step-limit");
  await expect(card.locator(".question-text")).toContainText("The turn ran out of iterations (3 steps) before it answered. Continue it?");
  await expect(page.locator("#turnStage")).toBeHidden();
  await expect(card.locator("xpath=preceding-sibling::*[1]")).toHaveClass(/turn-timing/);
  await expect(page.locator("#history > .bubble.user")).toHaveCount(1);
  await page.waitForFunction(() => !document.querySelector("#history[data-following]"));
  const view = await page.locator("#history").boundingBox();
  const box = await card.locator(".question-text").boundingBox();
  expect(box.y).toBeGreaterThanOrEqual(view.y);
  expect(box.y + box.height).toBeLessThanOrEqual(view.y + view.height);
  await expect(card.locator(".question-choice")).toHaveText(["Continue", "Stop"]);
  await expect(card.locator(".question-dismiss")).toHaveCount(0);
  // The old continue card isn't drawn beside it.
  await expect(page.locator(".bubble.continue")).toHaveCount(0);
  await expect(page.locator("#topStrip .card.waiting .attn")).toHaveText("out of steps");

  await page.reload();
  await expect(card).toHaveCount(1);
  await expect(page.locator(".bubble.continue")).toHaveCount(0);

  await card.locator(".continue-yes").click();
  await expect(answer(page)).toHaveText("Finished after the continue: STEP-LIMIT-DONE");
  await expect(page.locator(`${H} .bubble.question.step-limit .question-result`)).toHaveText("Continued");
  await expect(page.locator("#topStrip .card.waiting")).toHaveCount(0);

  // At the limit again, Stop with a reason: the reason's line opens no turn
  // the worker ran, yet the page draws it as one. A card shown after it stays
  // below it and above the next turn, live and after a reload (its stamp is
  // the reason line's opening_id).
  await send(page, "Do another long task");
  const again = page.locator("#history > .bubble.question.step-limit:not(.answered)");
  await again.locator(".continue-reason").fill("too slow");
  await again.locator(".continue-no").click();
  const reason = page.locator("#history > .bubble.user", { hasText: "I chose not to continue the turn that ran out of steps because: too slow" });
  await expect(reason).toHaveCount(1);
  await showIdleCard(page);
  script("plain");
  await send(page, "Say pong");
  await expect(answer(page)).toHaveText("PONG from the fake model. It streams word by word. Then the turn ends.");
  const order = ["Do a long task", "Do another long task", "I chose not to continue the turn that ran out of steps because: too slow", "card", "Say pong"];
  await expect.poll(() => openingsAndCard(page)).toEqual(order);
  await page.reload();
  await expect.poll(() => openingsAndCard(page)).toEqual(order);
  await expect(reason).toHaveAttribute("data-opening-id", /^[0-9a-f-]{36}$/);
});

// A waiting card reads from its top: what asks and what it approves inside the
// stage's visible scroll area, no scrolling needed.
async function expectCardTopInView(page, card) {
  await page.waitForFunction(() => !document.querySelector("#turnStage .ts-scroll[data-following]") && document.querySelector("#turnStage").getAnimations().length === 0);
  const view = await page.locator("#turnStage .ts-scroll").boundingBox();
  for (const part of [card.locator("summary"), card.locator(".approval-what")]) {
    await expect(part).toBeVisible();
    const box = await part.boundingBox();
    expect(box.y).toBeGreaterThanOrEqual(view.y);
    expect(box.y + box.height).toBeLessThanOrEqual(view.y + view.height);
  }
}

test("an approval card: allowing it runs the tool", async ({ page, script }) => {
  script("approval");
  await watchShifts(page);
  await watchStage(page);
  await startSnaps(page);
  await send(page, "Run the command that needs approval");
  const card = page.locator(`${H} .bubble.question.approval`);
  await expect(card.locator(".approval-what")).toHaveText(APPROVAL_COMMAND);
  await expect(card.locator(".approval-why")).toContainText("e2e-ask");
  // The reply that asked for it is the lead-in bubble in the conversation;
  // the card docks alone in the stage and links back to it.
  await expect(page.locator("#history > .bubble.said.pending .said-text")).toHaveText("Running the command that needs approval.");
  await expect(page.locator("#turnStage .ts-extras > .bubble.question.approval .question-reason-link")).toHaveText("↑ its reason");
  await expect(page.locator("#history > .bubble.user")).toHaveCount(1);
  await expectCardTopInView(page, card);
  // The plain flip: the first words stream as the answer, then the tool
  // starts; the stage holds its height and nothing in it moves. (The
  // composer card settles into a new session's layout meanwhile.)
  const marks = await stageMarks(page);
  const shownAt = momentAt(marks, (m) => !m.hidden);
  // (A fast stream can start the tool in the first words' frame.)
  const plainAt = momentAt(marks, (m) => /\bplain\b/.test(m.cls)) ?? shownAt;
  const waitingAt = momentAt(marks, (m) => /\bwaiting\b/.test(m.cls));
  expect(plainAt).toBeLessThan(waitingAt);
  expect(await shiftSum(page, { from: plainAt, to: waitingAt, where: "stage", withInput: true })).toBeLessThan(0.01);
  // The card's arrival grows the stage once, with a short ease: read once
  // that window has passed and the growth is over, so the answer below
  // comes after it (a starved page can still be growing when the card
  // shows, and the growth would count as the answer's shift).
  await page.waitForFunction((until) => performance.now() >= until && document.querySelector("#turnStage").getAnimations().length === 0, waitingAt + 600);
  expect(await shiftSum(page, { from: waitingAt, to: waitingAt + 600, withInput: true })).toBeLessThan(0.15);
  expect(await snaps(page, { from: waitingAt, to: waitingAt + 600 })).toEqual([]);
  // Answered from the keyboard: the card took the focus from the empty
  // composer; pick the first option and press Enter.
  const first = card.locator(".question-option input").first();
  await expect(first).toBeFocused();
  await first.check();
  const answerAt = await pageNow(page);
  await first.press("Enter");
  await expect(card.locator(".question-result")).toContainText("Allow");
  await expect(answer(page)).toHaveText("The approved command ran.");
  // The answer: the card goes under its lead-in in the conversation; until
  // the next step the stage keeps its height and nothing in it shifts; that
  // step lets the height go, once.
  await expect(page.locator("#history > .bubble.said:not(.pending) + .bubble.question.approval.answered")).toHaveCount(1);
  const marks2 = await stageMarks(page);
  const nextStepAt = momentAt(marks2, (m) => !/\bheld-wait\b/.test(m.cls), answerAt);
  expect(await shiftSum(page, { from: answerAt, to: nextStepAt - 1, withInput: true })).toBeLessThan(0.01);
  expect(await snaps(page, { from: answerAt, to: nextStepAt - 1, keys: ["status", "chip", "composer"] })).toEqual([]);
  await turnEnded(page, 1);
  const row = page.locator("#history .activity-row").filter({ hasText: "execute" });
  await expect(row.locator(".activity-status")).toHaveAttribute("aria-label", "done");
  await expect(row.locator(".activity-output")).toContainText("E2E_APPROVED");
  const assertLeadInFirst = async () => {
    const layout = await page.locator("#history > .bubble.question.approval summary").evaluate((el) => {
      const said = el.querySelector(".question-said");
      const answer = el.querySelector(".question-summary-text");
      return {
        display: getComputedStyle(el).display,
        marker: getComputedStyle(el, "::before").content,
        children: [...el.children].map((child) => `.${child.className}`),
        saidRow: getComputedStyle(said).gridRow,
        answerRow: getComputedStyle(answer).gridRow,
        saidTop: said.getBoundingClientRect().top,
        answerTop: answer.getBoundingClientRect().top,
      };
    });
    expect(layout.display).toBe("grid");
    expect(layout.marker).toContain("▸");
    expect(layout.children).toEqual([".question-said", ".question-summary-text"]);
    expect(layout.saidRow).toBe("1");
    expect(layout.answerRow).toBe("2");
    expect(layout.answerTop).toBeGreaterThan(layout.saidTop);
  };
  await assertLeadInFirst();
  await page.reload();
  await expect(page.locator("#history > .bubble.question.approval.answered")).toHaveCount(1);
  await assertLeadInFirst();
});

// The approval relay: a delegate's approval opens on the parent's page as
// the parent's own card; allowing it there runs the child's command, and the
// parent's model gets the outcome line with the reply.
test("a delegate's approval is answered on the parent's page", async ({ page, script, configExtra }) => {
  configExtra(FULL_TOOLKIT);
  // A phone: the card is taller than the stage's view, and reads from its top
  // on arrival and when the page opens on it.
  await page.setViewportSize({ width: 390, height: 844 });
  script("delegate_relay");
  await send(page, "Delegate the command that needs approval");
  const card = page.locator(`${H} .bubble.question.approval`);
  await expect(card.locator(".approval-delegate")).toContainText("E2E_CHILD_TASK");
  await expect(card.locator(".approval-what")).toHaveText(APPROVAL_COMMAND);
  await expect(card.locator("summary")).toContainText("Approve delegate");
  await expectCardTopInView(page, card);
  await page.reload();
  await expect(card.locator(".approval-what")).toHaveText(APPROVAL_COMMAND);
  await expectCardTopInView(page, card);
  // The parent's line isn't its reason: the card docks alone, no lead-in.
  await expect(page.locator("#history > .bubble.said")).toHaveCount(0);
  await expect(page.locator("#history > .bubble.user")).toHaveCount(1);
  // Answered, it is a row at the conversation's end.
  await card.locator(".question-option").first().click();
  await card.locator(".question-submit").click();
  await expect(card.locator(".question-result")).toContainText("Allowed: Allow once");
  await expect(page.locator("#history > .bubble.question.approval.answered")).toHaveCount(1);
  await expect(answer(page)).toHaveText("The delegate is done.");
  await turnEnded(page, 1);
  const row = page.locator("#history .activity-row").filter({ hasText: "delegate" });
  await expect(row.locator(".activity-output")).toContainText(`approval relayed to your user: execute: ${APPROVAL_COMMAND} → allowed once`);
  await expect(row.locator(".activity-output")).toContainText("The child ran the approved command.");

  // The child's own page: the command ran there.
  await card.locator("summary").click();
  await card.locator(".approval-delegate a").click();
  await expect(page.locator("#history .bubble.user").first()).toContainText("E2E_CHILD_TASK");
  const childRow = page.locator("#history .activity-row").filter({ hasText: "execute" });
  await expect(childRow.locator(".activity-output")).toContainText("E2E_APPROVED");
});

test("an edit's approval card shows its diff; the row keeps the change after a reload", async ({ page, script }) => {
  script("edit");
  await send(page, "Make the font bigger");
  const card = page.locator(`${H} .bubble.question.approval`);
  await expect(card.locator(".approval-what")).toContainText(EDIT_ASK_FILE);
  await expect(card.locator(".approval-diff .diff-del")).toHaveText("-font_size 12");
  await expect(card.locator(".approval-diff .diff-add")).toHaveText("+font_size 14");
  await card.locator(".question-option").first().click();
  await card.locator(".question-submit").click();
  await expect(answer(page)).toHaveText("The font size is 14 now: e2e-settings.conf:1.");
  await turnEnded(page, 1);
  await test.step("the turn with its diff row reads the same after a reload", async () => {
    await expectSameAfterReload(page, ended(1));
  });
  const editRow = () => page.locator("#history .activity-row").filter({ has: page.locator(".activity-tool", { hasText: /^edit$/ }) });
  const check = async () => {
    const diff = editRow().locator(".activity-diff");
    await expect(diff.locator("summary")).toHaveText("diff +1 \u22121");
    await expect(diff).not.toHaveAttribute("open", "");
    await diff.locator("summary").click({ force: true });
    await expect(diff.locator(".diff-add")).toHaveText("+font_size 14");
  };
  // The steps block is its outline (the write's step said something), closed
  // live and after a reload; the edit's step (tool-only) is behind its fold.
  const openEditStep = async () => {
    await page.locator("#history .turn-work.outline").evaluate((el) => { el.open = true; });
    await page.locator("#history .turn-work.outline[open] > .outline-fold").click();
    await page.locator("#history .turn-work > details.gen").nth(1).locator("> summary").click();
  };
  await openEditStep();
  await check();
  await page.reload();
  await turnEnded(page, 1);
  await openEditStep();
  await check();
});

// Refs: a file row's title, its diff lines and a ref in the answer open
// the file in the editor (web.editor's default, vscode; this page is a
// loopback viewer); the answer's ref's menu shows the row in the turn. The window.__chiRefOpen seam records the URL instead
// of opening it; refs.js checks for it at click time.
test("an edit's approval card, then its row's title and diff lines, open the file in the editor; the answer's ref shows its row; live and after a reload", async ({ page, script }) => {
  const recordOpens = () => page.evaluate(() => {
    window.__refOpened = [];
    window.__chiRefOpen = (url) => window.__refOpened.push(url);
  });
  const opened = () => page.evaluate(() => window.__refOpened.splice(0));
  const url = (line) => new RegExp(`^vscode://file/.+/${EDIT_ASK_FILE.replace(".", "\\.")}:${line}$`);
  // No fold animation: its clipped box shifts what a click lands on on a loaded runner.
  await page.emulateMedia({ reducedMotion: "reduce" });
  script("edit");
  await send(page, "Make the font bigger");
  const card = page.locator(`${HC} .bubble.question.approval`);
  // Before approving: the card's path opens the current file at the dry
  // run's first change, a diff line at its own.
  await recordOpens();
  const path = card.locator(".approval-what .ref");
  await expect(path).toHaveAttribute("data-ref-kind", "file");
  await path.click();
  await card.locator(".approval-diff .diff-ctx").filter({ hasText: "theme dark" }).click();
  expect(await opened()).toEqual([expect.stringMatching(url(1)), expect.stringMatching(url(2))]);
  await card.locator(".question-option").first().click();
  await card.locator(".question-submit").click();
  await expect(answer(page)).toHaveText("The font size is 14 now: e2e-settings.conf:1.");
  await turnEnded(page, 1);
  await expect(page.locator("body")).toHaveClass(/\bhas-editor\b/);

  const editRow = () => page.locator(`${H} .activity-row`).filter({ has: page.locator(".activity-tool", { hasText: /^edit$/ }) });
  const check = async () => {
    await recordOpens();
    const title = editRow().locator(".activity-params.ref");
    await expect(title).toHaveAttribute("data-ref-kind", "file");
    // The edit named no line: its title opens at the first changed line.
    await title.click();
    const diff = editRow().locator(".activity-diff");
    await diff.locator("summary").click({ force: true });
    await diff.locator(".diff-add").click();
    await diff.locator(".diff-ctx").filter({ hasText: "theme dark" }).click();
    // The answer's `path:line` and the step's bare path name the touched
    // file (ref_scan.js): refs too.
    await expect(page.locator(`${H} details.gen .gen-text .ref`)).toHaveText(EDIT_ASK_FILE);
    await answer(page).locator(".ref").click();
    expect(await opened()).toEqual([expect.stringMatching(url(1)), expect.stringMatching(url(1)), expect.stringMatching(url(2)), expect.stringMatching(url(1))]);
    // The ref's menu (its ▾): "Show in turn" opens the steps and the
    // edit's diff, scrolls to the line and flashes the row.
    // The edit's step is tool-only: folded in the outline, so the row is
    // hidden until the reveal unfolds it.
    await page.evaluate(() => {
      for (const details of document.querySelectorAll("#history .turn-work, #history .activity-diff")) details.open = false;
      for (const fold of document.querySelectorAll("#history .outline-fold.open")) fold.click();
    });
    expect(await editRow().evaluate((el) => el.checkVisibility())).toBe(false);
    await answer(page).locator(".ref").hover();
    await page.locator(".ref-more").click();
    // The file is in the working set: the menu offers what chi has of it too (ws_reader.js).
    await expect(page.getByRole("menuitem")).toHaveText(["Open in editor", "Show in turn", "What chi has", "Copy path"]);
    await page.getByRole("menuitem", { name: "Show in turn" }).click();
    await expect(page.locator(".ref-menu")).toHaveCount(0);
    await expect(page.locator("#history .turn-work")).toHaveJSProperty("open", true);
    await expect(editRow().locator(".activity-diff")).toHaveJSProperty("open", true);
    await expect(editRow()).toHaveClass(/\bref-flash\b/);
    expect(await editRow().evaluate((el) => el.checkVisibility())).toBe(true);
    await expect(editRow().locator('.diff-add[data-line="1"]')).toBeInViewport();
    expect(await opened()).toEqual([]);
  };
  // The steps block, the edit's fold and its step, opened when they are closed.
  const openSteps = async () => {
    const block = page.locator("#history .turn-work");
    const settled = () => block.evaluate((el) => Promise.all(el.getAnimations({ subtree: true }).map((a) => a.finished.catch(() => {}))));
    if (!(await block.evaluate((el) => el.open))) await block.locator("> summary .turn-steps").click();
    await settled();
    const fold = block.locator("> .outline-fold");
    if (!(await fold.evaluate((el) => el.classList.contains("open")))) await fold.click();
    await settled();
    const step = block.locator("> details.gen").nth(1);
    if (!(await step.evaluate((el) => el.open))) await step.locator("> summary").click();
    await settled();
  };
  await openSteps();
  await check();
  await page.reload();
  await turnEnded(page, 1);
  await openSteps();
  await check();
});

// Annotate presets: a pill quotes the selection with its text as the note
// into the composer and sends nothing. The selection is set with a Range
// (a mouse drag is the same selectionchange, less exact). A plugin's pill
// (e2e-annotation's chi.annotation) fills its command line and the quote;
// Send runs that command with the note. Verify, last, runs its check.
test("an annotate preset fills the composer with the quote and never sends; a plugin's pill prepares its command; Verify on an answer gets a verdict card, and a Revise of that answer stacks it under the card", async ({ page, script }) => {
  script("plain");
  await send(page, "Say pong");
  await turnEnded(page, 1);
  const turnPosts = [];
  page.on("request", (req) => { if (req.method() === "POST" && /\/turn$/.test(req.url())) turnPosts.push(req.url()); });
  await page.evaluate(() => {
    const text = [...document.querySelectorAll("#history .bubble.output")].pop().querySelector("p").firstChild;
    const range = document.createRange();
    range.setStart(text, 0);
    range.setEnd(text, "PONG from the fake model.".length);
    const sel = window.getSelection();
    sel.removeAllRanges();
    sel.addRange(range);
  });
  const bar = page.locator("#annotateBar");
  await expect(bar.locator("button")).toHaveText(["Annotate", "Agreed", "Could you please elaborate?", "Verify", "E2E check", "Copy link", "Don't send to the model…"]);
  await bar.getByRole("button", { name: "Agreed" }).click();
  await expect(page.locator("#prompt")).toHaveValue("> PONG from the fake model.\n\nAgreed");
  await expect(bar).toBeHidden();
  await expect(page.locator("#prompt")).toBeFocused();
  await expect(page.locator("#history .bubble.user")).toHaveCount(1);
  expect(turnPosts).toEqual([]);

  // The plain Annotate quote ends in a blank line, and sent as it is the
  // message (trimmed) still clears the composer.
  await page.locator("#prompt").fill("");
  await page.evaluate(() => {
    const text = [...document.querySelectorAll("#history .bubble.output")].pop().querySelector("p").firstChild;
    const range = document.createRange();
    range.setStart(text, 0);
    range.setEnd(text, "PONG from the fake model.".length);
    const sel = window.getSelection();
    sel.removeAllRanges();
    sel.addRange(range);
  });
  await bar.getByRole("button", { name: "Annotate" }).click();
  await expect(page.locator("#prompt")).toHaveValue("> PONG from the fake model.\n\n");
  await page.locator("#actionBtn").click();
  await expect(page.locator(`${H} .bubble.user`).last()).toHaveAttribute("data-user-content", "> PONG from the fake model.");
  await turnEnded(page, 2);
  await expect(page.locator("#prompt")).toHaveValue("");

  // The plugin's pill: its command line on top, the quote, the caret under it.
  await page.evaluate(() => {
    const text = [...document.querySelectorAll("#history .bubble.output")].pop().querySelector("p").firstChild;
    const range = document.createRange();
    range.setStart(text, 0);
    range.setEnd(text, "PONG".length);
    const sel = window.getSelection();
    sel.removeAllRanges();
    sel.addRange(range);
  });
  await bar.getByRole("button", { name: "E2E check" }).click();
  await expect(page.locator("#prompt")).toHaveValue("/e2e-check quote\n> PONG\n\n");
  await expect(page.locator("#prompt")).toBeFocused();
  await page.keyboard.type("why?");
  await page.locator("#actionBtn").click();
  await expect(page.locator(`${H} .bubble.command .command-output`).last()).toHaveText("checked: quote\n> PONG\n\nwhy?");
  await expect(page.locator("#prompt")).toHaveValue("");

  // The built-in Verify (verify_preset.js) on the first answer: the quote and
  // the ask in the composer, unsent; Send runs the check with that turn's
  // anchor, and its verdict's card ("You") lands after the checked turn,
  // live and after a reload. Its variants: verdict_card, verify_* and
  // send_turn's node tests.
  script("verdict");
  await page.evaluate(() => {
    const text = document.querySelector("#history .bubble.output p").firstChild;
    const range = document.createRange();
    range.setStart(text, 0);
    range.setEnd(text, "PONG".length);
    const sel = window.getSelection();
    sel.removeAllRanges();
    sel.addRange(range);
  });
  await bar.getByRole("button", { name: "Verify" }).click();
  await expect(page.locator("#prompt")).toHaveValue(/^> PONG\n\nVerify this claim against the code\./);
  await expect(page.locator(`${H} .bubble.user`)).toHaveCount(2);
  await page.locator("#actionBtn").click();
  await turnEnded(page, 3);
  const verdict = async () => {
    const card = page.locator("#history .verify-verdict");
    await expect(card).toHaveCount(1);
    await expect(card).toHaveClass(/confirmed/);
    await expect(card.locator(".verify-verdict-who")).toHaveText("You");
    await expect(card.locator(".verify-verdict-quote")).toHaveText("PONG");
    // After the first turn, before the second's prompt.
    expect(await card.evaluate((node) => {
      const second = document.querySelectorAll("#history .bubble.user")[1];
      return !!(node.compareDocumentPosition(second) & Node.DOCUMENT_POSITION_FOLLOWING);
    })).toBe(true);
  };
  await verdict();
  await page.reload();
  await turnEnded(page, 3);
  await verdict();

  // A Revise of the checked answer: the Verify turn's answer has no Revise
  // (app.js's verifyTurn reads the session's verdicts); the revised first
  // turn folds to its stub, the verdict card stays on view, and the new
  // answer is the stack's top with its version chip, live and after a
  // reload. The stack's own variants: revise_stack.test.js.
  const [, quoteTurnId, verifyTurnId] = await page.locator("#history .bubble.user").evaluateAll((els) => els.map((el) => el.dataset.turnId));
  expect(verifyTurnId).toBeTruthy();
  await expect(page.locator("#history .revise-btn")).toHaveCount(2);
  await expect(page.locator(`#history .revise-btn[data-revise="${verifyTurnId}"]`)).toHaveCount(0);
  script("plain");
  const first = page.locator("#history .bubble.output").first();
  await first.hover();
  await page.locator("#history .revise-btn").first().click();
  await expect(page.locator("#reviseChip .revise-chip")).toContainText("Revising: PONG from the fake model.");
  await send(page, "Shorter");
  await turnEnded(page, 4);
  const stacked = async () => {
    await expect(page.locator("#history .stack-stub")).toHaveCount(1);
    await expect(page.locator("#history .stack-stub")).toContainText(/^v1 · “PONG from the fake model\. .*” · 1 line — superseded by v2/);
    await expect(page.locator("#history .bubble.user:visible").first()).toHaveAttribute("data-turn-id", quoteTurnId);
    await expect(page.locator("#history .verify-verdict")).toBeVisible();
    await expect(page.locator("#history .stack-versions > summary")).toHaveText("v2 · 1 earlier");
    await expect(page.locator("#history .bubble.output:visible").last()).toHaveText("PONG from the fake model. It streams word by word. Then the turn ends.");
    await expect(page.locator("#history .revise-row.stacked")).toHaveCount(1);
  };
  await stacked();
  await page.reload();
  await turnEnded(page, 4);
  await stacked();
});

// ~40 models over two hosts, as an OpenRouter host lists them (its own
// order); fake-script is the real default so a create still succeeds.
const OPENROUTER_IDS = [
  "openai/gpt-5-nano", "deepseek/deepseek-v4.1-flash-lite", "~anthropic/claude-opus-latest",
  "deepseek/deepseek-v4.1", "qwen/qwen3.6-35b", "deepseek/deepseek-v4.1-flash", "mistral/codestral-flash",
  "anthropic/claude-sonnet-5.5", "google/gemini-3-flash", "meta/llama-5-70b",
  ...Array.from({ length: 28 }, (_, i) => `vendor${String.fromCharCode(97 + (i % 26))}/model-${i}`),
];
const MANY_MODELS = {
  default: "fake-script",
  models: [
    { name: "fake-script", host: "main", id: "fake-script" },
    { name: "gemma-4b", host: "main", id: "gemma-4b" },
    ...OPENROUTER_IDS.map((id) => ({ name: `openrouter:${id}`, host: "openrouter", id })),
  ],
};

// The model value `served`: host main (the fake) lists one model, so the
// picker offers main:served; a session on it names the id it runs on, and
// follows a swap (models.json) at its next turn's start, with the notice.
test("a host serving one model offers served: the picker and the info bar name what it runs on, and follow a swap", async ({ page, script, chi }) => {
  script("plain");
  const listed = path.join(chi.dirs.fake, "models.json");
  try {
    const button = page.locator("#modelPick");
    await button.click();
    const row = page.locator("#modelList .model-option").filter({ hasText: /^served/ });
    await expect(row).toHaveText(/^servednow (fake-script|fake-q8)$/);
    await expect(row).toHaveAttribute("title", /^follows what host main serves/);
    await row.click();
    await expect(button).toHaveText(/^served \(now (fake-script|fake-q8)\)$/);
    // Starts on fake-q8 and swaps back to fake-script (no models.json), so the
    // host ends as the other tests know it.
    fs.writeFileSync(listed, JSON.stringify({ data: [{ id: "fake-q8" }] }));
    await send(page, "Served hello");
    await turnEnded(page, 1);
    const infoModel = page.locator("#infoText .meta .model-name");
    await expect(infoModel).toHaveText("served · fake-q8");
    // A button now (the session may switch): its title is the model's own after "Model: " (model_switch.js switchWords).
    await expect(infoModel).toHaveAttribute("title", /^Model: main:served → fake-q8 .* — click to change$/);

    fs.rmSync(listed, { force: true });
    await send(page, "Served again");
    await turnEnded(page, 2);
    await expect(infoModel).toHaveText("served · fake-script");
    await expect(page.locator(`${H} .hook-notice`).filter({ hasText: "host main now serves fake-script (was fake-q8)" })).toHaveCount(1);
    const chats = fs.readFileSync(path.join(chi.dirs.fake, "requests.log"), "utf8").trim().split("\n").map((l) => JSON.parse(l))
      .filter((r) => r.p.endsWith("/chat/completions")).map((r) => JSON.parse(r.body).model);
    expect(chats.slice(-2)).toEqual(["fake-q8", "fake-script"]);
  } finally {
    fs.rmSync(listed, { force: true });
  }
});

test("the model picker lists chi web's models; searching 'deepseek4.1 fla' picks the flash with ⏎, Recent keeps two picks, Esc changes nothing", async ({ page, script }) => {
  const button = page.locator("#modelPick");
  const panel = page.locator("#modelPanel");
  const search = page.locator("#modelSearch");
  const options = page.locator("#modelList .model-option");
  // chi web's own /api/models: the fake model, and main:served (the fake
  // lists one id). Not the exact list: the served test's swap may still be
  // in chi web's cached listing (60 s), with fake-q8 listed too.
  await expect(button).toHaveText("fake-script");
  await button.click();
  await expect(options.filter({ hasText: /^servednow / })).toHaveCount(1);
  await expect(options.filter({ hasText: /^fake-scriptdefault$/ })).toHaveCount(1);
  await search.press("Escape");
  await expect(panel).toBeHidden();

  await page.route("**/api/models", (route) => route.fulfill({ json: MANY_MODELS }));
  await page.reload();
  await expect(button).toHaveText("fake-script");

  await button.click();
  await expect(search).toBeFocused();
  await search.fill("deepseek4.1 fla");
  await expect(options.first()).toHaveText("openrouter · deepseek/deepseek-v4.1-flash");
  await expect(options.first()).toHaveClass(/active/);
  await expect(options.first().locator("mark")).toHaveText(["deepseek", "4.1", "fla"]);
  await search.press("Enter");
  await expect(panel).toBeHidden();
  await expect(button).toHaveText("openrouter · deepseek-v4.1-flash");
  await expect(page.locator("#prompt")).toBeFocused();

  await button.click();
  await search.fill("fake");
  await search.press("Enter");
  await expect(button).toHaveText("fake-script");

  await page.reload();
  await expect(button).toHaveText("fake-script");
  await button.click();
  await expect(page.locator("#modelList .model-group").first()).toHaveText("Recent");
  await expect(options.nth(0)).toHaveText("fake-scriptdefault");
  await expect(options.nth(1)).toHaveText("openrouter · deepseek/deepseek-v4.1-flash");
  // The hosts follow, the default host first, ids A-Z inside a host.
  await expect(page.locator("#modelList .model-group")).toHaveText(["Recent", "main default host", "openrouter"]);
  await expect(options.nth(2)).toHaveText("fake-scriptdefault");
  await expect(options.nth(4)).toHaveText("~anthropic/claude-opus-latest");
  await expect(page.locator("#modelList .model-option.active")).toHaveText("fake-scriptdefault");

  await search.press("ArrowDown");
  await search.press("ArrowDown");
  await search.press("Escape");
  await expect(panel).toBeHidden();
  await expect(button).toHaveText("fake-script");
  await expect(button).toBeFocused();

  // A create sends the chosen model.
  script("plain");
  await page.locator("#prompt").fill("Say pong");
  const create = page.waitForRequest((r) => r.method() === "POST" && new URL(r.url()).pathname === "/api/sessions");
  await page.locator("#actionBtn").click();
  expect((await create).postDataJSON().model).toBe("fake-script");
  await expect(button).toBeHidden();
});

test("picking an alias uses its target and sampling, and keeps its name in the bar after reload", async ({ page, script, configExtra, chi }) => {
  configExtra(`model_aliases:
  quick: fake-script
  fast: fake-script
models:
  quick:
    sampling:
      reasoning_effort: low
  fast:
    sampling:
      reasoning_effort: high
`);
  script("plain");
  await page.emulateMedia({ colorScheme: "dark" });
  await page.reload();

  await send(page, "Start the first link");
  await turnEnded(page, 1);
  await page.locator("#infoContinueBtn").click();

  const pick = page.locator("#modelPick");
  await expect(pick).toBeVisible();
  await expect(pick).toHaveText("fake-script");
  await pick.click();
  const aliases = page.locator("#modelList .model-option.alias");
  const quick = aliases.filter({ hasText: "quick" });
  const fast = aliases.filter({ hasText: "fast" });
  await expect(aliases).toHaveCount(2);
  await expect(quick.locator(".model-alias")).toHaveText("quick");
  await expect(quick.locator(".model-to")).toHaveText("→ main · fake-script");
  await expect(fast.locator(".model-note")).toHaveText("thinking high");
  await quick.click();
  await expect(pick).toHaveText("quick");

  await pick.click();
  await expect(quick.first()).toHaveClass(/chosen/);
  await fast.click();
  await expect(pick).toHaveText("fast");
  await expect(page.locator("#infoText .meta .model-name")).toHaveText("fast");
  await pick.click();
  await expect(fast.first()).toHaveClass(/chosen/);
  await page.keyboard.press("Escape");

  await send(page, "Say pong");
  await turnEnded(page, 1);
  const infoModel = page.locator("#infoText .meta .model-name");
  await expect(infoModel).toHaveText("fast");
  await expect(infoModel).toHaveAttribute("title", /fast → fake-script/);
  const chats = fs.readFileSync(path.join(chi.dirs.fake, "requests.log"), "utf8").trim().split("\n")
    .map((line) => JSON.parse(line))
    .filter((request) => request.p.endsWith("/chat/completions"))
    .map((request) => JSON.parse(request.body));
  expect(chats.at(-1)).toMatchObject({ model: "fake-script", reasoning_effort: "high" });

  await infoModel.click();
  await expect(page.locator("#modelPanel")).toBeVisible();
  await expect(page.locator("#modelList .model-option.alias.chosen")).toContainText("fast");

  await page.reload();
  await turnEnded(page, 1);
  await expect(page.locator("#infoText .meta .model-name")).toHaveText("fast");
  await expect(page.locator("#infoText .meta .model-name")).toHaveAttribute("title", /fast → fake-script/);
});

test("archive hides a session from the strip, include archived finds it, unarchive brings it back", async ({ page, script }) => {
  script("plain");
  await send(page, "Say pong");
  await turnEnded(page, 1);
  const id = page.url().match(/#\/s\/([0-9a-f-]+)$/)[1];
  const stripCard = page.locator(`#topStrip .card[data-id="${id}"]`);
  await expect(stripCard).toBeVisible();
  // The title shows once: in the card while the strip shows it, in the top bar when hidden.
  const title = page.locator("#sessionTitle");
  await expect(title).toBeHidden();
  // The strip's grip (the handle on the chat's top edge) hides the strip with
  // a drag up and shows it with a tap (the keyboard and the other directions
  // are unit-tested).
  const dragGrip = async (dy) => {
    const box = await page.locator("#stripGrip").boundingBox(); // re-queried: the grip moves with the strip
    await page.mouse.move(box.x + box.width / 2, box.y + box.height / 2);
    await page.mouse.down();
    await page.mouse.move(box.x + box.width / 2, box.y + box.height / 2 + dy, { steps: 8 });
    await expect(page.locator("#stripGrip")).toHaveClass(/will-toggle/);
    await page.mouse.up();
  };
  await dragGrip(-60);
  await expect(page.locator("#topStrip")).toBeHidden();
  await expect(page.locator("#stripGrip")).toHaveAttribute("aria-expanded", "false");
  await expect(title).toBeVisible();
  await expect(title).toHaveText("Say pong");
  await expect(page).toHaveTitle(/^Say pong · Chi/);
  await page.locator("#stripGrip").click();
  await expect(page.locator("#topStrip")).toBeVisible();
  await expect(page.locator("#stripGrip")).toHaveAttribute("aria-expanded", "true");
  await expect(title).toBeHidden();
  // Hidden again (a tap), the status pill is the strip's other way out: a
  // click opens All sessions, Esc leaves it.
  await page.locator("#stripGrip").click();
  await expect(page.locator("#topStrip")).toBeHidden();
  await expect(page.locator("#stripStatus")).toBeVisible();
  await page.locator("#stripStatus").click();
  await expect(page.locator("#filter")).toBeVisible();
  await expect(page).toHaveURL(/#\/sessions$/);
  // There the pill stays, pressed: the view's own button.
  await expect(page.locator("#stripStatus")).toHaveAttribute("aria-pressed", "true");
  await page.keyboard.press("Escape");
  await expect(page.locator("#stripStatus")).toHaveAttribute("aria-pressed", "false");
  await expect(page.locator("#filter")).toBeHidden();
  await page.locator("#stripGrip").click();
  await expect(stripCard).toBeVisible();

  // The session bar is one row at every width (bar_fold.js): continue → and
  // stop session on it, archive and delete in ⋯ alone.
  await expect(page.locator("#infoActions > button:visible")).toHaveText(["continue →", "stop session"]);
  // A long model name: its chip cuts it at its cap (40ch), the fold measures it.
  await page.evaluate(() => {
    document.querySelector("#infoBar .meta .model-name").textContent = "main:ISTA-DASLab/Qwen3.8-Flash-Next-GSQ-RCO-GGUF:Q2_0";
  });
  // Each width: one row (every drawn item on one line), no item over another,
  // none past the info's right edge or the bar's, no sideways scroll; what
  // folded has no box and is behind ⋯ (its count says how many).
  // The name went in behind the page's render (no update() saw it): only a
  // resize makes the fold measure it, and 1280 is the default viewport, so
  // each width is reached from one where the bar is wider, or narrower
  // when the bar is at the history's 960 px column there (it doesn't
  // resize between 1281 and 1280). (Linux's short /tmp project path
  // leaves dir on the row at 1280 until the long name; a stale fold then
  // pushes dir under continue →.)
  const viewport = page.viewportSize();
  for (const width of [1280, 900, 640]) {
    await page.setViewportSize({ width: width > 1000 ? 900 : width + 1, height: viewport.height });
    await page.evaluate(() => new Promise((done) => requestAnimationFrame(() => requestAnimationFrame(done))));
    await page.setViewportSize({ width, height: viewport.height });
    // The fold follows the bar's ResizeObserver: two frames on, it has run.
    await page.evaluate(() => new Promise((done) => requestAnimationFrame(() => requestAnimationFrame(done))));
    const shape = await page.locator("#infoBar").evaluate((bar) => {
      const shown = (el) => el.getClientRects().length > 0;
      const items = [...bar.querySelectorAll(".meta .bar-group > *, #infoActions > button, #infoMoreBtn")].filter(shown);
      const boxes = items.map((el) => ({ name: el.className || el.id, r: el.getBoundingClientRect() }));
      const mid = (r) => r.top + r.height / 2;
      const hit = (a, b) => a.right > b.left + 0.5 && a.left < b.right - 0.5 && a.bottom > b.top && a.top < b.bottom;
      const info = bar.querySelector(".info").getBoundingClientRect();
      const right = bar.getBoundingClientRect().right;
      const folded = (bar.dataset.folded || "").split(" ").filter(Boolean);
      return {
        lines: new Set(boxes.map((b) => Math.round(mid(b.r) / 4))).size,
        overlaps: boxes.flatMap((a, i) => boxes.slice(i + 1).filter((b) => hit(a.r, b.r)).map((b) => `${a.name} × ${b.name}`)),
        past: boxes.filter((b) => b.r.right > right + 0.5 || (bar.querySelector(".info").contains(items[boxes.indexOf(b)]) && b.r.right > info.right + 0.5)).map((b) => b.name),
        folded,
        foldedShown: folded.filter((key) => key !== "archive" && key !== "delete").length,
        count: bar.querySelector("#infoMoreBtn .more-count").textContent,
        scroll: document.documentElement.scrollWidth - window.innerWidth,
      };
    });
    expect(shape.lines, `${width}px: one row`).toBe(1);
    expect(shape.overlaps, `${width}px`).toEqual([]);
    expect(shape.past, `${width}px`).toEqual([]);
    expect(shape.scroll, `${width}px`).toBeLessThanOrEqual(0);
    expect(shape.folded, `${width}px`).toEqual(expect.arrayContaining(["archive", "delete"]));
    expect(Number(shape.count || 0), `${width}px: ⋯'s count, folded ${shape.folded}`).toBe(shape.foldedShown);
  }
  // At 640 something folded: ⋯ shows a count, and its menu holds the folded chips' rows.
  const folded640 = await page.locator("#infoBar").getAttribute("data-folded");
  expect(folded640.split(" ").length).toBeGreaterThan(2);
  await expect(page.locator("#infoMoreBtn .more-count")).toHaveText(/^\d+$/);
  await page.locator("#infoMoreBtn").click();
  await expect(page.locator("#moreSheet")).toBeVisible();
  await expect(page.locator("#moreSheet .more-grip")).toBeHidden();
  await expect(page.locator("#moreSheet .more-act")).toHaveText(folded640.includes("stop") ? ["Archive", "Stop", "Delete"] : ["Archive", "Delete"]);
  if (folded640.split(" ").includes("model")) await expect(page.locator('#moreSheet [data-row="model"]')).toBeVisible();
  await page.keyboard.press("Escape");
  await page.setViewportSize(viewport);
  // The active card's ✎ renames it (/title through the worker): the input
  // over the card's title, the card following the saved file.
  await page.locator("#topStrip .card.active .card-rename").click();
  const renameInput = page.locator(".rename-input");
  await expect(renameInput).toBeFocused();
  const [inputBox, rowBox] = [await renameInput.boundingBox(), await page.locator("#topStrip .card.active .preview-row").boundingBox()];
  expect(Math.abs(inputBox.x - rowBox.x)).toBeLessThan(2);
  expect(Math.abs(inputBox.y + inputBox.height / 2 - (rowBox.y + rowBox.height / 2))).toBeLessThan(2);
  await page.keyboard.type("Pong check");
  await page.keyboard.press("Enter");
  await expect(renameInput).toHaveCount(0);
  await expect(stripCard).toContainText("Pong check");
  // Hidden, the strip leaves the title to the top bar, its ✎ right after it.
  await page.locator("#stripGrip").click();
  await expect(page.locator("#sessionTitle")).toHaveText("Pong check");
  await page.locator("#titleRenameBtn").click();
  await expect(renameInput).toBeFocused();
  await expect(renameInput).toHaveValue("Pong check");
  await page.keyboard.press("Escape");
  await expect(renameInput).toHaveCount(0);
  await expect(page.locator("#titleRenameBtn")).toBeFocused();
  await page.locator("#stripGrip").click();
  await expect(stripCard).toBeVisible();
  // Dragging the composer's grip down folds the composer away (the info bar
  // stays, the grip stays as its handle): the history's reserve shrinks, and
  // the choice survives a reload.
  const grip = page.locator("#composeGrip");
  const dockH = () => page.locator("#history").evaluate((el) => parseFloat(el.style.getPropertyValue("--dock-h")));
  const expandedH = await dockH();
  await expect(grip).toHaveAttribute("aria-expanded", "true");
  const gripMiddle = async () => {
    const b = await grip.boundingBox();
    return [b.x + b.width / 2, b.y + b.height / 2];
  };
  const promptH = () => page.locator("#prompt").evaluate((el) => el.offsetHeight);
  // A drag up gives the box a custom height (the grip's floor), saved for this
  // session (session_prefs.js chi_composer_floor:<session>), per browser.
  const [gx, gy] = await gripMiddle();
  await page.mouse.move(gx, gy);
  await page.mouse.down();
  await page.mouse.move(gx, gy - 60, { steps: 6 });
  await page.mouse.up();
  const floorPx = await promptH();
  expect(await page.evaluate((sid) => Number(localStorage.getItem(`chi_composer_floor:${sid}`)), id)).toBe(floorPx);
  const [fx, fy] = await gripMiddle();
  await page.mouse.move(fx, fy);
  await page.mouse.down();
  // Far enough down to fold: the box clamps at its one-line minimum, so the
  // fold asks for 32 px or more under the height the box actually shows.
  await page.mouse.move(fx, fy + 120, { steps: 8 });
  await expect(grip).toHaveClass(/will-fold/);
  await page.mouse.up();
  await expect(page.locator("#composer")).toBeHidden();
  await expect(grip).toHaveAttribute("aria-expanded", "false");
  // A fold keeps the height: opening brings the box back at the floor it had
  // (a double-click is the only reset).
  expect(await page.evaluate((sid) => Number(localStorage.getItem(`chi_composer_floor:${sid}`)), id)).toBe(floorPx);
  await expect.poll(dockH).toBeLessThan(expandedH - 30);
  await page.reload();
  await expect(page.locator("#infoArchiveBtn")).toHaveText("archive");
  await expect(page.locator("#composer")).toBeHidden();
  await expect(grip).toHaveAttribute("aria-expanded", "false");
  // Typing on the page brings it back, the key in the box; folded again
  // with it (the keyboard: Enter on the handle), the handle says there is a
  // draft; a click on it opens the box and focuses it.
  await page.keyboard.press("h");
  await expect(page.locator("#composer")).toBeVisible();
  await expect(page.locator("#prompt")).toHaveValue("h");
  await expect(page.locator("#prompt")).toBeFocused();
  await expect(grip).toHaveAttribute("aria-expanded", "true");
  // ... at the height the grip had set, before the fold.
  await expect.poll(promptH).toBe(floorPx);
  await grip.focus();
  await page.keyboard.press("Enter");
  await expect(page.locator("#composer")).toBeHidden();
  await expect(grip).toHaveClass(/draft/);
  await grip.click();
  await expect(page.locator("#composer")).toBeVisible();
  await expect(page.locator("#prompt")).toHaveValue("h");
  await expect(page.locator("#prompt")).toBeFocused();
  await page.locator("#prompt").fill("");
  // Pulled up from folded, the handle opens it and the box follows the
  // pointer: with a multi-line draft (a tall box) it stays open on release
  // (re-based at the box's height after the unfold, not at the minimum).
  const draft = "one\ntwo\nthree\nfour\nfive";
  await page.locator("#prompt").fill(draft);
  await grip.focus();
  await page.keyboard.press("Enter");
  await expect(page.locator("#composer")).toBeHidden();
  await expect(grip).toHaveClass(/draft/);
  const handle = await grip.boundingBox();
  await page.mouse.move(handle.x + handle.width / 2, handle.y + handle.height / 2);
  await page.mouse.down();
  await page.mouse.move(handle.x + handle.width / 2, handle.y + handle.height / 2 - 70, { steps: 7 });
  await expect(grip).not.toHaveClass(/will-fold/);
  await page.mouse.up();
  await expect(page.locator("#composer")).toBeVisible();
  await expect(page.locator("#prompt")).toHaveValue(draft);
  await expect(page.locator("#prompt")).toBeFocused();
  await expect.poll(() => page.locator("#prompt").evaluate((el) => el.offsetHeight)).toBeGreaterThan(PROMPT_LINE_PX * 3);
  await page.locator("#prompt").fill("");
  // A floor set in a big window is held to half of the window the box is shown
  // in (a resized window, a rotated phone, another device on the same origin):
  // the saved floor itself stays, so the height comes back with the room.
  const [bx, by] = await gripMiddle();
  await page.mouse.move(bx, by);
  await page.mouse.down();
  await page.mouse.move(bx, by - 300, { steps: 10 });
  await page.mouse.up();
  const tallFloor = await promptH();
  await page.setViewportSize({ width: 500, height: 400 });
  await expect.poll(promptH).toBe(200);
  expect(await page.evaluate((sid) => Number(localStorage.getItem(`chi_composer_floor:${sid}`)), id)).toBe(tallFloor);
  await page.setViewportSize({ width: 1280, height: 720 });
  await expect.poll(promptH).toBe(tallFloor);
  await clickBarItem(page, "archive");
  await expect(page.locator("#infoArchiveBtn")).toHaveText("unarchive");
  await expect(page.locator("#toast")).toContainText(`Archived ${id.slice(0, 8)}`);
  await expect(stripCard).toHaveCount(0);
  await expect(page.locator("#infoStopBtn")).toBeHidden();
  // Still on the session, its composer as it was (archiving it there decides nothing).
  await expect(page).toHaveURL(new RegExp(`#/s/${id}$`));
  await expect(page.locator("#composer")).toBeVisible();
  // Opened afresh (a reload: the list may not hold it yet), an archived
  // session is folded, and it fits a phone that way.
  await page.reload();
  await expect(page.locator("#infoArchiveBtn")).toHaveText("unarchive");
  await expect(page.locator("#composer")).toBeHidden();
  await expect(grip).toHaveAttribute("aria-expanded", "false");
  await page.setViewportSize({ width: 390, height: 700 });
  await expectNoHorizontalOverflow(page);
  await page.setViewportSize({ width: 1280, height: 720 });
  await grip.click();
  await expect(page.locator("#composer")).toBeVisible();

  await page.locator("#allTile").click();
  const listed = page.locator(`#allList .card[data-id="${id}"]`);
  await expect(listed).toHaveCount(0);
  await page.locator("#includeArchived").click();
  await expect(page.locator("#includeArchived")).toHaveAttribute("aria-pressed", "true");
  await expect(listed).toHaveClass(/archived/);
  await expect(listed.locator(".archived-badge")).toHaveText("archived");
  await listed.click();

  // A new visit of the archived session: folded again (the unfold above
  // was for that visit only), unarchive still there.
  await expect(page.locator("#composer")).toBeHidden();
  await expect(page.locator("#infoArchiveBtn")).toHaveText("unarchive");
  await clickBarItem(page, "archive");
  await expect(page.locator("#infoArchiveBtn")).toHaveText("archive");
  await expect(stripCard).toBeVisible();
});

// Two models on the default host: the fresh link's picker switches between them.
const TWO_MODELS = {
  default: "fake-script",
  models: [
    { name: "fake-script", host: "main", id: "fake-script" },
    { name: "fake-b", host: "main", id: "fake-b" },
  ],
};

// The bar's model name opens the same list (model_switch.js); a pick on a session with a reply asks in the warning
// block, "Switch model" switches, and a picked switch leaves only its mark (D9 B), which a reload keeps. The variants
// (hide states, the registry, an older worker) are node's: model_switch.test.js, start_page.test.js.
test("the bar's model name: pick → the warning block → Switch model → the mark alone, kept after a reload", async ({ page, script }) => {
  script("plain");
  await page.route("**/api/models", (route) => route.fulfill({ json: TWO_MODELS }));
  await page.reload();
  await send(page, "Say pong");
  await turnEnded(page, 1);
  const name = page.locator("#infoText .meta button.model-name");
  await expect(name).toHaveText("fake-script");
  await expect(page.locator("#modelPick")).toBeHidden();

  await test.step("the list opens above the composer, the session's model chosen", async () => {
    await name.click();
    await expect(name).toHaveAttribute("aria-expanded", "true");
    await expect(page.locator("#modelPanel")).toBeVisible();
    await expect(page.locator("#modelList .model-option.chosen")).toContainText("fake-script");
    await page.locator("#modelSearch").fill("fake-b");
    await page.locator("#modelSearch").press("Enter");
    await expect(page.locator("#modelPanel")).toBeHidden();
  });

  const block = page.locator(`${H} .bubble.command.cache-confirm`);
  await test.step("the warning block asks; nothing has changed", async () => {
    await expect(block.locator(".cc-title")).toHaveText("Switch to fake-b?");
    await expect(block.locator(".cc-body")).toHaveText(
      /^The next turn starts without a prompt cache: fake-b reads the whole conversation again.*Nothing has changed yet\.$/);
    await expect(name).toHaveText("fake-script");
  });

  const mark = page.locator(`${H} .model-mark`);
  await test.step("Switch model: the bar's name, the mark, no command lines", async () => {
    await block.getByRole("button", { name: "Switch model" }).click();
    await expect(name).toHaveText("fake-b");
    await expect(mark).toHaveText(/^model: fake-script → fake-b · [A-Z][a-z]{2} \d{1,2}, \d{2}:\d{2}$/);
    await expect(block).toHaveCount(0);
    await expect(page.locator(`${H} .bubble.command`)).toHaveCount(0);
  });

  await test.step("a reload keeps the mark, and the history reads the same", async () => {
    await expectSameAfterReload(page, ended(1));
    await expect(mark).toHaveCount(1);
    await expect(page.locator("#infoText .meta .model-name")).toHaveText("fake-b");
  });
});

test("switching to a text-only model warns about historical images and keeps the notice after reload", async ({ page, script, configExtra }) => {
  configExtra(`models:
  fake-script: { vision: true }
  fake-b: { vision: false }
`);
  script("plain");
  await page.route("**/api/models", (route) => route.fulfill({ json: TWO_MODELS }));
  await page.reload();
  await page.locator("#attachInput").setInputFiles({
    name: "dot.png", mimeType: "image/png", buffer: Buffer.from(PNG_1PX, "base64"),
  });
  await send(page, "Look at this");
  await turnEnded(page, 1);
  await page.locator("#infoText .meta button.model-name").click();
  await page.locator("#modelSearch").fill("fake-b");
  await page.locator("#modelSearch").press("Enter");

  const line = "fake-b can't see images (models: fake-b sets vision: false): the 1 image in this conversation will be sent as text lines saying 'not sent'.";
  const block = page.locator(`${H} .bubble.command.cache-confirm`);
  await expect(block.locator(".cc-body")).toContainText(line);
  await block.getByRole("button", { name: "Switch model" }).click();
  const notice = page.locator("#history .hook-notice").filter({ hasText: line });
  await expect(notice).toHaveCount(1);
  await page.reload();
  await expect(notice).toHaveCount(1);
});

test("continue → starts the next link with the opener in the composer, unsent, and the model picker until its first turn; the previous link is archived and reached from the chain's chip and the ← → links; its open delegate moves to the new link", async ({ page, script, chi }) => {
  script("plain");
  // start_page.js loadModels() runs at page load (and on + new session): route, then reload.
  await page.route("**/api/models", (route) => route.fulfill({ json: TWO_MODELS }));
  await page.reload();
  await expect(page.locator("#modelPick")).toHaveText("fake-script");
  await send(page, "Chain day one");
  await turnEnded(page, 1);
  const first = page.url().match(/#\/s\/([0-9a-f-]+)$/)[1];
  // A delegate of the first link with a reply it wasn't given: open, it moves.
  const kid = seedDelegate(chi, first, { tag: "Chain" });
  try {
    await continueAndCheck(page, first, kid.id);
  } finally {
    kid.remove();
  }
});

test("/continue TASK in the composer goes on in a new session: TASK runs there in one request, after the notes; the old one is archived", async ({ page, script, chi }) => {
  script("plain");
  await send(page, "Login day one");
  await turnEnded(page, 1);
  const first = page.url().match(/#\/s\/([0-9a-f-]+)$/)[1];
  const chats = () => fs.readFileSync(path.join(chi.dirs.fake, "requests.log"), "utf8").trim().split("\n").map((l) => JSON.parse(l))
    .filter((r) => r.p.endsWith("/chat/completions")).map((r) => r.body).filter((body) => body.includes("fix the login page"));

  // The step limit's old answer stays in the box, with the line that says /more.
  await page.locator("#prompt").fill("/continue yes");
  await page.locator("#prompt").press("Enter");
  await expect(page.locator(`${H} .bubble`).filter({ hasText: "the step limit is answered with /more" })).toHaveCount(1);
  await expect(page.locator("#prompt")).toHaveValue("/continue yes");
  await expect(page).toHaveURL(new RegExp(`#/s/${first}$`));

  await page.locator("#prompt").fill("/continue fix the login page");
  await page.locator("#prompt").press("Enter");
  await expect(page).not.toHaveURL(new RegExp(`#/s/${first}$`));
  const second = page.url().match(/#\/s\/([0-9a-f-]+)$/)[1];
  await turnEnded(page, 1);
  await expect(page.locator(`${H} .bubble.user`)).toHaveCount(1);
  await expect(page.locator(`${H} .bubble.user`)).toContainText("fix the login page");
  await expect(page.locator(`${H} .bubble.user`)).not.toContainText("/continue");
  await expect(page.locator("#prompt")).toHaveValue("");
  await expect(page.locator("#toast")).toContainText(`Continued ${first.slice(0, 8)} in ${second.slice(0, 8)}`);
  expect(chats()).toHaveLength(1);
  expect(chats()[0]).toContain(`This session continues ${first.slice(0, 8)}`);

  await expect(page.locator(`#topStrip .card[data-id="${first}"]`)).toHaveCount(0);
  await page.locator("#infoBar a.chain-link").click();
  await expect(page).toHaveURL(new RegExp(`#/s/${first}$`));
  await expect(page.locator("#infoArchiveBtn")).toHaveText("unarchive");
});

// The opener the second link is sent with, and the third one is filled with.
const CHAIN_OPENER = "Chain opener: check the queue";

// The composer's boxes, and the width inside its padding.
const composerLayout = (page) => page.evaluate(() => {
  const box = (sel) => document.querySelector(sel).getBoundingClientRect().toJSON();
  const composer = document.querySelector("#composer");
  const { paddingLeft, paddingRight } = getComputedStyle(composer);
  return {
    innerWidth: composer.clientWidth - parseFloat(paddingLeft) - parseFloat(paddingRight),
    text: box("#prompt"), pick: box("#modelPick"), send: box("#actionBtn"),
  };
});

async function continueAndCheck(page, first, kid) {
  await page.locator("#infoContinueBtn").click();
  await expect(page).not.toHaveURL(new RegExp(`#/s/${first}$`));
  const second = page.url().match(/#\/s\/([0-9a-f-]+)$/)[1];
  // Filled, not sent: no turn ran in the new link.
  await expect(page.locator("#prompt")).toHaveValue("Continue where we left off.");
  await expect(page.locator(`${H} .bubble.user`)).toHaveCount(0);
  await expect(page.locator("#actionBtn")).toHaveText("Send");
  await expect(page.locator("#toast")).toContainText(`Continued ${first.slice(0, 8)} in ${second.slice(0, 8)}`);
  await expect(page.locator("#toast")).toContainText("1 open delegate moved");
  // A fresh link: the picker shows its model; a pick runs /model in it, the
  // start page's remembered model and Recent stay, the opener stays.
  const pick = page.locator("#modelPick");
  const infoModel = page.locator("#infoText .meta .model-name");
  const stored = await page.evaluate(() => [localStorage.getItem("chi_model"), localStorage.getItem("chi_model_recent")]);
  await expect(pick).toBeVisible();
  await expect(pick).toHaveText("fake-script");
  await expect(pick).toHaveAttribute("aria-label", "Model this link starts on");
  await pick.click();
  await page.locator("#modelSearch").fill("fake-b");
  await page.locator("#modelSearch").press("Enter");
  await expect(pick).toHaveText("fake-b");
  await expect(infoModel).toContainText("fake-b");
  await expect(page.locator(`${H} .bubble`).filter({ hasText: "/model fake-b" })).toHaveCount(1);
  expect(await page.evaluate(() => [localStorage.getItem("chi_model"), localStorage.getItem("chi_model_recent")])).toEqual(stored);
  await expect(page.locator("#prompt")).toHaveValue("Continue where we left off.");
  await expect(page.locator("#prompt")).toBeFocused();
  // The moved delegate folds under the new link, unarchived.
  const family = page.locator(`#topStrip .card[data-id="${second}"] .family-chip`);
  await expect(family).toContainText("1 delegate");
  await family.click();
  await expect(page.locator(`#familyPop .family-row[data-id="${kid}"]`)).toBeVisible();
  await page.keyboard.press("Escape");

  // The previous link is archived: its card is folded into the new one's #N chip.
  await expect(page.locator(`#topStrip .card[data-id="${first}"]`)).toHaveCount(0);
  const chip = page.locator(`#topStrip .card[data-id="${second}"] .chain-chip`);
  await expect(chip).toHaveText("↩#2");
  const back = page.locator("#infoBar a.chain-link");
  // Both links made in this run: the time (the date across a midnight).
  await expect(back).toHaveText(/^← (\d{2}:\d{2}|\d{4}-\d{2}-\d{2})$/);
  await expect(back).toHaveAttribute("href", `#/s/${first}`);
  await expect(page.locator("#infoContinueBtn")).toBeVisible();

  // The chip's popover lists the earlier link; a click opens it.
  await chip.click();
  await page.setViewportSize({ width: 390, height: 700 });
  const row = page.locator(`#chainPop .chain-row[data-id="${first}"]`);
  await expect(row.locator(".cr-n")).toHaveText("#1");
  await expect(row.locator(".archived-badge")).toHaveText("archived");
  await expectNoHorizontalOverflow(page);
  await page.setViewportSize({ width: 1280, height: 720 });
  await row.click();
  await expect(page).toHaveURL(new RegExp(`#/s/${first}$`));
  await expect(page.locator("#chainPop")).toBeHidden();
  await expect(page.locator("#infoArchiveBtn")).toHaveText("unarchive");
  // A link continued already: its → link, no Continue, no picker (it has turns).
  await expect(page.locator("#infoContinueBtn")).toBeHidden();
  await expect(pick).toBeHidden();
  const forward = page.locator("#infoBar a.chain-link");
  await expect(forward).toHaveText(/^(\d{2}:\d{2}|\d{4}-\d{2}-\d{2}) →$/);
  await clickBarItem(page, "next");
  await expect(page).toHaveURL(new RegExp(`#/s/${second}$`));
  await expect(page.locator("#prompt")).toHaveValue("Continue where we left off.");
  // Drawn: until its read lands the picker is hidden (its text is there all the same) and the box has the one-row layout.
  await expect(pick).toBeVisible();
  await expect(pick).toHaveText("fake-b");

  // On a phone its text has the composer's whole width, the picker and Send in a row under it.
  await page.setViewportSize({ width: 390, height: 844 });
  await page.locator("#prompt").fill("A long opener for the next link. ".repeat(8));
  const stacked = await composerLayout(page);
  expect(stacked.text.width).toBeCloseTo(stacked.innerWidth, 0);
  expect(stacked.send.top).toBeGreaterThanOrEqual(stacked.text.bottom);
  expect(stacked.pick.top).toBeGreaterThanOrEqual(stacked.text.bottom);
  expect(stacked.pick.right).toBeLessThan(stacked.send.left);
  await expect(page.locator("#actionBtn")).toBeInViewport({ ratio: 1 });
  // The same draft after a reload: the box is as high as its text at that width.
  await page.reload();
  await expect(pick).toBeVisible();
  await expect.poll(async () => (await composerLayout(page)).text.height).toBe(stacked.text.height);

  // Its first turn, on an opener of the user's own: the picker goes, and the phone's composer is one row.
  await page.locator("#prompt").fill(CHAIN_OPENER);
  await page.locator("#actionBtn").click();
  await turnEnded(page, 1);
  await expect(pick).toBeHidden();
  const oneRow = await composerLayout(page);
  expect(oneRow.send.left).toBeGreaterThanOrEqual(oneRow.text.right);
  expect(oneRow.send.top).toBeLessThan(oneRow.text.bottom);
  await page.setViewportSize({ width: 1280, height: 720 });
  // The turn asked for fake-b (the fake server stamps fake-script on every answer).
  await expect(infoModel).toHaveAttribute("title", /asked for fake-b/);
  // The next continue brings that opener back, not the constant.
  await page.locator("#infoContinueBtn").click();
  await expect(page).not.toHaveURL(new RegExp(`#/s/${second}$`));
  await expect(page.locator("#prompt")).toHaveValue(CHAIN_OPENER);
  await expect(page.locator(`${H} .bubble.user`)).toHaveCount(0);
  // Sent, the link's title (the tab, the top bar) is still its chain's, as its card's,
  // after a reload too (its snapshot's first user message is the opener now).
  await page.locator("#actionBtn").click();
  await turnEnded(page, 1);
  await expect(page).toHaveTitle(/^Chain day one · Chi/);
  await page.reload();
  await expect(page.locator(`${H} .bubble.user`)).toHaveCount(1);
  await expect(page).toHaveTitle(/^Chain day one · Chi/);
  // The start page: its own remembered model came back.
  await page.locator("#newBtn").click();
  await expect(pick).toBeVisible();
  await expect(pick).toHaveText("fake-script");
  await expect(pick).toHaveAttribute("aria-label", "Model for the new session: fake-script");
  expect(await page.evaluate(() => [localStorage.getItem("chi_model"), localStorage.getItem("chi_model_recent")])).toEqual(stored);
  // A panel open on the start page closes when a session (not a fresh link) opens without a click
  // outside it (a hash change: back, a link), and stays closed back here.
  await pick.click();
  await expect(page.locator("#modelPanel")).toBeVisible();
  await page.evaluate((id) => { location.hash = `#/s/${id}`; }, second);
  await expect(page).toHaveURL(new RegExp(`#/s/${second}$`));
  await expect(pick).toHaveAttribute("aria-expanded", "false");
  await page.locator("#newBtn").click();
  await expect(pick).toBeVisible();
  await expect(page.locator("#modelPanel")).toBeHidden();
}

test("all sessions: a card's archive button hides it without opening it, the toast's Undo brings it back", async ({ page, script }) => {
  script("plain");
  await send(page, "Card archive pong");
  await turnEnded(page, 1);
  const id = page.url().match(/#\/s\/([0-9a-f-]+)$/)[1];

  await page.locator("#allTile").click();
  await expect(page).toHaveURL(/#\/sessions$/);
  const card = page.locator(`#allList .card[data-id="${id}"]`);
  await card.hover();
  const arch = card.locator(".card-tools .card-arch");
  await expect(arch).toHaveAttribute("aria-label", `Archive session ${id.slice(0, 8)}`);
  await arch.click();
  await expect(page.locator("#toast")).toContainText(`Archived ${id.slice(0, 8)}`);
  await expect(card).toHaveCount(0);
  // Still in the list, not on the session.
  await expect(page).toHaveURL(/#\/sessions$/);

  await page.locator("#toast .toast-action").click();
  await expect(page.locator("#toast")).toContainText(`Unarchived ${id.slice(0, 8)}`);
  await expect(card).toBeVisible();
  await expect(card).not.toHaveClass(/archived/);
});

test("all sessions: select mode archives a Shift-click range and one more pick in one batch, Undo brings them back", async ({ page, script }) => {
  script("plain");
  const ids = [];
  for (const n of [1, 2, 3]) {
    const res = await page.request.post(new URL("/api/sessions", page.url()).href, { data: { prompt: `Bulk archive pong ${n}` } });
    ids.push((await res.json()).id);
  }
  await page.locator("#allTile").click();
  await page.locator("#filter").fill("Bulk archive pong");
  const cards = page.locator("#allList .card[data-id]");
  // Idle first: a running turn is refused (busy).
  // (A card's status is the last word of its tooltip: cards have no status dot.)
  for (const id of ids) await expect(page.locator(`#allList .card[data-id="${id}"]`)).toHaveAttribute("title", / · idle( · mem: .*)?$/, { timeout: 15_000 });
  await expect(cards).toHaveCount(3);

  await page.locator("#selectBtn").click();
  await cards.nth(0).click();
  await cards.nth(1).click({ modifiers: ["Shift"] });
  await expect(page.locator("#selectCount")).toHaveText("2 selected");
  await cards.nth(2).locator(".card-pick").click();
  await expect(page.locator("#selectCount")).toHaveText("3 selected");
  await expect(cards.locator(".card-pick:checked")).toHaveCount(3);
  await expect(page).toHaveURL(/#\/sessions$/);

  await page.locator("#batchArchiveBtn").click();
  await expect(page.locator("#toast")).toContainText("Archived 3");
  await expect(cards).toHaveCount(0);
  await expect(page.locator("#selectCount")).toHaveText("0 selected");

  await page.locator("#toast .toast-action").click();
  await expect(page.locator("#toast")).toContainText("Unarchived 3");
  await expect(cards).toHaveCount(3);
  await expect(cards.locator(".card-pick:checked")).toHaveCount(0);
});

// Session families: a parent's delegates fold into its card. Seeded
// sessions (no worker): a parent and two delegates, then again with one
// waiting on the user.
test("a parent's delegates fold into its card: one strip card with a popover, inline rows in all sessions, search and a waiting one open them, select mode leaves rows alone", async ({ page, chi }) => {
  // A parent whose title wraps on a phone: its card needs more than the grid's
  // 72px row minimum, which is the card the row-collapse bug cut in half.
  const TAG = "Fold a wide refactor across worktrees and cards";
  const fam = await seedFamily(chi, { tag: TAG, parentMemories: ["project:notes", "user:style"] });
  let waitingFam = null;
  try {
    // The strip: the family is one card; its chip opens the rows in a popover under it.
    const stripCard = page.locator(`#topStrip .card[data-id="${fam.parent}"]`);
    const stripChip = stripCard.locator(".family-chip");
    const pop = page.locator("#familyPop");
    await expect(stripChip).toContainText("2 delegates");
    const familyIds = [fam.parent, ...fam.children].map((id) => `[data-id="${id}"]`).join(",");
    await expect(page.locator(`#topStrip .card:is(${familyIds})`)).toHaveCount(1);
    await stripChip.click();
    await expect(pop).toBeVisible();
    await expect(pop.locator(".family-row")).toHaveCount(2);
    await expect(stripChip).toHaveAttribute("aria-expanded", "true");
    const chipBox = await stripChip.boundingBox();
    const cardBox = await stripCard.boundingBox();
    const popBox = await pop.boundingBox();
    expect(popBox.y).toBeGreaterThanOrEqual(chipBox.y + chipBox.height);
    expect(Math.abs(popBox.x - cardBox.x)).toBeLessThan(2);
    // A modal dialog as every popover (chip_popover.js modalDialog): Tab from the
    // chip goes into it (it sits at the end of body), Shift+Tab before its first
    // stop wraps to its last; Esc gives the chip its focus back.
    await expect(pop).toHaveAttribute("aria-modal", "true");
    await page.keyboard.press("Tab");
    await expect(pop.locator(".fr-open").first()).toBeFocused();
    await page.keyboard.press("Shift+Tab");
    expect(await pop.evaluate((el) => el.contains(document.activeElement))).toBe(true);
    await expect(pop.locator(".fr-open").first()).not.toBeFocused();
    await page.keyboard.press("Escape");
    await expect(pop).toBeHidden();
    await expect(stripChip).toHaveAttribute("aria-expanded", "false");
    await expect(stripChip).toBeFocused();
    await stripChip.click();
    await expect(pop).toBeVisible();
    await page.locator("#prompt").click();
    await expect(pop).toBeHidden();
    await stripChip.click();
    await pop.locator(`.family-row[data-id="${fam.children[0]}"]`).click();
    await expect(page).toHaveURL(new RegExp(`#/s/${fam.children[0]}$`));
    await expect(pop).toBeHidden();
    await expect(stripCard).toHaveClass(/contains-active/);

    await page.locator("#allTile").click();
    const card = page.locator(`#allList .card[data-id="${fam.parent}"]`);
    const chip = card.locator(".family-chip");
    const rows = card.locator(".family-row");
    await expect(chip).toContainText("2 delegates");
    await expect(chip).toHaveAttribute("aria-expanded", "false");
    // The card's tooltip: its id, update and status, then the memories it used.
    await expect(card).toHaveAttribute("title", new RegExp(`^${fam.parent} · updated .+ · mem: project:notes, user:style$`));

    // Once the list scrolls the card keeps the height of its content: the chip and
    // the meta row stay inside it instead of hanging under its bottom border.
    // Checked before any click (a click scrolls the chip into view and passes on
    // broken CSS), and only when the list really overflows — this worker's chi is
    // shared, so the number of cards varies.
    try {
      for (const height of [300, 240, 200, 160]) {
        await page.setViewportSize({ width: 390, height });
        if (await page.evaluate(() => {
          const list = document.querySelector("#allList");
          return list.scrollHeight > list.clientHeight;
        })) break;
        if (height === 160) throw new Error("#allList never scrolls: the step cannot check anything");
      }
      const cardBox = await card.boundingBox();
      const cardBottom = cardBox.y + cardBox.height;
      for (const [name, part] of [["chip", chip], ["meta row", card.locator(".meta")]]) {
        const box = await part.boundingBox();
        expect(box.y + box.height, `the card's ${name} hangs below the card`).toBeLessThanOrEqual(cardBottom + 1);
      }
      await chip.click();
      await expect(rows).toHaveCount(2);
      await chip.click();
      await expect(rows).toHaveCount(0);
    } finally {
      await page.setViewportSize({ width: 1280, height: 720 });
    }

    await expect(rows).toHaveCount(0);
    for (const id of fam.children) await expect(page.locator(`#allList .card[data-id="${id}"]`)).toHaveCount(0);
    await expect(page.locator("#count")).toHaveText(/^\d+ · \d+ delegates$/);

    await chip.click();
    await expect(chip).toHaveAttribute("aria-expanded", "true");
    await expect(rows).toHaveCount(2);
    await expect(card.locator(`.family-row[data-id="${fam.children[0]}"]`)).toContainText("child one fixes");
    await expect(page).toHaveURL(/#\/sessions$/);
    await chip.click();
    await expect(rows).toHaveCount(0);

    // A search that matches a delegate brings its family, open, the row marked.
    await page.locator("#filter").fill("child two");
    await expect(page.locator("#allList .card[data-id]")).toHaveCount(1);
    await expect(card.locator(`.family-row.match[data-id="${fam.children[1]}"]`)).toBeVisible();
    await expect(card.locator(`.family-row.dim[data-id="${fam.children[0]}"]`)).toBeVisible();
    await page.locator("#filter").fill("");

    // Select mode: the chip still opens the list; rows have no checkbox and pick nothing.
    await page.locator("#selectBtn").click();
    await chip.click();
    await expect(rows).toHaveCount(2);
    await expect(card.locator(".family-row .card-pick, .family-row .card-arch")).toHaveCount(0);
    await rows.nth(0).click();
    await expect(page.locator("#selectCount")).toHaveText("0 selected");
    await expect(page).toHaveURL(/#\/sessions$/);
    await page.locator("#selectDoneBtn").click();

    // A row opens its delegate.
    await card.locator(`.family-row[data-id="${fam.children[1]}"]`).click();
    await expect(page).toHaveURL(new RegExp(`#/s/${fam.children[1]}$`));

    // A delegate that waits on the user opens its family and marks the parent.
    waitingFam = await seedFamily(chi, { tag: "Waits", waiting: true });
    await page.locator("#allTile").click();
    // The list now starts under the top bar, where the tile was: move the pointer off it, or the order
    // drawn under it holds (lists_view.js listOrder) and the waiting family seeded just now lands last.
    // Onto the list's head, not a viewport corner: this worker's chi is shared, and with ~25 cards from
    // earlier tests the list reaches the viewport's bottom (its -14px margin puts its left edge at x=2).
    await page.locator("#count").hover();
    expect(await page.evaluate(() => document.querySelector("#allList").matches(":hover")),
      "the pointer is still over #allList: its order stays held").toBe(false);
    const waitingCard = page.locator(`#allList .card[data-id="${waitingFam.parent}"]`);
    await expect(waitingCard).toHaveClass(/\bwaiting\b/);
    // Open (a member waits), the chip is just the count: the rows carry the marks, no status dots.
    const waitingChip = waitingCard.locator(".family-chip");
    await expect(waitingChip).toHaveAttribute("aria-expanded", "true");
    await expect(waitingChip).toHaveText("▸2 delegates");
    await expect(waitingCard.locator(`.family-row[data-id="${waitingFam.children[1]}"] .attn`)).toHaveText("question");
    await expect(waitingCard.locator(".dot")).toHaveCount(0);
    // Waiting families sort first.
    await expect(page.locator("#allList .card[data-id]").first()).toHaveAttribute("data-id", waitingFam.parent);
    // Folded, it carries the counts.
    await waitingChip.click();
    await expect(waitingChip).toHaveAttribute("aria-expanded", "false");
    await expect(waitingCard.locator(".family-chip.waiting")).toContainText("2 delegates · 1 live · 1 waiting");
    await waitingChip.click();
    await expect(waitingChip).toHaveAttribute("aria-expanded", "true");
    // In the strip too: the waiting family's card first, warn chip, its popover row says what for.
    // The pressed sessions pill (the strip shown) goes back to the chat.
    await expect(page.locator("#stripStatus")).toHaveAttribute("aria-pressed", "true");
    await page.locator("#stripStatus").click();
    await expect(page).not.toHaveURL(/#\/sessions$/);
    const waitingStrip = page.locator(`#topStrip .card[data-id="${waitingFam.parent}"]`);
    await expect(page.locator("#topStrip .card[data-id]").first()).toHaveAttribute("data-id", waitingFam.parent);
    await expect(waitingStrip).toHaveClass(/\bwaiting\b/);
    await waitingStrip.locator(".family-chip.waiting").click();
    await expect(page.locator(`#familyPop .family-row[data-id="${waitingFam.children[1]}"] .attn`)).toHaveText("question");
    await page.keyboard.press("Escape");
  } finally {
    fam.remove();
    waitingFam?.remove();
  }
});

test("the info bar: a click on the id copies the full id; Delete in ⋯ shows one sheet naming the stopped delegate that goes, and its button deletes both with no browser dialog", async ({ page, script, chi }) => {
  // A leftover confirm() or alert() fails the test (Playwright would dismiss it unseen).
  page.on("dialog", (dialog) => { throw new Error(`unexpected dialog: ${dialog.type()} ${dialog.message()}`); });
  script("plain");
  await send(page, "Say pong");
  await turnEnded(page, 1);
  const id = page.url().match(/#\/s\/([0-9a-f-]+)$/)[1];
  const stripCard = page.locator(`#topStrip .card[data-id="${id}"]`);
  await expect(stripCard).toBeVisible();
  const kid = seedDelegate(chi, id, { tag: "Sheet" });

  // What the id hands the clipboard (headless Chromium's own clipboard
  // needs a permission grant and focus).
  await page.evaluate(() => {
    window.__copied = [];
    navigator.clipboard.writeText = async (text) => { window.__copied.push(text); };
  });
  const idChip = page.locator("#infoBar .id");
  await expect(idChip).toHaveText(id.slice(0, 8));
  await idChip.click();
  await expect(page.locator("#toast")).toContainText("Session id copied");
  expect(await page.evaluate(() => window.__copied)).toEqual([id]);

  // Delete is ⋯'s alone (never on the row): the panel turns into the sheet.
  expect(await barItemOnRow(page, "delete")).toBe(false);
  await clickBarItem(page, "delete");
  const sheet = page.locator("#moreSheet .delete-sheet");
  await expect(sheet.locator(".ds-title")).toContainText(`Delete ${id.slice(0, 8)}`);
  const goes = sheet.locator('.ds-group[data-group="goes"]');
  await expect(goes).toContainText("1 stopped delegate");
  await expect(goes).toContainText(kid.id.slice(0, 8));
  const button = sheet.locator('[data-act="del:this"]');
  await expect(button).toHaveText("Delete · 2 sessions");
  // Drawn after the plan was read, so the tap that opened it is long done:
  // it stayed open (no click-outside close inside More's click).
  await expect(sheet).toBeVisible();

  const deleted = page.waitForResponse((res) => res.url().includes(id) && res.request().method() === "DELETE");
  await button.click();
  const answer = await (await deleted).json();
  expect(answer.deleted.sort()).toEqual([id, kid.id].sort());
  await expect(page.locator("#toast")).toContainText(`Deleted ${id.slice(0, 8)} and 1 delegate`);
  expect(fs.existsSync(path.join(chi.dirs.state, "samagotchi", "sessions", `${kid.id}.json`))).toBe(false);
  await expect(stripCard).toHaveCount(0);
  await expect(page).not.toHaveURL(new RegExp(id));
  // The start page: no bar, and ⋯'s menu closed with it.
  await expect(page.locator("#infoBar")).toBeHidden();
  await expect(page.locator("#moreSheet")).toBeHidden();
  await expect(page.locator("#actionBtn")).toHaveText("Start");
});

test("delete on a chain's newest link asks in the ⋯ panel; Delete this link brings the previous link back to the lists, not started", async ({ page, script }) => {
  script("plain");
  await send(page, "Chain day one");
  await turnEnded(page, 1);
  const first = page.url().match(/#\/s\/([0-9a-f-]+)$/)[1];
  await page.locator("#infoContinueBtn").click();
  await expect(page).not.toHaveURL(new RegExp(`#/s/${first}$`));
  const second = page.url().match(/#\/s\/([0-9a-f-]+)$/)[1];
  await expect(page.locator(`#topStrip .card[data-id="${first}"]`)).toHaveCount(0);

  // No browser confirm: the panel itself turns into the choices.
  page.on("dialog", (dialog) => { throw new Error(`unexpected dialog: ${dialog.message()}`); });
  await clickBarItem(page, "delete");
  const sheet = page.locator("#moreSheet .delete-sheet");
  await expect(sheet.locator(".ds-title")).toContainText(`Delete ${second.slice(0, 8)}`);
  await expect(sheet.locator(".ds-sub")).toHaveText("It is link 2 of 2 of its chain. This can't be undone.");
  const mine = sheet.locator('[data-act="del:this"]');
  await expect(mine).toContainText(`Undoes the continue: ${first.slice(0, 8)} comes back to the lists (not started)`);
  await expect(sheet.locator('[data-act="del:chain"]')).toContainText("Delete the whole chain · 2 sessions");
  // ‹ More goes back to the panel's list, Delete asks again.
  await sheet.locator('[data-act="del:back"]').click();
  await expect(page.locator("#moreSheet .more-act.delete")).toBeVisible();
  await page.locator("#moreSheet .more-act.delete").click();

  const deleted = page.waitForResponse((res) => res.url().includes(second) && res.request().method() === "DELETE");
  await page.locator('#moreSheet [data-act="del:this"]').click();
  const answer = await (await deleted).json();
  expect(answer.unarchived).toEqual([first]);
  await expect(page.locator("#toast")).toContainText(`Deleted ${second.slice(0, 8)}. ${first.slice(0, 8)} is back`);
  // The previous link is in the strip again, and the deleted one is gone.
  await expect(page.locator(`#topStrip .card[data-id="${first}"]`)).toBeVisible();
  await expect(page.locator(`#topStrip .card[data-id="${second}"]`)).toHaveCount(0);
  await expect(page).not.toHaveURL(new RegExp(second));
  await page.locator("#toast").getByRole("button", { name: `Open ${first.slice(0, 8)}` }).click();
  await expect(page).toHaveURL(new RegExp(`#/s/${first}$`));
  await expect(page.locator("#infoArchiveBtn")).not.toHaveText(/unarchive/i);
});

test("the start page's ⚙ panel and 🧰 list start the new session under the thinking, strategy and kit picked; they are not kept for the next one", async ({ page, script }) => {
  script("plain");
  const gear = page.locator("#settingsNew");
  const chip = page.locator("#llmContextNew");
  const think = page.locator("#thinkingNew");
  await expect(gear).toBeVisible();
  await expect(chip).toBeHidden();
  await expect(think).toBeHidden();
  await gear.click();
  const pop = page.locator("#startSettingsPopover");
  await expect(pop.locator(".sset-seg [aria-pressed=true]").first()).toBeFocused();
  // A budget chi wouldn't take is said under the fields; an edit clears it.
  await pop.getByRole("button", { name: /Apply, budget and cut/ }).click();
  await pop.locator('input[name="budget"]').fill("12");
  await pop.locator(".llmctx-set").click();
  await expect(pop.locator(".sset-ctx-form .ctx-pop-error")).toContainText("A budget is a number of tokens");
  await pop.locator('input[name="budget"]').fill("");
  await expect(pop.locator(".sset-ctx-form .ctx-pop-error")).toBeHidden();
  // A pick applies at once; the panel stays open.
  await pop.getByRole("group", { name: "Context" }).getByRole("button", { name: "stale", exact: true }).click();
  await pop.getByRole("group", { name: "Thinking" }).getByRole("button", { name: "low", exact: true }).click();
  await expect(pop).toBeVisible();
  await expect(chip).toHaveText("ctx stale");
  await expect(think).toHaveText("think low");
  await page.keyboard.press("Escape");
  await expect(pop).toBeHidden();
  await expect(gear).toBeFocused();
  // 🧰: without toolkit.suggest on no Auto row, the default checked; a pick closes the list.
  const kits = page.locator("#toolkitBtn");
  const kitList = page.locator("#startToolkitPopover");
  await kits.click();
  await expect(kitList.locator(".st-row[aria-pressed=true]")).toContainText("lean");
  await expect(kitList.locator(".st-row[aria-pressed=true]")).toBeFocused();
  await page.keyboard.press("ArrowUp");
  await page.keyboard.press("Enter");
  await expect(kitList).toBeHidden();
  await expect(kits).toBeFocused();
  await expect(page.locator("#toolkitNew")).toHaveText("tools: full");
  const created = page.waitForRequest((r) => r.url().endsWith("/api/sessions") && r.method() === "POST");

  await send(page, "Say pong");
  expect((await created).postDataJSON()).toMatchObject({ thinking: "low", llm_context: { strategy: "stale" },
                                                         toolkit: "full" });
  await turnEnded(page, 1);
  await expect(chip).toBeHidden();
  await expect(gear).toBeHidden();
  await expect(kits).toBeHidden();
  await expect(page.locator("#infoBar .settings-chip")).toHaveText("⚙ think low · ctx stale");
  await expect(page.locator("#infoBar .settings-chip")).toHaveClass(/\bown\b/);
  // 🧰 after ⚙: the session's kit, not the default one (GET /api/sessions/:id's toolkit_default).
  await expect(page.locator("#infoBar .settings-chip + .model-name + .tools-chip")).toHaveText("🧰 full");

  await page.locator("#newBtn").click();
  await expect(gear).toBeVisible();
  await expect(chip).toBeHidden();
  await expect(page.locator("#toolkitNew")).toBeHidden();
  await expect(page).not.toHaveURL(/#\/s\//);

  // Opening a session drops a choice made for a new session.
  await gear.click();
  await pop.getByRole("group", { name: "Context" }).getByRole("button", { name: "stale", exact: true }).click();
  await expect(chip).toHaveText("ctx stale");
  await page.locator("#topStrip .card[data-id]").first().click();
  await expect(page).toHaveURL(/#\/s\//);
  await expect(pop).toBeHidden();
  await page.locator("#newBtn").click();
  await expect(chip).toBeHidden();
});

// The confirm step before a change that restarts the prompt cache (CacheConfirm), one mechanism for /thinking and
// /reasoning-history: the reply asks, its Apply button sends the --yes line. The e2e host is a local chat host and
// plain.json's reply has thinking, so a change to all rewrites the earlier reply (ReasoningHistory.cache_cost).
test("a costly /reasoning-history asks first; the reply's Apply sends it, and the ⚙ chip follows", async ({ page, script }) => {
  script("plain");
  await send(page, "Say pong");
  await turnEnded(page, 1);
  const chip = page.locator("#infoBar .settings-chip");
  await expect(chip).toHaveText("⚙");

  await page.locator("#prompt").fill("/reasoning-history all");
  await page.locator("#actionBtn").click();
  // The warning block (confirm_block.js); not .last(): the --yes reply adds a newer bubble once its button is clicked.
  const asked = page.locator("#history .bubble.command.cache-confirm");
  await expect(asked.locator(".cc-title")).toHaveText("Switch reasoning history to all?");
  await expect(asked.locator(".cc-body")).toHaveText(/^The next turn reads the conversation again from the first changed reply.*Nothing has changed yet\.$/);
  const apply = asked.locator("[data-confirm-line]");
  await expect(apply).toHaveText("Switch reasoning history");
  await expect(chip).toHaveText("⚙");

  await apply.click();
  await expect(apply).toBeDisabled();
  await expect(chip).toHaveText("⚙ reasoning all");
  await expect(page.locator("#history .bubble.command").last()).toContainText("reasoning history: all (session)");
  await page.reload();
  await expect(page.locator("#infoBar .settings-chip")).toHaveText("⚙ reasoning all");
  // The ⚙ panel's Reasoning history row (a chat host's): the own level pressed, default plain.
  await page.locator("#infoBar .settings-chip").click();
  const rh = page.locator("#settingsPopover").getByRole("group", { name: "Reasoning" });
  await expect(rh.locator("[aria-pressed=true]")).toHaveText("all");
  await rh.getByRole("button", { name: "default", exact: true }).click();
  await expect(page.locator("#infoBar .settings-chip")).toHaveText("⚙");
  await expect(rh.locator("[aria-pressed=true]")).toHaveText(/^default \(/);
});

// Asked right after a turn, the question lands in the stage, which still holds that turn (the pointer over it keeps it
// there): its button works there too, sends once, and stays used when the block moves into the history.
test("a confirm drawn in the stage right after a turn applies on its one click", async ({ page, script }) => {
  script("plain");
  await send(page, "Say pong");
  const stage = page.locator("#turnStage");
  await stage.hover();
  await expect(stage).toHaveAttribute("data-phase", "answered");
  await expect(stage).toHaveClass(/\bin-use\b/);
  await page.locator("#prompt").fill("/reasoning-history all");
  await page.locator("#prompt").press("Enter");
  const apply = stage.locator(".bubble.command.cache-confirm [data-confirm-line]");
  await expect(apply).toBeVisible();

  await apply.click();
  await expect(apply).toBeDisabled();
  await expect(page.locator("#infoBar .settings-chip")).toHaveText("⚙ reasoning all");
  await page.mouse.move(0, 0);
  const history = page.locator("#history");
  await expect(history.locator(".turn-timing:not(.live)")).toHaveCount(1);
  await expect(history.locator("[data-confirm-line]")).toBeDisabled();
  await expect(history.locator(".bubble.command", { hasText: "reasoning history: all (session)" })).toHaveCount(1);
});

test("the info bar's ⚙ panel sets the session's own settings through its worker, a tap its field alone, and a reload keeps them", async ({ page, script, chi }) => {
  const listed = path.join(chi.dirs.fake, "models.json");
  fs.writeFileSync(listed, JSON.stringify({
    data: [{ id: "fake-script", reasoning: { supported_efforts: ["max", "high", "low"] } }],
  }));
  try {
    script("plain");
    await page.reload();
    await send(page, "Say pong");
    await turnEnded(page, 1);
    const chip = page.locator("#infoBar .settings-chip");
    await expect(chip).toHaveText("⚙");
    await expect(chip).not.toHaveClass(/\bown\b/);
    // On the default kit (lean here), 🧰 alone; its tooltip names the kit.
    await expect(page.locator("#infoBar .tools-chip")).toHaveText("🧰");
    await expect(page.locator("#infoBar .tools-chip")).toHaveAttribute("title", /^Toolkit: lean \(the default\)/);

    await chip.click();
    const pop = page.locator("#settingsPopover");
    await expect(pop).toBeVisible();
    const ctx = pop.getByRole("group", { name: "Context" });
    await expect(ctx.locator("[aria-pressed=true]")).toHaveText("default (none)");
    // A tap runs its command at once (its reply in the conversation); the panel stays open, and the
    // pressed segment and the chip follow the reply.
    await pop.getByRole("group", { name: "Thinking" }).getByRole("button", { name: "low", exact: true }).click();
    await expect(page.locator("#history .bubble.command").last()).toContainText("thinking: low (session)");
    await expect(chip).toHaveText("⚙ think low");
    await expect(chip).toHaveClass(/\bown\b/);
    await expect(pop).toBeVisible();
    await expect(pop.getByRole("group", { name: "Thinking" }).locator("[aria-pressed=true]")).toHaveText("low");
    await ctx.getByRole("button", { name: "stale + forget", exact: true }).click();
    await expect(page.locator("#history .bubble.command").last()).toContainText("forget_outputs joins the tool list");
    await expect(chip).toHaveText("⚙ think low · ctx stale,forget");
    await expect(ctx.locator("[aria-pressed=true]")).toHaveText("stale + forget");
    await expect(ctx.getByRole("button", { name: "default", exact: true })).toBeVisible();

    // The disclosure's Set sends the apply rule alone: the session's own strategy stays (D2).
    await pop.getByRole("button", { name: /Apply, budget and cut/ }).click();
    await pop.locator('select[name="apply"]').selectOption("turn_end");
    await pop.locator(".llmctx-set").click();
    await expect(page.locator("#history .bubble.command").last()).toContainText("/llm-context apply turn_end");
    await expect(page.locator("#history .bubble.command").last()).toContainText("this session's own: strategy stale, forget; apply turn_end");
    await expect(chip).toHaveText("⚙ think low · ctx stale,forget · apply turn_end");
    await page.keyboard.press("Escape");
    await expect(pop).toBeHidden();
    await page.reload();
    await expect(page.locator("#infoBar .settings-chip")).toHaveText("⚙ think low · ctx stale,forget · apply turn_end");

    // A strategy tap keeps the own apply rule; the Context row's default resets all three.
    await page.locator("#infoBar .settings-chip").click();
    await ctx.getByRole("button", { name: "stale", exact: true }).click();
    await expect(page.locator("#history .bubble.command").last()).toContainText("this session's own: strategy stale; apply turn_end");
    await expect(page.locator("#infoBar .settings-chip")).toHaveText("⚙ think low · ctx stale · apply turn_end");
    await ctx.getByRole("button", { name: "default", exact: true }).click();
    await expect(page.locator("#infoBar .settings-chip")).toHaveText("⚙ think low");
    await expect(ctx.locator("[aria-pressed=true]")).toHaveText("default (none)");

    await page.locator("#prompt").fill("/thinking medium");
    await page.locator("#actionBtn").click();
    await expect(page.locator("#history .bubble.command").last()).toContainText("thinking: medium");
    await chip.click();
    const think = pop.getByRole("group", { name: "Thinking" });
    await expect(think.getByRole("button", { name: "medium → high", exact: true })).toHaveAttribute("aria-pressed", "true");
    await expect(pop).toContainText("This model has no medium: it runs at high, the nearest.");
    await expect(think).toHaveAttribute("aria-describedby", "session-thinking-level-note");
  } finally {
    fs.rmSync(listed, { force: true });
  }
});

// Notifications: the tab says whether it is in front through a stubbed
// visibilityState/hasFocus (window.__setFront), and a stub Notification
// records what would be shown (window.__notes). The page starts behind.
async function withNotificationStub(page) {
  await page.addInitScript(() => {
    window.__visible = false;
    window.__focused = false;
    window.__notes = [];
    Object.defineProperty(document, "visibilityState", { configurable: true, get: () => (window.__visible ? "visible" : "hidden") });
    document.hasFocus = () => window.__focused;
    // The permission outlives a reload, as a browser's does.
    window.Notification = class {
      static get permission() { return sessionStorage.getItem("stub_permission") || "default"; }
      static async requestPermission() { sessionStorage.setItem("stub_permission", "granted"); return "granted"; }
      constructor(title, options = {}) { window.__notes.push({ title, body: options.body, tag: options.tag }); }
      close() {}
    };
    window.__setFront = (front) => {
      window.__visible = front;
      window.__focused = front;
      document.dispatchEvent(new Event("visibilitychange"));
    };
    // Safari's order on a tab switch: visible first, focus later (or no
    // focus event at all inside an already focused window).
    window.__showTab = () => {
      window.__visible = true;
      document.dispatchEvent(new Event("visibilitychange"));
    };
  });
  await page.reload();
}

const notes = (page) => page.evaluate(() => window.__notes);

// One tab, behind, through the bell, a question and a check-in card. The
// variants are the node tests': the badge's rules (the bell off still
// counts, an answered question leaves it, visible clears it) in
// notifications.test.js, the attention kinds and their closing in
// notify.test.js.
test("notifications in one tab: the bell, a question behind (notified, badged, cleared in front, none after a reload), a check-in behind (resolved elsewhere drops the badge)", async ({ page, script }) => {
  await withNotificationStub(page);
  const bell = page.locator("#notifyBtn");
  const id = () => page.url().match(/#\/s\/([0-9a-f-]+)$/)[1];

  await test.step("the bell asks for permission once and stays on across a reload", async () => {
    await expect(bell).toHaveAttribute("data-state", "off");
    await bell.click();
    await expect(bell).toHaveAttribute("data-state", "on");
    await expect(bell).toHaveAttribute("aria-pressed", "true");
    await page.reload();
    await expect(bell).toHaveAttribute("data-state", "on");
  });

  await test.step("a question behind: one notification and a title badge; visible (before focus, Safari's order) clears it; a reload shows none", async () => {
    script("question");
    await send(page, "Read a file of my choice");
    const card = page.locator(`${H} .bubble.question`);
    await expect(card.locator(".question-text")).toHaveText("Which file should I read?");
    await expect.poll(() => notes(page)).toEqual([
      expect.objectContaining({ title: "Read a file of my choice", body: "needs an answer", tag: expect.stringMatching(/:/) }),
    ]);
    await expect(page).toHaveTitle(/^\(1\) .+ · Chi/);
    await page.evaluate(() => window.__showTab());
    await expect(page).not.toHaveTitle(/^\(/);

    // A reload (behind again) with the question still open: old state, no
    // notification, no badge.
    await page.reload();
    await expect(card.locator(".question-text")).toHaveText("Which file should I read?");
    await expect(page.locator("#topStrip .card").first()).toBeVisible();
    await expect(page).not.toHaveTitle(/^\(/);
    expect(await notes(page)).toEqual([]);

    // In front: answering counts nothing.
    await page.evaluate(() => window.__setFront(true));
    await card.locator(".question-option", { hasText: "README.md" }).click();
    await card.locator(".question-submit").click();
    await turnEnded(page, 1);
    expect(await notes(page)).toEqual([]);
    await expect(page).not.toHaveTitle(/^\(/);
  });

  await test.step("a check-in card behind: one 'needs you' notification; resolved from another client, the badge drops while the turn runs", async () => {
    await page.evaluate(() => window.__setFront(false));
    script("check_in");
    await send(page, "Look through the README");
    const card = page.locator(`${HC} > .plugin-card`).filter({ hasText: "3 tool calls, no answer yet" });
    await expect(card).toBeVisible();
    await expect.poll(() => notes(page)).toEqual([
      expect.objectContaining({ body: "needs you", tag: expect.stringMatching(/:card:check-in-/) }),
    ]);
    await expect(page).toHaveTitle(/^\(1\) .+ · Chi/);
    const res = await page.request.post(new URL(`/api/sessions/${id()}/command`, page.url()).href, { data: { line: "/checkin later" } });
    expect(res.ok()).toBe(true);
    await expect(page.locator(`${H} .plugin-card .card-action`)).toHaveCount(0);
    await expect(page).not.toHaveTitle(/^\(/);
    await expect(page.locator("#turnStage .ts-cancel")).toBeVisible();
    await turnEnded(page, 2);
    expect(await notes(page)).toHaveLength(1);
  });

  await test.step("the bell off stays off across a reload", async () => {
    await bell.click();
    await expect(bell).toHaveAttribute("data-state", "off");
    await page.reload();
    await expect(bell).toHaveAttribute("data-state", "off");
  });
});

// Two chi tabs: the one in front tells the other (BroadcastChannel), which
// then neither notifies nor badges; alone behind, it would. The tab behind
// records each "seen" word after its own handler took it (its channel
// wrapped): from then on its hold for that key can't deliver (notify.js
// createNotifyGate marks the key seen; the hold's timing is notify.test.js').
test("two tabs: one in front, the one behind shows no notification and no badge", async ({ page, script }) => {
  await withNotificationStub(page);
  const behind = await page.context().newPage();
  await behind.goto(page.url());
  await behind.addInitScript(() => {
    window.__heard = [];
    const Native = window.BroadcastChannel;
    window.BroadcastChannel = class extends Native {
      set onmessage(handler) {
        super.onmessage = (e) => {
          handler(e);
          if (e.data?.type === "seen") window.__heard.push(...(e.data.keys || []));
        };
      }
      get onmessage() { return super.onmessage; }
    };
  });
  await withNotificationStub(behind);
  await behind.locator("#notifyBtn").click();
  await expect(behind.locator("#notifyBtn")).toHaveAttribute("data-state", "on");
  await page.evaluate(() => window.__setFront(true));

  script("question");
  await send(page, "Read a file of my choice");
  const card = page.locator(`${H} .bubble.question`);
  await expect(card.locator(".question-text")).toHaveText("Which file should I read?");
  // The front tab's word has reached the tab behind's gate: no notification
  // and no badge there, now or after the question closes.
  const qid = await card.getAttribute("data-qid");
  await expect.poll(() => behind.evaluate(() => window.__heard)).toContainEqual(expect.stringContaining(qid));
  expect(await notes(behind)).toEqual([]);
  await expect(behind).not.toHaveTitle(/^\(/);
  await card.locator(".question-option", { hasText: "README.md" }).click();
  await card.locator(".question-submit").click();
  await turnEnded(page, 1);
  expect(await notes(behind)).toEqual([]);
  await behind.close();
});

test("a first turn that fails shows its prompt and why, once live and again after a reload", async ({ page, fakeMode }) => {
  fakeMode("500");
  await send(page, "Say pong");
  const shown = async () => {
    await expect(page.locator("#history > *")).toHaveCount(2);
    await expect(page.locator("#history .bubble.user.failed .user-message")).toHaveText("Say pong");
    await expect(page.locator("#history .bubble.cancel")).toHaveText("✕ turn failed: server error from host main: HTTP 500: boom");
  };
  await shown();
  // Back in the composer, as for a later turn that fails.
  await expect(page.locator("#prompt")).toHaveValue("Say pong");
  await test.step("the failed turn reads the same after a reload", async () => {
    await expectSameAfterReload(page, shown);
  });
  await expect(page.locator("#history .hint")).toHaveCount(0);
});

// A turn that fails after a tool step keeps it (turn_failed's kept_steps):
// no prompt goes back, and its failure line is drawn again after a reload
// from the turn record (SessionMetrics' failure; turn_block.js failedLineHtml).
test("a turn that fails after a tool step keeps its step and its failure line, live and after a reload", async ({ page, script }) => {
  script("failed_after_steps");
  await send(page, "Check the shell");
  const line = "✕ turn failed: server error from host main: HTTP 500: boom; partial progress kept (!rollback restores the pre-turn state)";
  const shown = async () => {
    await expect(page.locator("#history .bubble.cancel")).toHaveText(line);
    await expect(page.locator("#history .bubble.user.failed")).toHaveCount(0);
    await expect(page.locator("#history .turn-work")).toContainText("1 tool call");
  };
  await turnEnded(page, 1);
  await shown();
  await expect(page.locator("#prompt")).toHaveValue("");
  await test.step("the failed turn reads the same after a reload", async () => {
    await expectSameAfterReload(page, ended(1, { answered: false }));
  });
  await shown();
});

// A stream that drops mid-answer (the fake cuts it partway through its second sentence)
// is asked again by the chat loop. Live, the retry's note shows and the step
// is back to "…" (the fake holds each stream 1.5 s): the dropped sentence
// is gone, not left above the new one. The answer reads once, at the end and
// after a reload.
test("a step whose stream drops mid-answer is asked again: the partial goes live, and the answer shows once", async ({ page, script, configExtra }) => {
  // The e2e config has retry.max 0, which turns the ask-again off.
  configExtra("retry:\n  max: 1\n  base_delay: 0.05\n");
  script("stream_drop");
  await send(page, "Answer in one piece");
  // Each live state lasts about a second: checked every frame, not by
  // expect's backoff polling.
  const live = (text, note) => page.waitForFunction(([want, note]) => {
    const step = [...document.querySelectorAll(".gen.live .gen-text")].pop();
    const timing = [...document.querySelectorAll(".turn-timing")].pop();
    return step?.innerText.trim() === want && (!note || timing?.innerText.includes(note));
  }, [text, note], { timeout: 10_000 });
  await live("The first sentence comes.");
  await live("…", "↻ retrying (stream dropped) in 0.1s, 1/1");
  const answer = "The first sentence comes. The whole answer comes in one piece.";
  await turnEnded(page, 1);
  await expect(page.locator("#history .bubble.output")).toHaveText(answer);
  await page.reload();
  await turnEnded(page, 1);
  await expect(page.locator("#history .bubble.output")).toHaveText(answer);
});

test("an agent's message (chi send) and a schedule's prompt are closed rows like a delegate report's, live and after a reload", async ({ page, script }) => {
  script("plain");
  await send(page, "Hello");
  await turnEnded(page, 1);
  const id = page.url().split("/s/")[1];
  const turnUrl = new URL(`/api/sessions/${id}/turn`, page.url()).href;
  const text = `Review the rebase\n${Array.from({ length: 30 }, (_, i) => `line ${i + 1}`).join("\n")}`;
  // As chi send names an agent (agent:<name>): the owner's turn route, the body's client.
  const res = await page.request.post(turnUrl, { data: { prompt: text, client_id: "agent:codex" } });
  expect(res.ok()).toBe(true);
  await turnEnded(page, 2);
  // Each turn's own (by place: an open row says only its size): the schedule's turn below adds a second.
  const rows = page.locator("#history > .answer-fold.agent-row");
  const bubble = page.locator("#history > .bubble.user[data-agent]", { hasText: "Review the rebase" });
  const row = rows.first();
  for (const when of ["live", "reload"]) {
    await expect(rows, when).toHaveCount(1);
    await expect(row, when).toHaveAttribute("aria-expanded", "false");
    await expect(row.locator(".answer-fold-label"), when).toHaveText("agent codex · Review the rebase");
    await expect(bubble, when).toBeHidden();
    await expect(page.locator("#history > .answer-fold.prompt"), when).toHaveCount(0);
    if (when === "live") {
      await row.click();
      await expect(bubble).toBeVisible();
      await row.click();
      await expect(bubble).toBeHidden();
      await page.reload();
      await turnEnded(page, 2);
    }
  }

  // A durable schedule's firing (system:schedule:<id>): the owner didn't type it now, so it starts closed too.
  const scheduled = `Read the CI log for main\n${Array.from({ length: 5 }, (_, i) => `step ${i + 1}`).join("\n")}`;
  const fired = await page.request.post(turnUrl, { data: { prompt: scheduled, client_id: "system:schedule:e2e00001" } });
  expect(fired.ok()).toBe(true);
  await turnEnded(page, 3);
  const schedBubble = page.locator("#history > .bubble.user[data-agent]", { hasText: "Read the CI log for main" });
  const schedRow = rows.nth(1);
  for (const when of ["live", "reload"]) {
    await expect(rows, when).toHaveCount(2);
    await expect(schedRow, when).toHaveAttribute("aria-expanded", "false");
    await expect(schedRow.locator(".answer-fold-label"), when).toHaveText("schedule · Read the CI log for main");
    await expect(schedBubble, when).toBeHidden();
    if (when === "live") {
      await page.reload();
      await turnEnded(page, 3);
    }
  }
  await schedRow.click();
  await expect(schedBubble).toBeVisible();
  await expect(bubble).toBeHidden();
  await expect(page.locator("#history > .answer-fold.prompt")).toHaveCount(0);
});

test("objectives: Check this shows a verdict and leaves the conversation alone", async ({ page, script, chi, configExtra }) => {
  configExtra(FULL_TOOLKIT);
  script("objectives_check");
  fs.rmSync(path.join(chi.dirs.fake, "objectives_check_go"), { force: true });
  await send(page, "Hello");
  await turnEnded(page, 1);
  await page.locator("#prompt").fill("/objectives set Print it");
  await page.locator("#actionBtn").click();
  await expect(page.locator("#objectivesStrip .obj-chip")).toHaveCount(1);
  await expect(page.locator(`${H} .objectives-entry .obj-pill`)).toHaveCount(1);
  // The first turn ran a command before there was a list: it had nothing to move on, so no mark.
  await expect(page.locator(`${H} > .obj-nomove`)).toHaveCount(0);
  await send(page, "Go");
  await turnEnded(page, 2);
  // This one recorded a done move after its command passed: claims done, backed, and the mark has gone.
  await expect(page.locator(`${H} > .obj-moves .obj-state.done`)).toHaveText("claims done");
  await expect(page.locator(`${H} > .obj-moves .obj-unbacked`)).toHaveCount(0);
  await expect(page.locator(`${H} > .obj-nomove`)).toHaveCount(0);
  const id = page.url().split("/s/")[1];
  const messages = async () => (await (await page.request.get(`${chi.baseURL}/api/sessions/${id}`)).json()).messages;
  const before = await messages();
  await page.locator("#objectivesStrip .obj-chip").click();
  const row = page.locator('#objectivesPanel [data-row="O1"]');
  await row.locator('[data-obj-act="check"]').click();
  await expect(row.locator(".obj-check")).toHaveText("Checking…");
  await expect(row.locator('[data-obj-act="check"]')).toBeDisabled();
  fs.writeFileSync(path.join(chi.dirs.fake, "objectives_check_go"), "");
  await expect(row.locator(".obj-check")).toHaveText("Check: confirmed — the record shows it");
  await page.keyboard.press("Escape");
  await expect(page.locator(".plugin-card", { hasText: "O1: confirmed" })).toHaveCount(1);
  // No status moved, nothing went in.
  await expect(page.locator("#objectivesStrip .obj-count")).toHaveText("0/1");
  expect(await messages()).toEqual(before);
  // A reload draws the move's state from the row's saved params.
  await page.reload();
  await turnEnded(page, 2);
  await expect(page.locator("#history > .obj-moves .obj-state.done")).toHaveText("claims done");
  // A turn under the list that runs a command and records no move says so.
  await send(page, "Just print");
  await turnEnded(page, 3);
  await expect(page.locator("#history > .obj-nomove > span")).toHaveText("no move recorded");
  // Its Where are we? (the worker names the tracker): one card, the reading in the list, nothing in the conversation.
  const tracked = await messages();
  await page.locator("#history > .obj-nomove .obj-track-ask").click();
  await expect(page.locator(".plugin-card", { hasText: "O1: done — the run printed it" })).toHaveCount(1);
  await page.locator("#objectivesStrip .obj-chip").click();
  await expect(page.locator('#objectivesPanel [data-row="O1"] .obj-track')).toContainText("tracker: done — the run printed it");
  expect(await messages()).toEqual(tracked);
});

test("objectives: a tap edits the list with no message, at once idle and after the turn mid-turn", async ({ page, script }) => {
  script("plain");
  await send(page, "Hello");
  await turnEnded(page, 1);
  await expect(page.locator("#objectivesStrip")).toBeHidden();
  await page.locator("#prompt").fill("/objectives set Two coffees | Stops before checkout");
  await page.locator("#actionBtn").click();
  const chip = (id) => page.locator(`#objectivesStrip .obj-chip[data-id="${id}"]`);
  await expect(chip("O2")).toBeVisible();
  await expect(page.locator(`${H} .objectives-entry .obj-pill`)).toHaveCount(2);
  // Idle: no bubble of its own, the entry says it.
  const commands = await page.locator(`${H} .bubble.command`).count();
  await chip("O1").click();
  await page.locator('#objectivesPanel [data-row="O1"] [data-obj-act="done"]').click();
  await expect(chip("O1")).toHaveClass(/done/);
  // Under the worker's 5 s fallback tick: the edit woke its loop.
  await expect(page.locator(`${H} .objectives-entry.change`)).toHaveText("You marked O1 done", { timeout: 2_500 });
  await expect(page.locator(`${H} .bubble.command`)).toHaveCount(commands);
  await page.keyboard.press("Escape");
  // Mid-turn: the strip has it and says it waits; the entry comes at the end.
  script("mid_turn_command");
  await send(page, "Take a moment");
  await expect(page.locator("#turnStage .ts-cancel")).toBeVisible();
  await chip("O2").click();
  await page.locator('#objectivesPanel [data-row="O2"] [data-obj-act="drop"]').click();
  await expect(page.locator("#objectivesStrip .obj-waiting")).toHaveText("Applies after this turn");
  await expect(chip("O2")).toHaveCount(0);
  await page.keyboard.press("Escape");
  await expect(page.locator(`${H} .objectives-entry.change`)).toHaveCount(1);
  await turnEnded(page, 2);
  await expect(page.locator(`${H} .objectives-entry.change`)).toHaveCount(2);
  await expect(page.locator("#objectivesStrip .obj-waiting")).toHaveCount(0);
  await page.reload();
  await turnEnded(page, 2);
  await expect(chip("O1")).toHaveClass(/done/);
  await expect(chip("O2")).toHaveCount(0);
  await expect(page.locator(`${H} .objectives-entry.change`)).toHaveCount(2);
});

test("a slow ! command shows running at once, survives a reload, and Stop ends it: one bubble is left", async ({ page, script }) => {
  script("plain");
  await send(page, "Say pong");
  await turnEnded(page, 1);
  // Long enough to be cut by the Stop only.
  await page.locator("#prompt").fill("! echo E2E_BEGUN; sleep 100");
  await page.locator("#actionBtn").click();
  const bubble = page.locator(`${H} .bubble.command`);
  const running = page.locator(`${H} .bubble.command.running`);
  await expect(running).toHaveCount(1);
  await expect(running.locator(".command-output")).toHaveText("running…");

  await page.reload();
  await expect(running).toHaveCount(1);
  await expect(running.locator(".command-line")).toHaveText("! echo E2E_BEGUN; sleep 100");
  // One sent meanwhile waits for it, and runs once it is stopped.
  await page.locator("#prompt").fill("! echo E2E_NEXT");
  await page.locator("#actionBtn").click();
  await expect(page.locator(`${H} .bubble.command.queued .command-output`)).toHaveText("queued: runs after this command");

  await running.locator("button.command-stop").click();
  await expect(running).toHaveCount(0);
  await expect(bubble).toHaveCount(2);
  await expect(bubble.nth(0).locator(".command-output")).toContainText(/command stopped by the user after \d+s[\s\S]*E2E_BEGUN/);
  await expect(bubble.nth(1).locator(".command-output")).toContainText("E2E_NEXT");
});

test("a message behind a ! command stays on the page when the session stops, also after a reload, and runs before the next one", async ({ page, script }) => {
  script("plain");
  await send(page, "Say pong");
  await turnEnded(page, 1);
  await page.locator("#prompt").fill("! echo E2E_BEGUN; sleep 100");
  await page.locator("#actionBtn").click();
  await expect(page.locator(`${H} .bubble.command.running`)).toHaveCount(1);
  await send(page, "Run the tests");
  const first = page.locator(`${H} .bubble.user`).filter({ hasText: "Run the tests" });
  await expect(first).toHaveClass(/queued/);

  page.once("dialog", (dialog) => dialog.accept());
  await page.locator("#infoStopBtn").click();
  const waits = "queued: runs when the session starts again";
  await expect(first.locator(".state-badge")).toHaveText(waits);
  await expect(page.locator("#infoStopBtn")).toBeHidden();
  await page.reload();
  await expect(first).toHaveCount(1);
  await expect(first.locator(".state-badge")).toHaveText(waits);
  await expect(first.locator(".state-badge button")).toHaveCount(0);
  // Below the stopped command's line.
  expect(await page.locator("#history > .bubble").evaluateAll((els) => els.slice(-2).map((el) => el.textContent.includes("E2E_BEGUN")))).toEqual([true, false]);

  // The next message wakes a worker: the waiting one runs first, and stays
  // above it. One turn or two: the second goes into the first's while it runs.
  await page.locator("#prompt").fill("And lint");
  await page.locator("#actionBtn").click();
  await expect(first).not.toHaveClass(/queued/);
  await expect(page.locator(`${H} .bubble.user.queued`)).toHaveCount(0);
  await expect(page.locator("#turnStage .ts-cancel")).toBeHidden();
  await page.mouse.move(0, 0);
  const prompts = page.locator("#history > .bubble.user");
  await expect(prompts).toHaveCount(3);
  await expect(prompts).toContainText(["Say pong", "Run the tests", "And lint"]);
});

test("/model X sent mid-turn shows queued, survives a reload, and applies once the turn ends", async ({ page, script }) => {
  script("mid_turn_command");
  await send(page, "Take a moment");
  await expect(page.locator("#turnStage .ts-cancel")).toBeVisible();
  // --yes: a switch on a session with a model reply asks first (it restarts the prompt cache).
  await page.locator("#prompt").fill("/model fake-other --yes");
  await page.locator("#actionBtn").click();
  const bubble = page.locator(`${H} .bubble.command`).filter({ hasText: "/model fake-other" });
  await expect(bubble).toHaveCount(1);
  await expect(bubble).toHaveClass(/queued/);
  await expect(bubble.locator(".command-output")).toHaveText("queued: runs after this turn");
  // Below the running turn's card, not among its rows (the stage's queued slot).
  const queuedSlot = page.locator("#turnStage .ts-queued .bubble.command");
  await expect(queuedSlot).toHaveCount(1);
  // The session's model in the info bar (not the new session's picker).
  const model = page.locator("#infoText .meta .model-name");
  await expect(model).toHaveText(/^fake-script/);

  await page.reload();
  await expect(page.locator("#turnStage .ts-cancel")).toBeVisible();
  await expect(bubble).toHaveCount(1);
  await expect(bubble).toHaveClass(/queued/);
  await expect(queuedSlot).toHaveCount(1);

  await expect(answer(page)).toHaveText("Done after a while.", { timeout: 15_000 });
  await turnEnded(page, 1);
  await expect(bubble).toHaveCount(1);
  await expect(bubble).not.toHaveClass(/queued|failed|busy/);
  await expect(bubble.locator(".command-output")).toContainText("fake-other");
  await expect(model).toHaveText(/^fake-other/);
  // A switch after a model reply leaves its mark under the command's line (ModelSwitchMark).
  await expect(page.locator(`${H} .model-mark`)).toHaveText(/^model: fake-script → fake-other · /);
  // It ran after the turn: its bubble follows the turn's answer and timing
  // line, not where it waited among the turn's rows.
  const after = (sel) => bubble.evaluate((el, s) => {
    const other = [...document.querySelectorAll(s)].at(-1);
    return !!other && !!(other.compareDocumentPosition(el) & Node.DOCUMENT_POSITION_FOLLOWING);
  }, sel);
  await expect.poll(() => after("#history .bubble.output")).toBe(true);
  await expect.poll(() => after("#history .turn-timing:not(.live)")).toBe(true);
  await test.step("the turn reads the same after a reload (but the command's reply)", async () => {
    await expectSameAfterReload(page, ended(1), { allow: ["command-bubble"] });
  });
});

// check-in (after: 3 in the e2e config): the card comes up in the running
// step after the 3rd call; Nudge puts its message into the turn as a nudge
// row of that step, and the model's next step answers it.
test("check-in: the card mid-turn, Nudge makes a nudge row before the answer, live and after a reload", async ({ page, script }) => {
  script("check_in");
  await send(page, "Look through the README");
  const card = page.locator(`${HC} > .plugin-card`).filter({ hasText: "3 tool calls, no answer yet" });
  await expect(card).toBeVisible();
  // Its session card waits on the plugin card: a "needs you" pill (its kind,
  // "card", once made the badge a session card: a 72 px circle).
  const badge = page.locator("#topStrip .card.waiting .attn");
  await expect(badge).toHaveText("needs you");
  expect((await badge.boundingBox()).height).toBeLessThan(24);
  await card.locator(".card-action", { hasText: "Nudge" }).click();
  // The step that answers it has it, before the answer: in the turn's
  // block, in the history since the card docked; the nudge flashes in the
  // stage's trail meanwhile, so it is seen with the block closed.
  const row = page.locator("#history > .turn-work .steer-row");
  await expect(row.locator("summary")).toHaveText("check-in nudged the model");
  const flashed = page.locator("#turnStage .ts-trail-item.steer");
  await expect(flashed).toHaveText("↪ check-in nudged the model");
  await expect(flashed).toBeVisible();
  await turnEnded(page, 1);
  await expect(answer(page)).toHaveText("Found so far: the README is an e2e project file. Nothing is left.");
  await expect(page.locator("#history .bubble.user")).toHaveCount(1);
  await expect(page.locator("#history .plugin-card .card-action")).toHaveCount(0);
  // The card is the echo: no "/checkin nudge" bubble.
  await expect(page.locator("#history .bubble.command")).toHaveCount(0);

  await test.step("the turn reads the same after a reload", async () => {
    await expectSameAfterReload(page, async (p) => {
      await ended(1)(p);
      await expect(p.locator("#history .plugin-card")).toHaveCount(1);
    });
  });
  await expect(page.locator("#history .bubble.user")).toHaveCount(1);
  const reloaded = page.locator("#history .steer-row");
  await expect(reloaded).toHaveCount(1);
  await expect(reloaded.locator("summary")).toHaveText("check-in nudged the model");
  await expect(reloaded.locator(".steer-text")).toContainText("You've made 3 tool calls in this turn");
});

// check-in's card still asking, then an approval asked and answered: live,
// the answered approval sits under its lead-in, check-in's card after it
// (handed off at the end); a reload keeps that order (turn_settle.js, the
// drawing's question events).
test("check-in still asking and an answered approval: a reload keeps the order live left them in", async ({ page, script }) => {
  script("check_in_approval");
  await send(page, "Look through the README, then run the command");
  const approval = page.locator(`${H} .bubble.question.approval`);
  await expect(approval.locator(".approval-what")).toHaveText(APPROVAL_COMMAND);
  await expect(page.locator(`${HC} > .plugin-card`).filter({ hasText: "3 tool calls, no answer yet" })).toHaveCount(1);
  const first = approval.locator(".question-option input").first();
  await first.check();
  await first.press("Enter");
  await expect(answer(page)).toHaveText("The approved command ran.");
  const order = () => page.locator("#history > .bubble.question.approval, #history > .plugin-card")
    .evaluateAll((els) => els.map((el) => (el.matches(".plugin-card") ? "check-in" : "approval")));
  await ended(1)(page);
  expect(await order()).toEqual(["approval", "check-in"]);
  await expectSameAfterReload(page, ended(1));
  expect(await order()).toEqual(["approval", "check-in"]);
});

// loop-guard's thinking watch: the first generation's thinking goes round in
// a 3-sentence cycle (it would stream for ~11 s); loop-guard cuts it with a
// warn notice, the loop asks again (held 3 s), and the retry answers. The
// stage flashes the warn notice while the turn runs, both rows are in the
// DOM (inside the closed cloud); after the hand-off the block has them in
// the cut generation's step.
test("thinking loop: loop-guard cuts it, asks again, answers", async ({ page, script }) => {
  script("thinking_loop");
  await send(page, "How many r letters are in strawberry?");
  const rows = page.locator(`${H} .hook-notice`);
  const cut = rows.filter({ hasText: "thinking repeats itself" });
  const again = rows.filter({ hasText: "↻ cut by loop-guard, asking again (1/1)" });
  await expect(page.locator("#turnStage .ts-trail")).toContainText("thinking repeats itself");
  await expect(cut).toHaveCount(1);
  await expect(again).toHaveCount(1);
  await expect(cut).toContainText("(\"Wait, the count of the letter r in the word might be three,…\", 3 sentences ×3");
  await expect(page.locator("#turnStage .ts-cancel")).toBeVisible();
  await expect(answer(page)).toHaveText("PONG after the cut.");
  await turnEnded(page, 1);
  // Handed off: both rows are the cut generation's, the block's first step.
  const steps = page.locator("#history .turn-work .gen");
  await expect(steps).toHaveCount(2);
  await expect(steps.first().locator(".hook-notice")).toHaveCount(2);
  // Well before the loop's own end (~11 s of streaming, then the 3 s hold):
  // the cut turn takes ~5 s. Timed by the worker (the turn's own seconds),
  // not from the test's start, which adds the worker's spawn and tipped a
  // 9 s wall-clock bound over under load.
  // The list's summary can trail the page's turn end by a moment: polled.
  const id = page.url().match(/#\/s\/([0-9a-f-]+)$/)[1];
  const turnSeconds = async () => {
    const list = await (await page.request.get(new URL("/api/sessions", page.url()).href)).json();
    return Number(list.find((s) => s.id === id)?.last_turn?.seconds) || 0;
  };
  await expect.poll(turnSeconds).toBeGreaterThan(0);
  expect(await turnSeconds()).toBeLessThan(9);
});

// A warn card in a step (here the e2e-warn-card test bundle's, at the first
// step's read) stays in sight when that step closes mid-turn: it leaves the
// collapsing step for the block, and after the turn ends it is under the
// block, where a reload puts it, also once the session is stopped.
test("a warn card stays in sight when its step closes mid-turn", async ({ page, script, fakeMode }) => {
  script("warn_card");
  await send(page, "Read the flagged file");
  const card = page.locator(`${H} .plugin-card.warn`).filter({ hasText: "e2e warn card" });
  await expect(card).toHaveCount(1);
  // The next step started: the card's step is closed, the turn still runs
  // (the last step holds 4 s before it answers). In the stage the card sits
  // in the extras, not in its step inside the closed cloud.
  await expect(page.locator("#turnStage .ts-trail")).toContainText("read README.md");
  await expect(page.locator("#turnStage .ts-extras > .plugin-card.warn")).toHaveCount(1);
  await expect(card).toBeVisible({ timeout: 1000 });
  // Still running: Stop turn is up, no final timing line yet.
  await expect(page.locator("#turnStage .ts-cancel")).toBeVisible({ timeout: 1000 });
  await expect(page.locator("#history .turn-timing:not(.live)")).toHaveCount(0);
  await turnEnded(page, 1);
  await expect(card).toBeVisible();
  await expect(page.locator("#history > .plugin-card.warn")).toHaveCount(1);
  // Handed off: the block's steps, the card's step closed, the next one's read in it.
  const steps = page.locator("#history .turn-work .gen");
  await expect(steps.nth(1).locator(".activity-row")).toHaveCount(1);
  await expect(steps.first()).not.toHaveAttribute("open", "");
  // The worker saved it with the session: stopped, a reload still shows it.
  page.once("dialog", (dialog) => dialog.accept());
  const stopped = page.waitForResponse((res) => /\/stop$/.test(res.url()) && res.request().method() === "POST");
  await clickBarItem(page, "stop");
  expect((await stopped).ok()).toBe(true);
  await page.reload();
  await expect(page.locator("#history .bubble.user")).toHaveCount(1);
  await expect(page.locator("#history > .plugin-card.warn").filter({ hasText: "e2e warn card" })).toHaveCount(1);
  // A turn that then fails with nothing kept is no turn: the card stays above
  // its prompt, live and after a reload.
  fakeMode("500");
  await send(page, "Say pong");
  const aboveFailed = async () => {
    await expect(page.locator("#history > .plugin-card.warn ~ .bubble.user.failed")).toHaveCount(1);
    await expect(page.locator("#history > .bubble.user.failed ~ .plugin-card.warn")).toHaveCount(0);
  };
  await aboveFailed();
  await page.reload();
  await aboveFailed();
});

// A wake is a turn on the page as it is in the count: a card shown before it
// goes above the turn after the card, the note after that. The variants are
// unit specs.
test("a finished task's wake opens a turn: after a reload an earlier card keeps its place above the later turns", async ({ page, script }) => {
  script("warn_card");
  await send(page, "Read the flagged file");
  await turnEnded(page, 1);
  script("task_wake");
  await send(page, "Start a task");
  const wakeNote = (p) => p.locator("#history > .bubble.note.turn-start");
  const checkWakeNoteFold = async (p) => {
    const note = wakeNote(p);
    await expect(note).toHaveCount(1);
    await expect(note).toBeHidden();
    const row = note.locator("xpath=preceding-sibling::*[1]");
    await expect(row).toHaveClass(/quiet-notes/);
    await expect(row).toHaveAttribute("aria-expanded", "false");
  };
  await expect(wakeNote(page)).toHaveCount(1);
  await turnEnded(page, 3);
  await checkWakeNoteFold(page);
  await test.step("the turns read the same after a reload", async () => {
    await expectSameAfterReload(page, async (p) => {
      await ended(3)(p);
      await checkWakeNoteFold(p);
    });
  });
  const order = () => page.locator("#history > :is(.bubble.user, .plugin-card.warn, .bubble.note.turn-start)").evaluateAll((els) => els.map((el) => (
    el.matches(".plugin-card") ? "card" : el.matches(".note") ? "note" : el.textContent.trim())));
  await expect.poll(order).toEqual(["Read the flagged file", "card", "Start a task", "note"]);
});

// A peer through its mailbox (claude-peer, docs/peers.md): two Claude Code
// sessions announce themselves (chi peer announce, the start hook), /claude
// pair lists them in a card and the session waits (the waiting chip), a
// row's Pair pairs it and the chip turns paired; a send to it (its inbox
// socket is this test's), a waking
// answer and a held follow-up, the answer a closed row (name, verdict,
// summary, length) that a tap opens and a reload keeps opened, the send's
// pill jumping to it open, the chip's list saying what chi did with it
// ("held · off"), then Unpair from the chip: one tap and a confirm, the
// chip goes. One scene for the mechanism; the variants are unit tests.
test("a peer's message through the mailbox: paired from a card's row, its closed row, the pill's jump, the chip's list says held, Unpair", async ({ page, script, chi, configExtra }) => {
  // A delegate's report (a child's 5 s hold) on top of the peer rounds.
  test.setTimeout(90_000);
  chiCli(chi, ["bundle", "install", "claude-peer"]);
  // The paired Claude's inbox: a socket that takes chi's send.
  const socket = `/tmp/e2e-peer-${process.pid}.sock`;
  fs.rmSync(socket, { force: true });
  const inbox = net.createServer((conn) => conn.resume());
  await new Promise((resolve) => inbox.listen(socket, resolve));
  // A second Claude here, so /claude pair lists them instead of pairing at once.
  const other = `/tmp/e2e-peer-${process.pid}-b.sock`;
  fs.rmSync(other, { force: true });
  const otherInbox = net.createServer((conn) => conn.resume());
  await new Promise((resolve) => otherInbox.listen(other, resolve));
  const announce = (session, address) => chiCli(chi, ["peer", "announce", "claude"], {
    input: JSON.stringify({ session_id: session, cwd: chi.dirs.project, source: "startup" }),
    extraEnv: { CLAUDE_CODE_SESSION_ATTENDED: "1", CLAUDE_CODE_SESSION_ID: session, CLAUDE_CODE_MESSAGING_SOCKET: address,
                CLAUDE_PID: String(process.pid) },
  });
  try {
    configExtra(`peer:\n  turns: 1\n${FULL_TOOLKIT}`);
    script("peer_send");
    await send(page, "Say pong");
    await turnEnded(page, 1);
    const id = decodeURIComponent(new URL(page.url()).hash.replace(/^#\/s\//, ""));
    expect(announce("c1aude01-0000-4000-8000-000000000001", socket)).toBe("");
    expect(announce("c1aude02-0000-4000-8000-000000000002", other)).toBe("");
    const chip = page.locator('.ctx-chip.peer[data-name="peer:claude"]');
    await page.locator("#prompt").fill("/claude pair");
    await page.locator("#actionBtn").click();
    const card = page.locator(`${H} .plugin-card`).filter({ hasText: "Claude Code sessions here" });
    await expect(card.locator(".card-row")).toHaveCount(3);
    await expect(chip).toHaveText("Claude · waiting 10 min");
    await card.locator(".card-row").first().getByRole("button", { name: "Pair" }).click();
    await expect(chip).toHaveText("Claude · paired");
    await page.reload();
    await expect(chip).toHaveText("Claude · paired");
    await send(page, "E2E_PEER_SEND phase A");
    await turnEnded(page, 2);

    const text = "1. **The route** misses a 404.\n2. `item_id` isn't checked.";
    const line = chiCli(chi, ["peer", "say", "claude", id, "--wake", "--summary", "validate phase A: VERDICT CHANGES, 2 issues",
                              "-m", text, "--wait", "8"]);
    // Woke chi: the receipt the --wait polls first (PeerReceipts) says how far
    // its wake turn got by then (woke, read, ended): a race with the turn.
    expect(line.trim()).toMatch(/^#1 received · (woke chi|chi is reading it|chi read it \(completed\))$/);
    const bubble = page.locator("#history .bubble.note.peer-answer");
    await expect(bubble).toHaveCount(1);
    await expect(bubble.locator(".note-text")).toHaveText("validate phase A: VERDICT CHANGES, 2 issues");
    await expect(bubble.locator(".peer-text strong")).toHaveText("The route");
    // The wake turn's end is its receipt's own write (after turn_completed):
    // the chip's list says completed live, before any reload or later note.
    await ended(3)(page);
    await chip.click();
    await expect(page.locator("#contextPopover .pp-x-state").nth(0)).toHaveText(/^changes · \S+ · completed$/);
    await page.keyboard.press("Escape");
    // The message woke chi: its turn (the third) ends before the reload
    // check, or a reload could draw it ended while the live page still ran it.
    // Closed live (its arrival) and after the reload (the shape leaves the
    // fold out as view state, so each side checks it here).
    await expectSameAfterReload(page, async (p) => {
      await ended(3)(p);
      await expect(p.locator("#history .bubble.note.peer-answer")).toHaveCount(1);
      await expect(p.locator("#history .answer-fold.peer")).toHaveAttribute("aria-expanded", "false");
      await expect(p.locator("#history .bubble.note.peer-answer")).toBeHidden();
    });
    // Agent-to-agent text starts closed: one row, the summary without its
    // verdict mark, the length of Claude's own text.
    const row = page.locator("#history .answer-fold.peer");
    const parts = () => row.locator(":scope > span").allTextContents();
    await expect(row).toHaveAttribute("aria-expanded", "false");
    await expect(bubble).toBeHidden();
    expect(await parts()).toEqual(["Claude", "changes", "validate phase A: 2 issues", "2 lines"]);
    // The send's pill jumps down to the answer, open (not kept: a reload
    // draws it closed again).
    const pill = page.locator('#history .peer-slot [data-peer-jump="answer"]');
    await expect(pill).toHaveCount(1, { timeout: 20_000 });
    await pill.evaluate((el) => el.click());
    await expect(bubble).toBeVisible();
    await expect(row).toHaveAttribute("aria-expanded", "true");
    await page.reload();
    await expect(row).toHaveAttribute("aria-expanded", "false");
    await expect(bubble).toBeHidden();
    // A tap opens it: Claude's text under the row, which says who, the
    // verdict and the summary (the bubble's own head and summary give way);
    // a reload keeps it opened by hand.
    await row.click();
    await expect(bubble).toBeVisible();
    await expect(bubble.locator(".peer-text strong")).toBeVisible();
    await expect(bubble.locator(".peer-who")).toBeHidden();
    await expect(bubble.locator(".note-text")).toBeHidden();
    await page.reload();
    await expect(row).toHaveAttribute("aria-expanded", "true");
    await expect(bubble).toBeVisible();
    const held = chiCli(chi, ["peer", "say", "claude", id, "--wake", "--summary", "validate phase B",
                              "-m", "The follow-up", "--wait", "8"]);
    expect(held.trim()).toBe("#2 received · held: 1 peer turn in a row (peer.turns) · waits for the user's next message");
    await expect(chip).toHaveText(/^Claude · answered/);
    await chip.click();
    const pop = page.locator("#contextPopover");
    await expect(pop.locator(".pp-x-state").nth(0)).toHaveText("answered · held · peer turns");
    // The send #1 answered: its answer's age, then what chi did with it.
    await expect(pop.locator(".pp-x-state").nth(1)).toHaveText(/^changes · \S+ · completed$/);
    await expect(pop.locator(".pp-x-what").nth(0)).toHaveText("#2 · validate phase B");
    await page.keyboard.press("Escape");

    // A run of agent-to-agent text is one line (agent_runs.js): a peer answer
    // that doesn't wake, a note and a delegate report that wakes a turn with a
    // tool call, after the delegating turn's answer: "1 report · Claude: ok ·
    // 1 call · 1 note", closed, live and after a reload (the turn's steps join
    // it at the hand-off); chi's answer to the report stays open under it.
    await send(page, "E2E_DELEGATE: split it");
    await turnEnded(page, 4);
    chiCli(chi, ["peer", "say", "claude", id, "--nowake", "--summary", "phase C: VERDICT OK", "-m", "Phase C reads right."]);
    chiCli(chi, ["note", "--source", "e2e-inbox", "-m", "an inbox note", id]);
    // (The held #2 and its notice are a line of their own: "Claude answered ·
    // 1 note".) Checked live and after a reload by hand, not by the history's
    // shape: the held notice and #2 swap places on a reload, and a woken
    // report's text drops its "---" (both as before this line).
    const runLine = page.locator("#history > .quiet-notes.agent-line").last();
    for (const when of ["live", "reloaded"]) {
      if (when === "reloaded") await page.reload();
      await ended(5, { timeout: 20_000 })(page);
      await expect(page.locator("#history .bubble.output").last(), when).toHaveText("Noted the report.");
      await expect(runLine.locator(".qn-seg"), when).toHaveText(["1 report", "Claude: ok", "1 call", "1 note"]);
      await expect(page.locator("#history > .turn-work").last(), when).toBeHidden();
      await expect(runLine.locator(".qn-seg[aria-expanded=true]"), when).toHaveCount(0, { timeout: 20_000 });
      await expect(page.locator("#history > .quiet-notes.agent-line"), when).toHaveCount(2, { timeout: 20_000 });
    }
    const report = page.locator('#history > .bubble.user[data-source="delegate_report"]');
    const third = page.locator("#history > .bubble.note.peer-answer").last();
    await expect(report).toBeHidden();
    await expect(third).toBeHidden();
    await expect(page.locator("#history > .bubble.note:not(.peer-answer)").last()).toBeHidden();
    // A tap on Claude's segment shows its row (closed) under the line; a tap
    // on the row opens its text; the report's segment shows the report's row
    // instead, one segment at a time.
    await runLine.getByRole("button", { name: "Claude: ok" }).click();
    const thirdRow = page.locator("#history > .answer-fold.peer.in-line").last();
    await expect(thirdRow).toBeVisible();
    await expect(thirdRow).toHaveAttribute("aria-expanded", "false");
    await thirdRow.click();
    await expect(third.locator(".peer-text")).toHaveText("Phase C reads right.");
    await runLine.getByRole("button", { name: "1 report" }).click();
    await expect(thirdRow).toBeHidden();
    await expect(page.locator("#history > .answer-fold.report-row.in-line")).toBeVisible();
    // A reload draws the line closed; a jump into the answer behind it (every
    // jump goes through history_reveal.js) opens its segment and the answer.
    await page.reload();
    await expect(runLine.locator(".qn-seg[aria-expanded=true]")).toHaveCount(0);
    await expect(third).toBeHidden();
    await third.evaluate(async (el) => (await import("/assets/history_reveal.js")).revealInHistory(el));
    await expect(runLine.getByRole("button", { name: "Claude: ok" })).toHaveAttribute("aria-expanded", "true");
    await expect(third).toBeVisible();
    // The calls segment shows the turn's steps row as it is outside a line
    // (its footprint, one tap deeper); after a reload a working set's step tag
    // jumps into the closed line: the calls segment opens, the row lands.
    const steps = page.locator("#history > .turn-work.in-line");
    await runLine.getByRole("button", { name: "1 call" }).click();
    await expect(steps).toBeVisible();
    await expect(steps.locator("> summary .ws-foot")).toContainText("README.md");
    await expect(steps.locator("> summary .turn-steps")).toHaveText("1 step · 1 tool call");
    await page.reload();
    await expect(runLine.locator(".qn-seg[aria-expanded=true]")).toHaveCount(0);
    await expect(steps).toBeHidden();
    // (The bar folds the set chip away beside the peer's chip: a script click.)
    await page.locator("#infoText .ws-chip").evaluate((el) => el.click());
    await page.locator("#workingSetPopover .ws-row", { hasText: "README.md" }).locator(".ws-step").click();
    await expect(runLine.getByRole("button", { name: "1 call" })).toHaveAttribute("aria-expanded", "true");
    const landed = steps.locator(".activity-row").first();
    await expect(landed).toHaveClass(/ref-flash/);
    await expect(landed).toBeInViewport();

    await chip.click();
    page.once("dialog", (dialog) => dialog.accept());
    await pop.locator('[data-act="unpair"]').click();
    await expect(chip).toHaveCount(0, { timeout: 20_000 });
    const peers = await (await page.request.get(new URL(`/api/sessions/${id}/peers`, page.url()).href)).json();
    expect(peers.peers).toHaveLength(1);
    expect(peers.peers[0]).toEqual(expect.objectContaining({ name: "claude", paired_at: null }));
    expect(peers.peers[0].messages).toEqual(expect.arrayContaining([
      expect.objectContaining({ serial: 1 }), expect.objectContaining({ serial: 2 })
    ]));
  } finally {
    inbox.close();
    otherInbox.close();
    fs.rmSync(socket, { force: true });
    fs.rmSync(other, { force: true });
    chiCli(chi, ["bundle", "uninstall", "claude-peer"]);
  }
});

// The Stop button asks first what the worker still has that the user can
// stop (stop_sheet.js): a background task the turn started is listed at phone
// width as a bottom sheet with its three answers, and "Stop all" runs the
// worker's stop-all step before the stop itself.
test("stop asks about the background task still running: the sheet, then Stop all stops it and the session", async ({ page, script }) => {
  script("stop_sheet");
  await send(page, "Start a background task");
  await turnEnded(page, 1);
  const id = page.url().match(/#\/s\/([0-9a-f-]+)$/)[1];

  // A phone's bar: no swiping, its row status, ctx, speed, ⚙ and ⋯; ⚙'s
  // target is the chip itself, and Stop is behind ⋯.
  await page.setViewportSize({ width: 390, height: 800 });
  await expectNoHorizontalOverflow(page);
  await expect(page.locator("#infoBar .ctx")).toBeVisible();
  await expect(page.locator("#infoBar .id")).toBeHidden();
  await expect(page.locator("#infoBar .meta")).toHaveCSS("overflow-x", "visible");
  const gearIsTop = await page.locator("#infoBar .settings-chip").evaluate((chip) => {
    const box = chip.getBoundingClientRect();
    return chip.contains(document.elementFromPoint(box.left + box.width / 2, box.top + box.height / 2));
  });
  expect(gearIsTop).toBe(true);
  await expect(page.locator("#infoStopBtn")).toBeHidden();
  await page.locator("#infoMoreBtn").click();
  const more = page.locator("#moreSheet");
  await expect(more).toBeVisible();
  await expect(more).toHaveClass(/\bsheet\b/);
  await expect(more.locator(".more-act")).toHaveText(["Continue", "Archive", "Stop", "Delete"]);
  await more.locator('[data-act="go:stop"]').click();
  await expect(more).toBeHidden();

  const sheet = page.locator("#stopSheet");
  await expect(sheet).toBeVisible();
  await expect(sheet.locator(".ss-line")).toHaveCount(1);
  await expect(sheet.locator(".ss-line").first()).toContainText("1 background task");
  await expect(sheet.locator(".ss-line").first()).toContainText("sleep 120");
  await expect(sheet.locator(".ss-acts button")).toHaveText(["Stop all", "Stop session only", "Cancel"]);
  await expect(page.locator("#infoMoreBtn")).toHaveAttribute("aria-expanded", "true");
  await page.screenshot({ path: "tmp/e2e/stop-sheet-phone.png" });

  const held = page.waitForResponse((res) => res.url().endsWith(`/api/sessions/${id}/holds/stop`) && res.status() === 200);
  const stopped = page.waitForResponse((res) => res.url().endsWith(`/api/sessions/${id}/stop`) && res.status() === 200);
  await sheet.locator('[data-act="all"]').click();
  expect((await held).ok()).toBe(true);
  expect((await stopped).ok()).toBe(true);
  await expect(sheet).toBeHidden();
  // The worker is gone: the page says so, and the sheet is not left open.
  await expect(page.locator("#infoStopBtn")).toBeHidden();
});

// Running now (running_now.js): the status chip counts the task a finished
// turn left running and opens the list; its Stop asks, the worker ends the
// task, the row leaves and the chip is a plain "idle" again.
test("the status chip lists the background task still running, and its Stop ends it", async ({ page, script }) => {
  script("stop_sheet");
  await send(page, "Start a background task");
  await turnEnded(page, 1);
  const chip = page.locator("#infoText button.status");
  await expect(chip).toHaveText("idle · 1");
  // Its card too: the worker says it on disk, the session hub reads it.
  const card = page.locator("#topStrip .card[data-id]").first();
  await expect(card.locator(".tasks")).toHaveText("1 task", { timeout: 10_000 });
  await expect(card.locator(".owner")).toHaveText("live");
  await chip.click();
  const list = page.locator("#runningNow");
  await expect(list).toBeVisible();
  const row = list.locator(".rn-row");
  await expect(row).toHaveCount(1);
  await expect(row.locator("b")).toHaveText("sleep 120; echo E2E_TASK_DONE");
  await expect(row.locator("small")).toHaveText("task, started by the model");
  const asked = [];
  page.once("dialog", (dialog) => { asked.push(dialog.message()); return dialog.accept(); });
  await row.getByRole("button", { name: /^Stop / }).click();
  await expect(row).toHaveCount(0);
  expect(asked).toEqual(["Stop task sleep 120; echo E2E_TASK_DONE?"]);
  await expect(list).toContainText("Nothing is running.");
  await expect(chip).toHaveText("idle");
  await expect(card.locator(".tasks")).toHaveCount(0, { timeout: 10_000 });
});

// A `!` command past the limit goes on as a background task: the chip counts
// it without a reload, and the list stops it as your own.
test("a ! command past its time limit moves to a background task: the chip counts it at once, and the list stops it", async ({ page, script, configExtra }) => {
  configExtra("execute:\n  timeout_sec: 3\n");
  script("plain");
  await send(page, "Say pong");
  await turnEnded(page, 1);
  await page.locator("#prompt").fill("! echo E2E_MOVED; sleep 100");
  await page.locator("#actionBtn").click();
  const bubble = page.locator(`${H} .bubble.command`);
  await expect(bubble.locator(".command-output")).toHaveText("running…");
  await expect(bubble.locator(".command-output")).toContainText(
    /Still running at the 3s limit: moved to a background task, not killed\.\s+task_id: \S+\s+chi adds a note here when it ends on its own, while this session runs\.[\s\S]*E2E_MOVED/);
  await expect(bubble.locator("button.command-stop")).toHaveCount(0);

  const chip = page.locator("#infoText button.status");
  await expect(chip).toHaveText("idle · 1");
  await chip.click();
  const row = page.locator("#runningNow .rn-row");
  await expect(row.locator("b")).toHaveText("echo E2E_MOVED; sleep 100");
  await expect(row.locator("small")).toHaveText("task, started by you");
  page.once("dialog", (dialog) => dialog.accept());
  await row.getByRole("button", { name: /^Stop / }).click();
  await expect(row).toHaveCount(0);
  await expect(chip).toHaveText("idle");
});

// A phone's bottom sheet, by touch: a tap outside it only closes it. The +
// button under the dimmed page is not pressed (it would leave the session),
// and the focus is back on what opened the sheet, as after Esc.
test("on a phone a tap outside a sheet only closes it: nothing under it is pressed", async ({ page, chi, script, browser }) => {
  script("plain");
  await send(page, "Say pong");
  await turnEnded(page, 1);
  const context = await browser.newContext({ viewport: { width: 390, height: 800 }, hasTouch: true, isMobile: true });
  const phone = await context.newPage();
  await phone.goto(page.url());
  await expect(phone.locator("#history .bubble.output")).toHaveCount(1);
  await phone.evaluate(() => {
    window.pressed = 0;
    document.querySelector("#newBtn").addEventListener("click", () => { window.pressed += 1; });
  });
  const under = await phone.locator("#newBtn").boundingBox();
  for (const [opener, sheet] of [["#infoMoreBtn", "#moreSheet"], ["#infoText button.status", "#runningNow"]]) {
    await phone.locator(opener).tap();
    await expect(phone.locator(sheet)).toBeVisible();
    await phone.touchscreen.tap(under.x + under.width / 2, under.y + under.height / 2);
    await expect(phone.locator(sheet)).toBeHidden();
    await expect(phone.locator(opener)).toBeFocused();
  }
  expect(await phone.evaluate(() => window.pressed)).toBe(0);
  expect(phone.url()).toBe(page.url());
  // With no sheet the button is a button again.
  await phone.touchscreen.tap(under.x + under.width / 2, under.y + under.height / 2);
  await expect(phone).toHaveURL(`${chi.baseURL}/`);
  await context.close();
});

// A notice marked fallback_for: display (here the e2e-fallback-notice test
// bundle's, after the answer) stands in for the answer's links, which the
// page renders (web.markdown on): it is never drawn, not even for a moment
// in the stage, and a reload doesn't bring it back. A plain notice next to
// it shows.
test("a notice that stands in for the rendered answer isn't shown, live or after a reload", async ({ page, script }) => {
  await page.evaluate(() => {
    window.fallbackSeen = false;
    new MutationObserver(() => {
      if (document.querySelector("#center").textContent.includes("e2e fallback line")) window.fallbackSeen = true;
    }).observe(document.querySelector("#center"), { subtree: true, childList: true, characterData: true });
  });
  script("fallback_notice");
  await send(page, "Name the ticket");
  await turnEnded(page, 1);
  await expect(page.locator("#history .bubble.output a[href='https://example.test/JIRA-1']")).toHaveCount(1);
  await expect(page.locator("#history").getByText("e2e plain line")).toHaveCount(1);
  await expect(page.locator("#center")).not.toContainText("e2e fallback line");
  expect(await page.evaluate(() => window.fallbackSeen)).toBe(false);

  await page.reload();
  await expect(page.locator("#history .bubble.user")).toHaveCount(1);
  await expect(page.locator("#history").getByText("e2e plain line")).toHaveCount(1);
  await expect(page.locator("#center")).not.toContainText("e2e fallback line");
});

// Background items under a turn's answer (quiet_notes.js): the
// e2e-fallback-notice bundle's after-turn line and a context note after it
// fold into one closed row, its items hidden; a tap opens it. After a reload
// the same one closed row, the same words in the same order: the line stays
// right under its turn, above the note (cards_place.js afterTurnEnd). The
// variants are unit specs.
test("a turn's background items fold into one closed notes row; a tap opens it; a reload draws the same row closed", async ({ page, script, chi }) => {
  script("fallback_notice");
  await send(page, "Name the ticket");
  await turnEnded(page, 1);
  await expect(page.locator("#history .bubble.hook-notice").getByText("e2e plain line")).toHaveCount(1);
  const id = decodeURIComponent(new URL(page.url()).hash.replace(/^#\/s\//, ""));
  chiCli(chi, ["note", "--source", "e2e-inbox", "-m", "an inbox note", id]);
  const rows = page.locator("#history > .quiet-notes");
  const row = rows.first();
  const closed = async () => {
    await expect(rows).toHaveCount(1);
    await expect(row).toHaveAttribute("aria-expanded", "false");
    await expect(row.locator(".qn-count")).toHaveText("2 notes");
    await expect(row.locator(".qn-names")).toHaveText("· e2e-fallback-notice, e2e-inbox");
    await expect(page.locator("#history > .bubble.note")).toBeHidden();
    await expect(page.locator("#history > .bubble.hook-notice")).toBeHidden();
  };
  await closed();
  await row.click();
  await expect(row).toHaveAttribute("aria-expanded", "true");
  await expect(page.locator("#history > .bubble.note")).toBeVisible();
  await expect(page.locator("#history > .bubble.hook-notice")).toBeVisible();
  await page.reload();
  await expect(page.locator("#history .bubble.user")).toHaveCount(1);
  await closed();
});

// Refs a plugin attached to the answer (the e2e-answer-refs test bundle's,
// refs only: an answer_display with no display): JIRA-7 pairs with its
// markdown link (the href is its first action's URL), its menu offers both
// actions, the second opens in a new tab; ABC-3 pairs with its plain text.
// Live (the stage hands the bound answer off) and after a reload. The
// pairing may land with the answer_display re-read, after the turn ends.
// Its e2e_ticket row's refs (chi.tool refs:, D8): the title opens the
// first's action, its menu adds the second's, named, its URL on hover.
test("an answer's plugin refs pair with its link and text, a tool row's with its title and menu; actions open in a new tab; live and after a reload", async ({ page, script }) => {
  const recordOpens = () => page.evaluate(() => {
    window.__opened = [];
    window.open = (...args) => { window.__opened.push(args); return null; };
  });
  const check = async () => {
    await recordOpens();
    const link = page.locator('#history .bubble.output a.ref[data-ref-kind="issue"]');
    await expect(link).toHaveText("JIRA-7");
    await expect(link).toHaveAttribute("title", /JIRA-7 Login fails/);
    const plain = page.locator('#history .bubble.output span.ref[data-ref-kind="issue"]');
    await expect(plain).toHaveText("ABC-3");
    await link.hover();
    await page.locator(".ref-more").click();
    await expect(page.getByRole("menuitem")).toHaveText(["Open in Jira", "Jira board"]);
    await page.getByRole("menuitem", { name: "Jira board" }).click();
    await expect(page.locator(".ref-menu")).toHaveCount(0);
    // One action: a plain click opens it (no ▾).
    await plain.click();
    expect(await page.evaluate(() => window.__opened)).toEqual([
      ["https://example.test/board/JIRA-7", "_blank", "noopener,noreferrer"],
      ["https://example.test/ABC-3", "_blank", "noopener,noreferrer"],
    ]);

    // At once: a click's height motion would move the menu opened below.
    await page.locator("#history .turn-work").evaluate((el) => { el.open = true; });
    const step = page.locator("#history .turn-work details.gen").first();
    if (!(await step.evaluate((el) => el.open))) await step.locator("> summary").click();
    const title = page.locator('#history .activity-row .activity-params.ref[data-ref-kind="issue"]');
    await expect(title).toHaveText('id="JIRA-7"');
    await recordOpens();
    await title.click();
    await title.hover();
    await page.locator(".ref-more").click();
    await expect(page.getByRole("menuitem")).toHaveText(["Open in Jira", "PR #42 · Open on GitHub"]);
    await expect(page.getByRole("menuitem", { name: "PR #42 · Open on GitHub" })).toHaveAttribute("title", "https://example.test/pull/42");
    await page.getByRole("menuitem", { name: "PR #42 · Open on GitHub" }).click();
    expect(await page.evaluate(() => window.__opened)).toEqual([
      ["https://example.test/JIRA-7", "_blank", "noopener,noreferrer"],
      ["https://example.test/pull/42", "_blank", "noopener,noreferrer"],
    ]);
  };
  script("answer_refs");
  await send(page, "Name the tickets");
  await turnEnded(page, 1);
  await check();
  await page.reload();
  await turnEnded(page, 1);
  await check();
});

// A bundle's block renderer (support/bundles/e2e-block-renderer) draws in the
// sandboxed frame: the answer's block shows as an <img> with a data: URL, live
// and after a reload (a <title> holds the source's first line, so the picture
// is this block's), its source stays in the DOM hidden and the toggle shows it,
// the zoom works by keyboard, the renderer's one node selects in the viewer;
// a block the renderer throws on stays source with its line, and a language no
// bundle draws is left alone.
test("a bundle's block renderer draws a fenced block in the answer, live and after a reload", async ({ page, script }) => {
  const check = async () => {
    const output = page.locator("#history .bubble.output").last();
    const img = output.locator("figure.block-drawn img");
    await expect(img).toHaveCount(1);
    const src = await img.getAttribute("src");
    expect(src.startsWith("data:image/svg+xml")).toBe(true);
    expect(decodeURIComponent(src)).toContain("<title>first line</title>");
    await expect(img).toHaveJSProperty("complete", true);
    expect(await img.evaluate((el) => el.naturalWidth)).toBeGreaterThan(0);
    const [drawn, thrown, other] = await output.locator("pre").all();
    await expect(drawn).toBeHidden();
    await expect(thrown).toBeVisible();
    await expect(thrown).toHaveText(/throw me/);
    // The renderer's own refusal: asked for again once (the script's side
    // answer is the same block, refused), so live and after a reload the line
    // says a fix didn't help, with Ask in chat.
    await expect(output.locator(".block-note")).toHaveAttribute("data-text", "Couldn't draw this e2e-draw block: the fixture throws · a fix didn't help");
    await expect(output.locator(".block-note .block-fix-ask")).toHaveAccessibleName("Ask in chat");
    await expect(other).toBeVisible();
    await output.locator(".block-toggle").click();
    await expect(drawn).toBeVisible();
    await expect(img).toBeHidden();
    await output.locator(".block-toggle").click();
    await expect(drawn).toBeHidden();
    await expect(img).toBeVisible();
    // By keyboard: the picture's name says where its source is, and the zoom
    // button, left of the toggle, shows on its focus and opens the picture
    // viewer on Enter: its + zooms, a mouse drag moves the picture (no native
    // image drag), Esc closes it and gives the focus back.
    await expect(img).toHaveAccessibleName("e2e-draw diagram, its source under the Show the source button");
    const figure = output.locator("figure.block-drawn");
    const toggle = figure.locator(".block-toggle");
    await page.mouse.move(0, 0);
    await expect(toggle).toHaveCSS("opacity", "0");
    await figure.hover();
    await expect(toggle).toHaveCSS("opacity", "1");
    await page.mouse.move(0, 0);
    const zoom = figure.locator(".block-zoom");
    await toggle.focus();
    await page.keyboard.press("Shift+Tab");
    await expect(zoom).toBeFocused();
    await expect(zoom).toHaveCSS("opacity", "1");
    await page.keyboard.press("Enter");
    const viewer = page.getByRole("dialog", { name: "Picture viewer" });
    await expect(viewer).toBeVisible();
    const shown = viewer.locator("img");
    await expect(shown).toHaveAttribute("src", src);
    await expect(viewer.locator(".pv-pic")).not.toHaveClass(/\bwaiting\b/);
    const fitted = await shown.boundingBox();
    await viewer.getByRole("button", { name: "Zoom in" }).click();
    await expect.poll(async () => (await shown.boundingBox()).width).toBeGreaterThan(fitted.width);
    // Zoomed past the screen, so the drag isn't undone by the centring.
    for (let i = 0; i < 6; i++) await viewer.getByRole("button", { name: "Zoom in" }).click();
    const before = await shown.boundingBox();
    const vp = page.viewportSize();
    await page.mouse.move(vp.width / 2, vp.height / 2);
    await page.mouse.down();
    await page.mouse.move(vp.width / 2 - 80, vp.height / 2 - 40, { steps: 4 });
    await page.mouse.up();
    await expect.poll(async () => (await shown.boundingBox()).x).toBeLessThan(before.x - 40);
    await viewer.press("Escape");
    await expect(page.locator("#lightbox")).toBeHidden();
    await expect(zoom).toBeFocused();
    // The renderer reports one node (its regions): in the viewer a click on its
    // place selects it and the card names it; Esc clears, a second Esc closes.
    await page.keyboard.press("Enter");
    await expect(viewer.locator(".pv-pic")).not.toHaveClass(/\bwaiting\b/);
    const pic = await shown.boundingBox();
    await page.mouse.click(pic.x + pic.width * 0.25, pic.y + pic.height * 0.5);
    const card = viewer.getByRole("region", { name: "Selected" });
    await expect(card).toBeVisible();
    await expect(card.locator(".pv-sel-label")).toHaveText("First node");
    await expect(viewer.getByRole("button", { name: "node First node, A" })).toHaveAttribute("aria-pressed", "true");
    await viewer.press("Escape");
    await expect(card).toBeHidden();
    await expect(viewer).toBeVisible();
    await viewer.press("Escape");
    await expect(page.locator("#lightbox")).toBeHidden();
  };
  script("block_renderer");
  await send(page, "Draw it");
  await turnEnded(page, 1);
  await check();
  await page.reload();
  await turnEnded(page, 1);
  await check();
});

test("on a phone a diagram opens in the viewer on one tap and the source switch stays faint", async ({ page, script, browser }) => {
  script("block_renderer");
  await send(page, "Draw it");
  await turnEnded(page, 1);
  const context = await browser.newContext({ viewport: { width: 390, height: 844 }, hasTouch: true, isMobile: true });
  try {
    const phone = await context.newPage();
    await phone.goto(page.url());
    const figure = phone.locator("#history .bubble.output").last().locator("figure.block-drawn");
    const img = figure.locator(".block-img");
    const toggle = figure.locator(".block-toggle");
    await expect(img).toHaveCount(1);
    await expect(img).toBeVisible();
    expect(await phone.evaluate(() => matchMedia("(hover:none)").matches)).toBe(true);
    await expect(toggle).toHaveCSS("opacity", "0.5");
    await img.scrollIntoViewIfNeeded();
    const screenshot = path.resolve("tmp/shots/diagram-touch-390.png");
    fs.mkdirSync(path.dirname(screenshot), { recursive: true });
    await phone.screenshot({ path: screenshot });
    await img.tap();
    await expect(phone.getByRole("dialog", { name: "Picture viewer" })).toBeVisible();
  } finally {
    await context.close();
  }
});

// A chi-ui block the server refuses, in the newest answer, is asked for again
// on the side (no turn, no message): the script's side answer is the corrected
// block, so the picks draw with "Drawn after a fix" under them, and the same
// after a reload (the saved answer holds the fix, the stamp marks it).
test("a broken chi-ui block in the newest answer is asked for again and draws, live and after a reload", async ({ page, script }) => {
  const check = async () => {
    const output = page.locator("#history .bubble.output").last();
    await expect(output.locator(".w.picks")).toHaveCount(1);
    await expect(output.locator(".w.picks .wp-opt[aria-pressed=\"true\"]")).toHaveText(["the answer itselfrec"]);
    await expect(output.locator(".block-note.fixed")).toHaveAttribute("data-text", "Drawn after a fix");
    await expect(output.locator(".block-note:not(.fixed)")).toHaveCount(0);
    await expect(page.locator("#history .bubble.user")).toHaveCount(1);
  };
  script("block_fix");
  const turnPosts = [];
  page.on("request", (req) => { if (req.method() === "POST" && /\/turn$/.test(req.url())) turnPosts.push(req.url()); });
  await send(page, "Which store?");
  await turnEnded(page, 1);
  await check();
  expect(turnPosts.length).toBe(1);
  await page.reload();
  await turnEnded(page, 1);
  await check();
});

// A fix that doesn't help (the side answer is refused too): the line leaves
// "asking for a fix…" for "a fix didn't help" with Ask in chat, live and after
// a reload, and Ask in chat puts the sentence in the composer (never sends).
test("a broken chi-ui block whose fix fails says a fix didn't help, and Ask in chat fills the composer", async ({ page, script }) => {
  const note = () => page.locator("#history .bubble.output").last().locator(".block-note:not(.fixed)");
  const check = async () => {
    await expect(note()).toHaveCount(1);
    await expect(note()).toHaveAttribute("data-fix", "nohelp", { timeout: 15_000 });
    await expect(note().locator(".block-fix-ask")).toHaveCount(1);
  };
  script("block_fix_failed");
  await send(page, "Which store?");
  await turnEnded(page, 1);
  await check();
  await page.reload();
  await turnEnded(page, 1);
  await check();
  await page.locator("#prompt").fill("");
  await note().locator(".block-fix-ask").click();
  await expect(page.locator("#prompt")).toHaveValue(/^The chi-ui block in your answer didn't draw/);
  await expect(page.locator("#history .bubble.user")).toHaveCount(1);
});

// A long streamed answer: its block lands in the stage first and the hand-off
// moves it to #history, whose scroller is another, so its watch has to move too.
test("a block in a long streamed answer draws after the stage hands it to the history", async ({ page, script }) => {
  script("block_renderer_long");
  await send(page, "Write a lot");
  await turnEnded(page, 1);
  const pre = page.locator('#history pre[data-lang="e2e-draw"]');
  await expect(pre).toHaveCount(1);
  await pre.evaluate((el) => (el.hidden ? el.previousElementSibling : el).scrollIntoView());
  await expect(page.locator("#history figure.block-drawn img")).toHaveCount(1);
});

// chi-ui blocks (inline_widgets.js) are core's: a walk and a picks draw in
// the answer's shadow roots (Playwright's locators pierce open ones), live and
// after a reload; a case click moves the step; Fill reply puts the picks after
// the draft and sends nothing; the model's markup is text, and the widget's
// words aren't the bubble's text. The variants are inline_widgets.test.js's.
test("a chi-ui walk and picks draw in the answer; a case moves the step; Fill reply fills the composer and never sends", async ({ page, script }) => {
  const check = async () => {
    const output = page.locator("#history .bubble.output").last();
    const pres = output.locator('pre[data-lang="chi-ui"]');
    await expect(pres).toHaveCount(2);
    await expect(output.locator("figure.block-drawn.widget")).toHaveCount(2);
    for (const pre of await pres.all()) await expect(pre).toBeHidden();
    const walk = output.locator(".w.walk");
    await expect(walk.locator(".ww-cell")).toHaveCount(5);
    await expect(walk.locator(".ww-sees")).toContainText('<img src=x onerror="window.pwned=1">');
    expect(await walk.locator("img").count()).toBe(0);
    await walk.getByRole("button", { name: "Next →" }).click();
    await expect(walk.locator(".ww-does")).toHaveText("checks the event id");
    await walk.locator(".ww-case", { hasText: "the id is too old" }).click();
    await expect(walk.locator(".ww-does")).toHaveText("reloads the session");
    await expect(walk.locator(".ww-behind")).toContainText("the stream sends reset");
    await expect(walk.locator(".ww-trail")).toHaveText("path 1 → 2 → 4");
    await expect(walk.locator(".ww-cell.cur")).toContainText("reloads the session");
    // The widget's own words (its count, its button), not the YAML's.
    await expect(walk.locator(".w-count")).toHaveText("step 4 of 5");
    expect(await output.evaluate((el) => /step 4 of 5|Fill reply/.test(el.textContent))).toBe(false);
    expect(await page.evaluate(() => window.pwned)).toBeUndefined();
  };
  script("inline_widgets");
  await send(page, "How does it reconnect?");
  await turnEnded(page, 1);
  await check();
  const turnPosts = [];
  page.on("request", (req) => { if (req.method() === "POST" && /\/turn$/.test(req.url())) turnPosts.push(req.url()); });
  const picks = page.locator("#history .bubble.output").last().locator(".w.picks");
  await expect(picks.locator('.wp-opt[aria-pressed="true"]')).toHaveText(["fix nowrec", "Arec"]);
  await picks.locator(".wp-opt", { hasText: "B" }).click();
  await picks.getByRole("button", { name: "+ note" }).first().click();
  await picks.getByRole("textbox", { name: "Note for 1" }).fill("today");
  await page.locator("#prompt").fill("my draft");
  await picks.getByRole("button", { name: "Fill reply" }).click();
  await expect(page.locator("#prompt")).toHaveValue("my draft\n1: fix now (today) · D4: B");
  await expect(page.locator("#prompt")).toBeFocused();
  await expect(page.locator("#history .bubble.user")).toHaveCount(1);
  expect(turnPosts).toEqual([]);
  await page.locator("#prompt").fill("");
  await page.reload();
  await turnEnded(page, 1);
  await check();
});

// The github-pr bundle's line links (its gh is support/fake_gh.sh): a
// `path:line` in the answer links to that line of the PR the prompt names,
// the Files changed anchor inside a hunk, the file at the PR's head outside.
// The PR's data is fetched off the turn, from its start: the scripted
// answer waits for the fake gh's files call (hold_until) and 1 s more, so it
// comes after the fetch however loaded the machine is.
test("a path:line in the answer links to the PR's line", async ({ page, script }) => {
  script("pr_line_links");
  await send(page, "Review https://github.com/acme/app/pull/42");
  await turnEnded(page, 1);
  // sha256("lib/foo.rb")
  const diff = "diff-47ce87534a4e96112fc42a7ab2170bca8347bb742ced63eedd4f8c260080005f";
  const output = page.locator("#history .bubble.output").last();
  await expect(output.locator(`a[href="https://github.com/acme/app/pull/42/files#${diff}R28"] code`)).toHaveText("lib/foo.rb:28");
  await expect(output.locator('a[href="https://github.com/acme/app/blob/e2ehead/lib/foo.rb#L100"]')).toHaveText("lib/foo.rb:100");
});

// Two PRs of github-pr (the fake gh reads 7 and 8) are one chip, "PRs 2 · …": its list, a row's own popover with a
// way back, and that PR's text.
test("two attached PRs are one chip: its list, a PR's own popover, its text, and back", async ({ page, script, chi }) => {
  script("plain");
  await send(page, "Hi");
  await turnEnded(page, 1);
  const id = decodeURIComponent(new URL(page.url()).hash.replace(/^#\/s\//, ""));
  for (const n of [7, 8]) {
    chiCli(chi, ["context", "add", `https://github.com/acme/app/pull/${n}`, id]);
    // Fetched now, unless its worker's poller is at it (that fetch lands as well).
    try { chiCli(chi, ["context", "refresh", `pr-${n}`, id]); } catch (_) { /* busy: the worker fetches it */ }
  }
  const chip = page.locator('#contextChips .ctx-chip[data-name="group:github-pr"]');
  // The strip reads the sources again on the page's focus.
  await expect(async () => {
    await page.evaluate(() => window.dispatchEvent(new Event("focus")));
    await expect(chip).toHaveText(/^PRs 2 · /, { timeout: 500 });
  }).toPass();
  await expect(page.locator('#contextChips .ctx-chip[data-name^="pr-"]')).toHaveCount(0);
  await chip.click();
  const pop = page.locator("#contextPopover");
  await expect(pop.locator(".ctx-group-row")).toHaveCount(2);
  // pr-8's text may still be on its way (its worker's fetch): the open list follows the strip's next read.
  await expect(async () => {
    await page.evaluate(() => window.dispatchEvent(new Event("focus")));
    await expect(pop.locator('[data-member="pr-8"] .ctx-group-sum')).toHaveText('"Change 8", open, 0 comments, 0 reviews',
                                                                                 { timeout: 500 });
  }).toPass();
  await pop.locator('[data-member="pr-8"]').click();
  await expect(pop.locator("strong")).toHaveText("pr-8");
  await pop.getByRole("button", { name: "view text" }).click();
  await expect(pop.locator(".ctx-pop-text")).toContainText("PR #8: Change 8");
  await pop.getByRole("button", { name: "Back to PRs" }).click();
  await expect(pop.locator(".ctx-group-row")).toHaveCount(2);
  await page.keyboard.press("Escape");
  await expect(pop).toBeHidden();
  await expect(chip).toBeFocused();
});

// A bundle's own chip (ctx.chips, the e2e-chip bundle): a command sets it, :chips_updated brings it to the strip after
// the sources in its warn look; a tap opens its card, and its button runs a command as a card's does: the reply
// shows, no typed line, and the chip follows at once. A reload draws it again.
test("a bundle's chip: set by its command, its card, a button that runs a command and changes the chip", async ({ page, script }) => {
  // A turn first: the page learns the bundle's commands from its worker.
  script("plain");
  await send(page, "Say pong");
  await turnEnded(page, 1);
  await page.locator("#prompt").fill("/e2e-chip");
  await page.locator("#actionBtn").click();
  const chip = page.locator('#contextChips .ctx-chip[data-name="chip:e2e-chip/probe"]');
  await expect(chip).toHaveText("probe · first");
  await expect(chip).toHaveClass(/\bwarn\b/);
  await expect(chip).toHaveAttribute("title", "the e2e chip");
  await chip.click();
  const pop = page.locator("#contextPopover");
  await expect(pop.locator(".ctx-pop-head strong")).toHaveText("probe");
  await expect(pop.locator(".ctx-pop-kind")).toHaveText("e2e-chip");
  await expect(pop.locator(".ctx-plugin-body strong")).toHaveText("e2e");
  await pop.getByRole("button", { name: "Next" }).click();
  await expect(pop).toBeHidden();
  await expect(chip).toHaveText("probe · next");
  await expect(chip).not.toHaveClass(/\bwarn\b/);
  await expect(page.locator("#history .bubble.command", { hasText: "e2e-chip: next" })).toHaveCount(1);
  await expect(page.locator("#history .bubble.user", { hasText: "/e2e-chip next" })).toHaveCount(0);
  await page.reload();
  await expect(chip).toHaveText("probe · next");
});

// /reload NAME --from PATH (hot reload B): a trial from a copy of the bundle's folder answers where it came from,
// and the trial's hook that raises in the next turn shows the failure line with the way back to the version the
// worker started on. The answer also reaches the model as a note from plugins. The copy is the test's own: the
// installed bundle's files are not touched.
test("/reload --from tries a folder: its answer shows, and its failing hook's line says the ways back", async ({ page, script, chi }) => {
  script("plain");
  await send(page, "Say pong");
  await turnEnded(page, 1);
  const trial = fs.mkdtempSync(`${chi.reloadDir}-trial-`);
  try {
    fs.cpSync(chi.reloadDir, trial, { recursive: true });
    const file = path.join(trial, "plugin.rb");
    fs.writeFileSync(file, fs.readFileSync(file, "utf8").replace('"e2e-reload v1" }', '"e2e-reload trial" }\n' +
      '    chi.on(:before_turn) { |_event| raise "e2e trial boom" }'));
    await page.locator("#prompt").fill(`/reload e2e-reload --from ${trial}`);
    await page.locator("#actionBtn").click();
    await expect(page.locator("#history .bubble.command", { hasText: `, a trial from ${trial}; was ` }))
      .toContainText(/e2e-reload@[0-9a-f]{8}, a trial from .*; was [0-9a-f]{8}, the version this worker started on, 1 command, 1 hook/);
    // The model is told too: the answer comes back as a context note from plugins (plan C2).
    await expect(page.locator("#history > .bubble.note", { hasText: "The user reloaded it. `chi self plugins` says what runs now." }))
      .toHaveCount(1);

    await send(page, "Say pong");
    await turnEnded(page, 2);
    await expect(page.locator(".bubble.guardrail-warning", { hasText: "before_turn hook failed (RuntimeError: e2e trial boom)" }))
      .toContainText(/is marked failed: .*\/reload e2e-reload --back.* loads [0-9a-f]{8}.*\/reload e2e-reload.* loads the installed one/);
  } finally {
    fs.rmSync(trial, { recursive: true, force: true });
  }
});

// /reload NAME (hot reload): the --dev bundle's file is rewritten, /reload answers in the page, and the command the
// new version adds is offered by the / list and runs as one word, with no page reload (the command_ran's list).
test("/reload runs a bundle's new version: its answer shows, and its new command is offered and runs", async ({ page, script, chi }) => {
  script("plain");
  await send(page, "Say pong");
  await turnEnded(page, 1);
  const file = path.join(chi.reloadDir, "plugin.rb");
  const before = fs.readFileSync(file, "utf8");
  try {
    fs.writeFileSync(file, before.replace('"e2e-reload v1" }', '"e2e-reload v2" }\n' +
      '    chi.command("/e2e-reloaded", "the second version\'s own command") { |_args, _ctx| "e2e-reloaded v2" }'));
    await page.locator("#prompt").fill("/reload e2e-reload");
    await page.locator("#actionBtn").click();
    await expect(page.locator("#history .bubble.command", { hasText: /e2e-reload reloaded: [0-9a-f]{8} → [0-9a-f]{8}, 2 commands/ }))
      .toHaveCount(1);

    await page.locator("#prompt").fill("/e2e-reloade");
    await expect(page.locator("#commandList .command-option .command-name")).toHaveText(["/e2e-reloaded"]);
    await page.keyboard.press("Enter");
    await expect(page.locator("#prompt")).toHaveValue(/^\/e2e-reloaded\s*$/);
    await page.locator("#actionBtn").click();
    await expect(page.locator("#history .bubble.command", { hasText: "e2e-reloaded v2" })).toHaveCount(1);
    await expect(page.locator("#history .bubble.user", { hasText: "/e2e-reloaded" })).toHaveCount(0);
  } finally {
    fs.writeFileSync(file, before);
  }
});

// The agent's plugin_reload (plan D): its ask opens an approval card for the user (rule plugin-switch, Allow once or
// Deny); after Allow the switch runs when the turn ends, as /reload NAME --to HASH --yes from switch:NAME, and its
// answer starts a wake turn opened by a note from plugins. The --dev copy's file is rewritten first, as in /reload's.
test("the agent's plugin_reload: the user allows it on a card, it loads at the turn's end, and the result wakes the agent", async ({ page, script, chi, configExtra }) => {
  configExtra(FULL_TOOLKIT);
  // The worker starts on the version on disk.
  script("plain");
  await send(page, "Say pong");
  await turnEnded(page, 1);
  const file = path.join(chi.reloadDir, "plugin.rb");
  const before = fs.readFileSync(file, "utf8");
  try {
    fs.writeFileSync(file, before.replace('"e2e-reload v1" }', '"e2e-reload v2" }\n' +
      '    chi.command("/e2e-switched", "the agent\'s version\'s own command") { |_args, _ctx| "e2e-switched v2" }'));
    script("plugin_switch");
    await send(page, "Load the new version");
    const card = page.locator(`${H} .bubble.question.approval`);
    await expect(card).toContainText("e2e-reload (the installed version)");
    await expect(card).toContainText("plugin-switch");
    // Allow once only: no session-wide allow for a plugin switch (Deny is the card's own way out).
    await expect(card.locator(".question-option")).toHaveText([/Allow once/]);
    await card.locator(".question-option input").first().check();
    await card.locator(".question-option input").first().press("Enter");
    await expect(card.locator(".question-result")).toContainText("Allow");
    // The turn, then the wake turn the switch's answer starts.
    await turnEnded(page, 3);
    // The worker's own line, labelled as the switch's, and the answer of the version the card showed.
    const ran = page.locator("#history .bubble.command", { hasText: "plugin switch> /reload e2e-reload --to " });
    await expect(ran).toHaveCount(1);
    await expect(ran).toContainText(/e2e-reload@[0-9a-f]{8} .*; was [0-9a-f]{8}, the version this worker started on, 2 commands/);
    await expect(page.locator("#history > .bubble.note.turn-start")).toHaveCount(1);
    await expect(answer(page)).toHaveText("The new version runs now.");
    // What loaded is the agent's version: its command runs.
    await page.locator("#prompt").fill("/e2e-switched");
    await page.locator("#actionBtn").click();
    await expect(page.locator("#history .bubble.command", { hasText: "e2e-switched v2" })).toHaveCount(1);
  } finally {
    fs.writeFileSync(file, before);
  }
});

// A 1×1 PNG: an image prompt runs as its own next turn (steering merges
// text only), so B queues behind A.
const PNG_1PX = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==";

// The composer's image button opens the file picker; the picked images are
// chips, a file that isn't an image stays out with a toast, × drops a chip,
// and the rest go with the message (a thumbnail in its bubble).
test("the image button: picked images are chips, a non-image stays out with a toast, × drops one, the rest go with the message", async ({ page, script }) => {
  script("plain");
  const png = (name) => ({ name, mimeType: "image/png", buffer: Buffer.from(PNG_1PX, "base64") });
  await expect(page.locator("#attachBtn")).toBeVisible();
  const chooser = page.waitForEvent("filechooser");
  await page.locator("#attachBtn").click();
  await (await chooser).setFiles([png("one.png"), png("two.png"), { name: "notes.txt", mimeType: "text/plain", buffer: Buffer.from("hi") }]);
  await expect(page.locator("#chips .chip-name")).toHaveText(["one.png", "two.png"]);
  await expect(page.locator("#toast")).toContainText("1 file not added: not an image");
  await page.locator("#chips .chip-remove").first().click();
  await expect(page.locator("#chips .chip-name")).toHaveText(["two.png"]);
  await send(page, "Say pong");
  await expect(page.locator(`${H} .bubble.user`).last().locator("img.thumb")).toHaveCount(1);
  await expect(answer(page)).toHaveText("PONG from the fake model. It streams word by word. Then the turn ends.");
  await turnEnded(page, 1);
  await expect(page.locator("#chips")).toBeHidden();
  // A click on the thumbnail opens it in the picture viewer; Esc closes it.
  await page.locator(`${H} .bubble.user img.thumb`).last().click();
  await expect(page.locator("#lightbox")).toBeVisible();
  await expect(page.getByRole("dialog", { name: "Picture viewer" })).toBeVisible();
  await page.keyboard.press("Escape");
  await expect(page.locator("#lightbox")).toBeHidden();
});

// A's turn-end re-read (?tail=1) lands after B started: B keeps its own
// live line ("turn 2", ticking), A's line and answer are A's, and a reload
// draws the same two lines. B followed A at once: no gap divider; a reload
// whose turn A happened 40 minutes earlier (its stamps and record moved
// back) draws one, above B's prompt.
test("a queued turn keeps its own live timing line when the turn before it re-reads late", async ({ page, script }) => {
  script("queued");
  let release;
  const released = new Promise((resolve) => { release = resolve; });
  let held = 0;
  await page.route(/\/api\/sessions\/[^/?]+\?tail=1/, async (route) => {
    if (held++ > 0) return route.continue();
    const response = await route.fetch();
    await released;
    await route.fulfill({ response });
  });
  await send(page, "Say first");
  await expect(page.locator(`${H} .turn-timing.live`)).toHaveText(LIVE_LINE(1));
  // B: an image dropped into the composer, sent while A runs.
  await page.evaluate((b64) => {
    const bytes = Uint8Array.from(atob(b64), (c) => c.charCodeAt(0));
    const dt = new DataTransfer();
    dt.items.add(new File([bytes], "dot.png", { type: "image/png" }));
    document.querySelector("#composer").dispatchEvent(new DragEvent("drop", { dataTransfer: dt, bubbles: true, cancelable: true }));
  }, PNG_1PX);
  await expect(page.locator("#chips .chip")).toHaveCount(1);
  await send(page, "QUEUED-B what is in this image?");
  // B started (its live line is there, A's finished) while A's re-read is held.
  const lines = page.locator(`${H} .turn-timing`);
  const live = page.locator(`${H} .turn-timing.live`);
  await expect(lines).toHaveCount(2);
  await expect(live).toHaveCount(1);
  release();
  // A's re-read landed: its answer is the rendered markdown.
  await expect(page.locator(`${H} .bubble.output strong`)).toHaveText("bold");
  await expect(live).toHaveCount(1);
  await expect(live).toHaveText(LIVE_LINE(2));
  await expect(lines.first()).toHaveText(/^turn 1 · /);
  const before = await live.textContent();
  await expect.poll(() => live.textContent(), { timeout: 3000 }).not.toBe(before);
  await expect(live).toHaveText(LIVE_LINE(2));
  // B ends: its own line, final.
  await expect(page.locator(`${H} .bubble.output`).last()).toHaveText("Second answer, from the queued turn.", { timeout: 15_000 });
  await turnEnded(page, 2);
  const final = await page.locator("#history .turn-timing").allTextContents();
  expect(final).toHaveLength(2);
  expect(final[0]).toMatch(/^turn 1 · /);
  expect(final[1]).toMatch(/^turn 2 · /);
  await expect(page.locator("#history .time-gap")).toHaveCount(0);
  // The page's full read: GET /api/sessions/<id>, no query.
  await page.route((url) => /^\/api\/sessions\/[^/]+$/.test(url.pathname) && !/\/(summaries|resolve)$/.test(url.pathname) && url.search === "", async (route) => {
    const response = await route.fetch();
    const json = await response.json();
    const earlier = (iso) => new Date(Date.parse(iso) - 40 * 60_000).toISOString();
    const second = json.messages.findIndex((m) => m.role === "user" && /QUEUED-B/.test(m.content));
    json.messages.forEach((m, i) => { if (i < second && m.at) m.at = earlier(m.at); });
    const [first] = json.timing?.turn_records || [];
    if (first?.started_at) first.started_at = earlier(first.started_at);
    await route.fulfill({ response, json });
  });
  await page.reload();
  await turnEnded(page, 2);
  const reloaded = await page.locator("#history .turn-timing").allTextContents();
  expect(reloaded).toHaveLength(2);
  expect(reloaded[0]).toMatch(/^turn 1 · /);
  expect(reloaded[1]).toMatch(/^turn 2 · /);
  const gap = page.locator("#history > .time-gap");
  await expect(gap).toHaveCount(1);
  await expect(gap).toHaveText(/^── .+ · (39|40) min later ──$/);
  expect(await gap.evaluate((el) => el.nextElementSibling?.matches(".bubble.user") && el.nextElementSibling.textContent.includes("QUEUED-B"))).toBe(true);
  await expect(page.locator("#history .bubble.user").first()).toHaveAttribute("title", /^\w{3} \d+ \w{3} \d{4} \d\d:\d\d:\d\d$/);
});

// An iPhone's safe areas (a desktop browser has none, so --safe-* are set by
// hand, as index.html names them): a portrait phone's status bar and home
// indicator, then a landscape one's notch sides. The composer card, a bottom
// sheet and a toast keep clear of the indicator, the top bar of the status
// bar and the notch; nothing scrolls sideways.
test("on a phone the page keeps clear of the notch, the status bar and the home indicator", async ({ page, script, browser }) => {
  script("plain");
  await send(page, "Say pong");
  await turnEnded(page, 1);
  const safe = (vars) => `:root{${Object.entries(vars).map(([k, v]) => `--safe-${k}:${v}px !important`).join(";")}}`;
  const phone = async (viewport, vars) => {
    const context = await browser.newContext({ viewport, hasTouch: true, isMobile: true });
    await context.addInitScript((css) => {
      document.addEventListener("DOMContentLoaded", () => document.head.append(Object.assign(document.createElement("style"), { textContent: css })));
    }, safe(vars));
    return context;
  };
  const portrait = await phone({ width: 390, height: 844 }, { t: 59, b: 34, l: 0, r: 0 });
  try {
    const small = await portrait.newPage();
    await small.goto(page.url());
    await expect(small.locator("#history .bubble.output").last()).toContainText("PONG");
    const bottom = async (sel) => { const b = await small.locator(sel).boundingBox(); return b.y + b.height; };
    expect(await bottom("#dock")).toBeLessThanOrEqual(844 - 34);
    expect((await small.locator("#topBar").boundingBox()).y).toBeGreaterThanOrEqual(59);
    await clickBarItem(small, "settings");
    await expect(small.locator("#settingsPopover")).toBeVisible();
    expect(await bottom("#settingsPopover")).toBeLessThanOrEqual(844 - 42);
    await small.keyboard.press("Escape");
    // Out of a session the toast has no card to sit above: it clears the indicator by 12 px.
    await small.goto(page.url().replace(/#.*$/, ""));
    await small.locator("#attachInput").setInputFiles({ name: "notes.txt", mimeType: "text/plain", buffer: Buffer.from("hi") });
    await expect(small.locator("#toast")).toContainText("not an image");
    expect(await bottom("#toast")).toBeLessThanOrEqual(844 - 46);
    await expectNoHorizontalOverflow(small);
  } finally {
    await portrait.close();
  }
  const landscape = await phone({ width: 932, height: 430 }, { t: 0, b: 21, l: 59, r: 59 });
  try {
    const wide = await landscape.newPage();
    await wide.goto(page.url());
    await expect(wide.locator("#history .bubble.output").last()).toContainText("PONG");
    for (const sel of ["#topBar", "#center"]) {
      const box = await wide.locator(sel).boundingBox();
      expect(box.x, sel).toBeGreaterThanOrEqual(59);
      expect(box.x + box.width, sel).toBeLessThanOrEqual(932 - 59);
    }
    const dock = await wide.locator("#dock").boundingBox();
    expect(dock.y + dock.height).toBeLessThanOrEqual(430 - 21);
    await expectNoHorizontalOverflow(wide);
  } finally {
    await landscape.close();
  }
});

// The open session's stream dropping (a network blip, a phone app coming
// back): the page reconnects from the last event it handled, with no re-read
// of the session, and the reader stays where they were. Cut through a TCP
// proxy in front of chi web (support/cut_proxy.js): every connection the page
// has goes, the hub's too. The "no re-read" holds also because the hub's own
// reconnect (followSelectedSession) and retryResync look at the stream's
// handle being live, which a retry's is while it connects (session_sync.js).
test("a dropped stream picks up where it left off: no re-read, the reader's place kept, the next turn streams", async ({ page, script, chi }) => {
  test.setTimeout(60_000); // five turns
  const proxy = await startCutProxy(Number(new URL(chi.baseURL).port));
  try {
    await page.setViewportSize({ width: 900, height: 560 });
    // The stage's "reconnecting…" (stage_stall.js NET), seen at any moment:
    // a first connect, however slow, is no drop (session_sync.js streamLive).
    await page.addInitScript(() => {
      window.__sawReconnecting = false;
      new MutationObserver(() => {
        if (document.getElementById("turnStage")?.textContent.includes("reconnecting")) window.__sawReconnecting = true;
      }).observe(document, { subtree: true, childList: true, characterData: true });
    });
    await page.goto(`${proxy.baseURL}/`);
    script("long_answer");
    for (const [i, prompt] of ["One long answer", "Another long answer", "A third long answer", "A fourth long answer"].entries()) {
      await send(page, prompt);
      await ended(i + 1)(page);
    }
    const id = page.url().match(/#\/s\/([0-9a-f-]+)$/)[1];
    // The reader at the second turn's prompt, well above the end.
    const target = page.locator("#history .bubble.user").nth(1);
    const place = () => target.evaluate((el) => {
      const h = document.getElementById("history");
      return { offset: Math.round(el.getBoundingClientRect().top - h.getBoundingClientRect().top), gap: h.scrollHeight - h.scrollTop - h.clientHeight };
    });
    // The last turn's follow to the end has eased out (scroll.js easeScrollTo).
    await expect(page.locator("#history[data-following]")).toHaveCount(0);
    await target.evaluate((el) => {
      const h = document.getElementById("history");
      h.scrollTop += el.getBoundingClientRect().top - h.getBoundingClientRect().top - 40;
      el.dataset.e2eKept = "1"; // a re-render would draw a new node without it
    });
    const before = await place();
    expect(before.gap).toBeGreaterThan(200);
    expect(await page.evaluate(() => window.__sawReconnecting), "no reconnecting… on a first connect").toBe(false);

    const reads = [];
    page.on("request", (req) => {
      const url = new URL(req.url());
      if (req.method() === "GET" && url.pathname === `/api/sessions/${id}` && !url.searchParams.has("tail")) reads.push(url.search);
    });
    const reconnect = page.waitForRequest((req) => req.url().includes(`/api/sessions/${id}/stream?from_seq=`));
    expect(proxy.cut()).toBeGreaterThan(0);
    const retry = await reconnect;
    expect(new URL(retry.url()).searchParams.get("from_seq")).toMatch(/^\d+-[0-9A-Za-z]+$/);
    expect(reads, "no re-read of the session").toEqual([]);
    await expect(target).toHaveAttribute("data-e2e-kept", "1");
    expect(await place()).toEqual(before);

    // The reconnected stream carries the next turn.
    await send(page, "One more long answer");
    await ended(5)(page);
    await expect(answer(page)).toContainText("That is all.");
    expect(reads, "still no re-read").toEqual([]);
  } finally {
    await proxy.close();
  }
});

// A worker restarted under a reader mid-history: the dropped stream's retry
// can't resume (another worker: a refusal or a reset), so the page re-reads
// the session and draws it again, and the reader stays on the same turn
// (reader_place.js: P1 on a real re-render).
test("a worker restarted under a reader mid-history: the re-read keeps the same turn in view", async ({ page, script, chi }) => {
  test.setTimeout(60_000); // four turns and a restart
  await page.setViewportSize({ width: 900, height: 560 });
  script("long_answer");
  for (const [i, prompt] of ["One long answer", "Another long answer", "A third long answer", "A fourth long answer"].entries()) {
    await send(page, prompt);
    await ended(i + 1)(page);
  }
  const id = page.url().match(/#\/s\/([0-9a-f-]+)$/)[1];
  await expect(page.locator("#history[data-following]")).toHaveCount(0);
  const target = page.locator("#history .bubble.user").nth(1);
  const offset = () => target.evaluate((el) => {
    const h = document.getElementById("history");
    return Math.round(el.getBoundingClientRect().top - h.getBoundingClientRect().top);
  });
  await target.evaluate((el) => {
    const h = document.getElementById("history");
    h.scrollTop += el.getBoundingClientRect().top - h.getBoundingClientRect().top - 40;
    el.dataset.e2eOld = "1"; // the re-render draws a new node without it
  });
  const before = await offset();
  const gap = await page.evaluate(() => { const h = document.getElementById("history"); return h.scrollHeight - h.scrollTop - h.clientHeight; });
  expect(gap).toBeGreaterThan(200);

  const reread = page.waitForResponse((res) => {
    const url = new URL(res.url());
    return res.request().method() === "GET" && url.pathname === `/api/sessions/${id}` && !url.searchParams.has("tail");
  });
  // A round trip before the restart: the waiter's "response" subscription
  // goes to the browser's side when this process next runs, and chiCli
  // blocks it. With the browser in another process (CI's run-server) the
  // page's re-read, done before the CLI exits, would never be reported.
  await page.evaluate(() => 0);
  chiCli(chi, ["sessions", "restart", id]);
  await reread;
  await expect(page.locator("#history [data-e2e-old]")).toHaveCount(0);
  await expect(target).toContainText("Another long answer");
  await expect.poll(offset).toBe(before);
  expect(await page.evaluate(() => { const h = document.getElementById("history"); return h.scrollHeight - h.scrollTop - h.clientHeight; })).toBeGreaterThan(200);
});

// The fold rows of long answers and a phone's copy buttons land after the
// draw and make the text longer: the view stands at the end of it all, not
// where the end was (reader_place.js holdEnd). Once a page has been still:
// just after a load the stage's eased follow hides it.
test("on a phone a long session opened from another one stands at its end; a reader who scrolls up at once stays there", async ({ page, chi }) => {
  const answer = (words, i) => `${Array.from({ length: 15 }, (_, n) => `${words} ${n + 1}. Enough words that a phone wraps this line at least once.`).join("\n\n")}\n\n\`\`\`ruby\nputs ${i}\n\`\`\``;
  const turns = (words) => [1, 2].map((i) => ({ prompt: `${words} question ${i}`, answer: answer(words, i), at: new Date(Date.now() - (60 - i) * 60_000) }));
  const seeds = [await seedSession(chi, { turns: turns("First") }), await seedSession(chi, { turns: turns("Second") })];
  const gap = () => page.locator("#history").evaluate((h) => h.scrollHeight - h.clientHeight - h.scrollTop);
  const drawn = async ({ id }, words) => {
    await page.evaluate((hash) => { location.hash = hash; }, `#/s/${id}`);
    await expect(page.locator("#history .bubble.output").last()).toContainText(`${words} 15.`);
    await expect(page.locator("#history .answer-fold")).toHaveCount(2);
    await expect(page.locator("#history .code-wrap .copy-btn").last()).toBeVisible();
    await expect(page.locator("#history[data-following]")).toHaveCount(0);
  };
  try {
    await page.setViewportSize({ width: 390, height: 844 });
    await drawn(seeds[0], "First");
    await drawn(seeds[1], "Second");
    await expect.poll(gap).toBeLessThan(2);
    await drawn(seeds[0], "First");
    await expect.poll(gap).toBeLessThan(2);

    await page.mouse.move(195, 300);
    await page.mouse.wheel(0, -400);
    await expect.poll(gap).toBeGreaterThan(300);
    // More text while they read: they are not taken back to the end.
    await page.locator("#history .bubble.output").last().evaluate((el) => {
      el.style.paddingBottom = "150px";
      return new Promise((resolve) => requestAnimationFrame(() => requestAnimationFrame(resolve)));
    });
    expect(await gap()).toBeGreaterThan(400);
  } finally {
    seeds.forEach((seed) => seed.remove());
  }
});

// A broken session (docs/sessions.md, Messages file): its file reads, its
// messages file is shorter than the bytes the file commits (a crash). The
// lists show it with the error look and its words; a tap opens nothing and
// leaves the page where it was; a reload on its address shows the words.
test("a broken session is listed as can't open: file damaged, and a tap shows why instead of opening it", async ({ page, chi }) => {
  const dir = path.join(chi.dirs.state, "samagotchi", "sessions");
  const stamp = Date.now().toString(16);
  const now = new Date().toISOString();
  const line = `${JSON.stringify({ role: "user", content: "broken work" })}\n`;
  const write = (id, fields) => {
    const s = {
      metadata_version: 3, id, mode: "assist", model_name: "fake-script", working_directory: chi.dirs.project,
      created_at: now, updated_at: now, status: "idle", test_run: false, project_root: chi.dirs.project, ...fields,
    };
    const file = path.join(dir, `${id}.json`);
    fs.writeFileSync(`${file}.tmp`, JSON.stringify(s, null, 2));
    fs.renameSync(`${file}.tmp`, file);
  };
  const id = `e2e-broken-${stamp}`;
  const healthy = `e2e-healthy-${stamp}`;
  fs.mkdirSync(path.join(dir, id), { recursive: true });
  fs.writeFileSync(path.join(dir, id, "messages-0badc0de.jsonl"), line.slice(0, -3));
  write(id, { messages_log: { v: 1, file: "messages-0badc0de.jsonl", count: 1, bytes: Buffer.byteLength(line) },
    last_prompt: "broken work", first_preview: "broken work", title: "Broken one" });
  write(healthy, { messages: [{ role: "user", content: "healthy work" }], last_prompt: "healthy work", first_preview: "healthy work" });
  const words = `messages-0badc0de.jsonl holds ${Buffer.byteLength(line) - 3} of its ${Buffer.byteLength(line)} committed bytes`;
  const notice = page.locator("#notice");
  try {
    // The strip: the badge, its words; a tap with another session open leaves it open.
    const badge = page.locator(`#topStrip .card[data-id="${id}"] .error-badge`);
    await expect(badge).toHaveText("can't open: file damaged");
    await expect(badge).toHaveAttribute("title", words);
    await page.locator(`#topStrip .card[data-id="${healthy}"] .preview`).click();
    await expect(page.locator("#history")).toContainText("healthy work");
    await page.locator(`#topStrip .card[data-id="${id}"] .preview`).click();
    await expect(notice).toContainText(`Can't open session ${id.slice(0, 8)}: its file is damaged (${words})`);
    await expect(page).toHaveURL(new RegExp(`#/s/${healthy}$`));
    await expect(page.locator("#history")).toContainText("healthy work");

    // All sessions: the view stays, the words show.
    await page.evaluate(() => { location.hash = "#/sessions"; });
    const allCard = page.locator(`#allList .card[data-id="${id}"]`);
    await expect(allCard.locator(".error-badge")).toHaveText("can't open: file damaged");
    await allCard.locator(".preview").click();
    await expect(page).toHaveURL(/#\/sessions$/);
    await expect(page.locator("#toast")).toContainText(`Can't open session ${id.slice(0, 8)}: its file is damaged (${words})`);

    // Back onto its address (a hash change): the URL goes back to the open session.
    await page.evaluate((target) => { location.hash = `#/s/${target}`; }, id);
    await expect(notice).toContainText(`Can't open session ${id.slice(0, 8)}`);
    await expect(page).not.toHaveURL(new RegExp(`#/s/${id}$`));

    // A reload on its address (a link): its words (the read's 404), not "not found".
    await page.evaluate((target) => { history.replaceState(null, "", `${location.pathname}${location.search}#/s/${target}`); }, id);
    await page.reload();
    await expect(notice).toContainText(`Can't open session ${id.slice(0, 8)}: its file is damaged (${words})`);
  } finally {
    for (const sid of [id, healthy]) {
      fs.rmSync(path.join(dir, `${sid}.json`), { force: true });
      fs.rmSync(path.join(dir, sid), { recursive: true, force: true });
    }
  }
});
