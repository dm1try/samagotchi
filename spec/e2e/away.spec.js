// While you were away (away_view.js; docs/internals/web-frontend.md): the
// one path through the real page and two devices. Its many cases (why it
// starts as one line, what a row says, whose answer counts) are unit tests.
import { test, expect } from "./support/fixtures.js";
import { leaveSince, seedSession } from "./support/env.js";

const minutesAgo = (n) => new Date(Date.now() - n * 60_000);
// The conversation is drawn and at its end.
const atEnd = (page) => expect.poll(() => page.locator("#history").evaluate((el) => el.scrollHeight > el.clientHeight && el.scrollHeight - el.clientHeight - el.scrollTop < 2)).toBe(true);
const LINE = "#away.aw-line .op";
// Where the things the list must not move are: the message box, the cards,
// and the conversation's last line. The list is one draw after the load.
const places = (page) => page.evaluate(() => {
  const top = (selector) => { const el = [...document.querySelectorAll(selector)].at(-1); return el ? Math.round(el.getBoundingClientRect().top) : null; };
  const last = [...document.querySelectorAll("#history .bubble")].at(-1)?.getBoundingClientRect().top ?? null;
  return { box: top("#dock"), cards: top("#topStrip"), last, focus: document.activeElement?.id || "" };
});
// Nothing moved since +before+; the text's place is a fraction of a pixel, so within one.
const expectUnmoved = (page, before) => expect(async () => {
  const { last, ...rest } = await places(page);
  const { last: was, ...others } = before;
  expect(rest).toEqual(others);
  expect(Math.abs(last - was)).toBeLessThanOrEqual(1);
}).toPass({ timeout: 10_000 });
const rows = (page) => page.locator("#away .aw-row").evaluateAll((list) => list.map((row) => row.dataset.id));

test("back after two hours: one list moves nothing, a tap opens the answer, and two devices share what is left", async ({ page, chi, script, browser }) => {
  const paragraphs = (words, n) => Array.from({ length: n }, (_, i) => `${words} ${i + 1}.`).join("\n\n");
  const seeds = [
    await seedSession(chi, { extra: { title: "Import products" }, turns: [{ prompt: "Make the import skip sold-out items.", answer: paragraphs("The import step", 30), at: minutesAgo(125) }] }),
    await seedSession(chi, { extra: { title: "Table plan" }, turns: [{ prompt: "Drag tables", answer: paragraphs("Before", 30), at: minutesAgo(300) }, { prompt: "With a finger too", answer: `You can drag tables now.\n\n${paragraphs("How", 40)}`, at: minutesAgo(40) }] }),
    await seedSession(chi, { live: true, turns: [{ prompt: "Test the readers", answer: "Two are here.", at: minutesAgo(70) }],
                             extra: { title: "Card reader", pending_question: { id: "q-away", kind: "question", question: "Which reader first?", created_at: minutesAgo(65).toISOString() } } }),
  ];
  const [open, finished, asks] = seeds;
  let phone;
  try {
    // The page with no list, and the text left unsent there.
    leaveSince(chi, new Date());
    await page.goto(`${chi.baseURL}/#/s/${open.id}`);
    await expect(page.locator("#history .bubble").last()).toContainText("The import step 30.");
    await page.locator("#prompt").fill("And show a note");
    await expect(page.locator(`#topStrip .card[data-id="${asks.id}"]`)).toBeVisible();
    await page.reload();
    await expect(page.locator("#prompt")).toHaveValue("And show a note");
    await expect(page.locator("#history .bubble").last()).toContainText("The import step 30.");
    await expect(page.locator("#away")).toBeHidden();
    await atEnd(page);
    const before = await places(page);

    leaveSince(chi, minutesAgo(120), { session: open.id, draft: true });
    await page.reload();
    await expect(page.locator("#away .aw-head")).toContainText("2 h");
    await expect(page.locator("#history .bubble").last()).toContainText("The import step 30.");
    expect(await rows(page)).toEqual([asks.id, open.id, finished.id]);
    await expect(page.locator(`#away [data-id="${open.id}"]`)).toContainText("Not sent yet: And show a note");
    await expectUnmoved(page, before);

    // Scrolled up, folded by a key: the text read stays where it is.
    await page.locator("#history").hover();
    await page.mouse.wheel(0, -300);
    await expect.poll(async () => (await places(page)).last).toBeGreaterThan(before.last + 200);
    const read = await places(page);
    await page.locator("#prompt").press("End");
    await page.locator("#prompt").pressSequentially("!");
    await expect(page.locator(LINE)).toHaveText(/1 needs you\s*·\s*1 finished/);
    await expectUnmoved(page, read);

    // The line opens it again; a finished one opens at its answer's start.
    await page.locator(LINE).click();
    await page.locator(`#away [data-id="${finished.id}"]`).click();
    await expect(page).toHaveURL(new RegExp(`#/s/${finished.id}$`));
    await expect(page.locator(LINE)).toHaveText(/:\s*1 needs you$/);
    const answer = page.locator("#history [data-answer-turn]", { hasText: "You can drag tables now." }).first();
    await expect.poll(async () => {
      const [history, start] = await Promise.all([page.locator("#history").boundingBox(), answer.boundingBox()]);
      return Math.round(start.y - history.y);
    }).toBeLessThan(12);

    // The other device: what is left, as one line. An address a push opened is read once.
    phone = await (await browser.newContext({ viewport: { width: 390, height: 844 } })).newPage();
    await phone.goto(`${chi.baseURL}/#/s/${open.id}?from=push`);
    await expect(phone).toHaveURL(new RegExp(`#/s/${open.id}$`));
    await expect(phone.locator(LINE)).toHaveText(/:\s*1 needs you$/);

    // A send leaves the question's line in both.
    script("plain");
    await page.locator(`#topStrip .card[data-id="${open.id}"]`).click();
    await page.locator("#prompt").fill("Say pong");
    await page.locator("#actionBtn").click();
    await expect(page.locator(":is(#history, #turnStage) .bubble.user").last()).toContainText("Say pong");
    await expect(page.locator(LINE)).toHaveText(/:\s*1 needs you$/);
    await expect(phone.locator(LINE)).toHaveText(/:\s*1 needs you$/);

    // Answered (here: its worker says it no longer waits): over in both.
    await page.locator(`#topStrip .card[data-id="${asks.id}"]`).click();
    asks.write({ pending_question: null, updated_at: new Date().toISOString() });
    await expect(page.locator("#away .op")).toHaveText(/all seen$/);
    await expect(phone.locator("#away")).toBeHidden();
  } finally {
    await phone?.context().close();
    seeds.forEach((seed) => seed.remove());
    leaveSince(chi, null);
  }
});

for (const [size, viewport] of [["desktop", { width: 1100, height: 760 }], ["phone", { width: 430, height: 844 }]]) {
  test(`the start page, ${size}: the list lies in the free space over the message box`, async ({ page, chi }) => {
    const seed = await seedSession(chi, { extra: { title: "Table plan" }, turns: [{ prompt: "Drag tables", answer: "Done.", at: minutesAgo(40) }] });
    try {
      await page.setViewportSize(viewport);
      leaveSince(chi, new Date());
      await page.goto(`${chi.baseURL}/`);
      await expect(page.locator(`#topStrip .card[data-id="${seed.id}"]`)).toBeVisible();
      await page.reload();
      await expect(page.locator(`#topStrip .card[data-id="${seed.id}"]`)).toBeVisible();
      const before = await places(page);
      leaveSince(chi, minutesAgo(120));
      await page.reload();
      await expect(page.locator(`#away [data-id="${seed.id}"]`)).toBeVisible();
      await expectUnmoved(page, before);
      const [list, box] = await Promise.all([page.locator("#away").boundingBox(), page.locator("#dock").boundingBox()]);
      expect(box.y - list.y - list.height).toBeGreaterThanOrEqual(11);
    } finally {
      seed.remove();
      leaveSince(chi, null);
    }
  });
}
