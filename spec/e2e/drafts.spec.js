// The composer's drafts (drafts.js): one per session window and the start
// page's own, the text kept over a reload in this browser, the images not;
// an answer that comes after a switch writes the draft it was sent from.
import { test, expect } from "./support/fixtures.js";

const H = ":is(#history, #turnStage)";
const PNG_1PX = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==";
const png = (name) => ({ name, mimeType: "image/png", buffer: Buffer.from(PNG_1PX, "base64") });

async function turnEnded(page, turns) {
  await page.mouse.move(0, 0);
  await expect(page.locator("#history .turn-timing:not(.live)")).toHaveCount(turns);
  await expect(page.locator("#actionBtn")).toHaveText("Send");
  await expect(page.locator("#actionBtn")).toBeEnabled();
}

const openId = (page) => page.url().match(/#\/s\/([0-9a-f-]+)$/)?.[1];

// A new session from the start page (+ new), its first turn over: its id.
async function newSession(page, prompt) {
  await page.locator("#newBtn").click();
  await expect(page.locator("#prompt")).toHaveValue("");
  await page.locator("#prompt").fill(prompt);
  await page.locator("#actionBtn").click();
  await expect(page).toHaveURL(/#\/s\/[0-9a-f-]+$/);
  await expect(page.locator(`${H} .bubble.user`).last()).toContainText(prompt);
  await turnEnded(page, 1);
  return openId(page);
}

async function open(page, id) {
  await page.locator(`#topStrip .card[data-id="${id}"]`).click();
  await expect(page).toHaveURL(new RegExp(`#/s/${id}$`));
  await expect(page.locator("#history .hint", { hasText: "Loading" })).toHaveCount(0);
}

test("drafts are per session window: each its own text and images, + new its own, the text kept over a reload", async ({ page, script }) => {
  script("plain");
  const a = await newSession(page, "Say pong");
  script("inline_widgets");
  const b = await newSession(page, "How does it reconnect?");
  const prompt = page.locator("#prompt");

  await open(page, a);
  await prompt.fill("alpha draft");
  await page.locator("#attachInput").setInputFiles(png("one.png"));
  await expect(page.locator("#chips .chip-name")).toHaveText(["one.png"]);

  // (a) A's text and image aren't on B.
  await open(page, b);
  await expect(prompt).toHaveValue("");
  await expect(page.locator("#chips")).toBeHidden();
  await prompt.fill("beta");
  // A pick's Fill reply goes into B's draft, after B's own text.
  const picks = page.locator("#history .bubble.output").last().locator(".w.picks");
  await picks.getByRole("button", { name: "Fill reply" }).click();
  await expect(prompt).toHaveValue(/^beta\n1: /);
  const filled = await prompt.inputValue();

  await open(page, a);
  await expect(prompt).toHaveValue("alpha draft");
  await expect(page.locator("#chips .chip-name")).toHaveText(["one.png"]);
  await open(page, b);
  await expect(prompt).toHaveValue(filled);

  // (d) + new has its own draft.
  await page.locator("#newBtn").click();
  await expect(prompt).toHaveValue("");
  await expect(page.locator("#chips")).toBeHidden();
  await prompt.fill("start text");

  // (e) A reload keeps the text; the image is gone.
  await open(page, a);
  await page.reload();
  await expect(page.locator("#history .bubble.user").first()).toBeVisible();
  await expect(prompt).toHaveValue("alpha draft");
  await expect(page.locator("#chips")).toBeHidden();
  await page.locator("#newBtn").click();
  await expect(prompt).toHaveValue("start text");
  // The start page's own draft over a reload too (the Home Screen app opens at "/").
  await page.reload();
  await expect(prompt).toHaveValue("start text");
  await open(page, b);
  await expect(prompt).toHaveValue(filled);
});

test("Enter twice on the start page makes one session, and its message runs once", async ({ page, script }) => {
  script("plain");
  const posted = [];
  page.on("request", (req) => {
    if (req.method() === "POST" && /\/api\/sessions(\/[0-9a-f-]+\/turn)?$/.test(req.url())) posted.push(req.url().split("/").pop());
  });
  const prompt = page.locator("#prompt");
  await prompt.fill("Say pong once");
  await prompt.press("Enter");
  await prompt.press("Enter");
  await expect(page).toHaveURL(/#\/s\/[0-9a-f-]+$/);
  await turnEnded(page, 1);
  await expect(page.locator(`${H} .bubble.user`)).toHaveCount(1);
  expect(posted).toEqual(["sessions", "turn"]);
});

test("an answer after a switch writes the draft it was sent from: A empties at its ack, B keeps what was typed meanwhile", async ({ page, script }) => {
  script("plain");
  const a = await newSession(page, "Say pong");
  const b = await newSession(page, "Say pong again");
  const prompt = page.locator("#prompt");
  await open(page, a);

  let release;
  const held = new Promise((resolve) => { release = resolve; });
  let posted;
  const reached = new Promise((resolve) => { posted = resolve; });
  await page.route("**/turn", async (route) => {
    if (route.request().method() !== "POST") return route.fallback();
    posted();
    await held;
    return route.fallback();
  });
  await prompt.fill("held line");
  await page.locator("#actionBtn").click();
  await reached;
  // The line in flight isn't in the saved copy: a reload now wouldn't bring it back to send again.
  expect(await page.evaluate((id) => localStorage.getItem(`chi_composer_draft:${id}`), a)).toBeNull();

  await open(page, b);
  await prompt.fill("b typing");
  const acked = page.waitForResponse((res) => res.request().method() === "POST" && res.url().endsWith(`/api/sessions/${a}/turn`));
  release();
  await acked;
  await page.unroute("**/turn");
  await expect(prompt).toHaveValue("b typing");
  await open(page, a);
  await expect(page.locator(`${H} .bubble.user`).filter({ hasText: "held line" })).toHaveCount(1);
  await expect(prompt).toHaveValue("");
});

// The page's POST /turn number +n+ (from 1) is given to +take(route)+; the others go through.
async function nthTurnPost(page, n, take) {
  let seen = 0;
  let posted;
  const reached = new Promise((resolve) => { posted = resolve; });
  await page.route("**/turn", async (route) => {
    if (route.request().method() !== "POST" || (seen += 1) !== n) return route.fallback();
    await take(route);
    return posted();
  });
  return { reached };
}

const said = (page, text) => page.locator(`${H} .bubble.user`).filter({ hasText: text });

test("a reload while a sent message waits: the page sends it again, and it runs once, whether chi had it or not", async ({ page, script }) => {
  script("plain");
  await newSession(page, "Say pong");
  const prompt = page.locator("#prompt");
  // Never reached chi web.
  const lost = await nthTurnPost(page, 1, () => {});
  await prompt.fill("cut on its way");
  await prompt.press("Enter");
  await lost.reached;
  await page.reload();
  await turnEnded(page, 2);
  await expect(said(page, "cut on its way")).toHaveCount(1);
  await expect(prompt).toHaveValue("");
  await page.unroute("**/turn");

  // chi web took it; only its answer is lost.
  const taken = await nthTurnPost(page, 1, async (route) => { await route.fetch(); });
  await prompt.fill("taken, no answer");
  await prompt.press("Enter");
  await taken.reached;
  await page.reload();
  await turnEnded(page, 3);
  await expect(said(page, "taken, no answer")).toHaveCount(1);
  await expect(prompt).toHaveValue("");
});

test("a send that failed: the text is in the box after a reload too, and Enter runs it once though chi had it", async ({ page, script }) => {
  script("plain");
  await newSession(page, "Say pong");
  const prompt = page.locator("#prompt");
  const taken = await nthTurnPost(page, 1, async (route) => { await route.fetch(); await route.abort(); });
  await prompt.fill("the answer got lost");
  await prompt.press("Enter");
  await taken.reached;
  await expect(page.locator("#toast")).toContainText("Can't send");
  await page.reload();
  await expect(page.locator("#history .bubble.user").first()).toBeVisible();
  await expect(prompt).toHaveValue("the answer got lost");
  await turnEnded(page, 2);
  const answered = page.waitForResponse((res) => res.request().method() === "POST" && res.url().endsWith("/turn"));
  await prompt.press("Enter");
  expect(await (await answered).json()).toMatchObject({ known: true, state: "done" });
  await expect(prompt).toHaveValue("");
  await turnEnded(page, 2);
  await expect(said(page, "the answer got lost")).toHaveCount(1);
  await expect(page.locator(".bubble.user.queued")).toHaveCount(0);
});

test("typed over a line on its way, and its send fails: both texts are in the box, the caret where it was", async ({ page, script }) => {
  script("plain");
  await newSession(page, "Say pong");
  const prompt = page.locator("#prompt");
  let release;
  const held = new Promise((resolve) => { release = resolve; });
  const failed = await nthTurnPost(page, 1, async (route) => { await held; await route.abort(); });
  await prompt.fill("the first line");
  await prompt.press("Enter");
  await expect(page.locator(".bubble.user.queued")).toHaveCount(1);
  await prompt.fill("typed since");
  await prompt.press("ArrowLeft");
  await prompt.press("ArrowLeft");
  release();
  await failed.reached;
  await expect(prompt).toHaveValue("typed since\nthe first line");
  await expect(page.locator("#toast")).toContainText("chi may already have it");
  await page.keyboard.type("X");
  await expect(prompt).toHaveValue("typed sinXce\nthe first line");
  await page.reload();
  await expect(prompt).toHaveValue("typed sinXce\nthe first line");
  await page.unroute("**/turn");

  // With an older prompt on view (↑), it goes under the person's own draft; undo takes it out again.
  let release2;
  const held2 = new Promise((resolve) => { release2 = resolve; });
  const failed2 = await nthTurnPost(page, 1, async (route) => { await held2; await route.abort(); });
  await prompt.fill("another line");
  await prompt.press("Enter");
  await expect(page.locator(".bubble.user.queued")).toHaveCount(1);
  await prompt.fill("my own draft");
  await prompt.press("ArrowUp");
  await expect(prompt).toHaveValue("Say pong");
  release2();
  await failed2.reached;
  await expect(prompt).toHaveValue("my own draft\nanother line");
  await prompt.press("ControlOrMeta+z");
  await expect(prompt).toHaveValue("my own draft");
});

// Holds continue →'s POST /api/sessions (a create is a POST there too: only the continue's).
async function holdContinue(page) {
  let release;
  const held = new Promise((resolve) => { release = resolve; });
  let posted;
  const reached = new Promise((resolve) => { posted = resolve; });
  await page.route("**/api/sessions", async (route) => {
    if (route.request().method() !== "POST" || !route.request().postDataJSON()?.continues) return route.fallback();
    posted();
    await held;
    return route.fallback();
  });
  return { reached, release: async () => { release(); await page.waitForResponse((res) => res.request().method() === "POST" && /\/api\/sessions$/.test(res.url())); } };
}

test("continue hands the session's draft to its next link, wherever the page is when it lands; no Restore draft", async ({ page, script }) => {
  script("plain");
  const a = await newSession(page, "Say pong");
  const b = await newSession(page, "Say pong again");
  const prompt = page.locator("#prompt");
  const toast = page.locator("#toast");

  // (b) On B when the continue lands: B keeps its own, the new link has A's draft.
  await open(page, a);
  await prompt.fill("plan X");
  let hold = await holdContinue(page);
  await page.locator("#infoContinueBtn").click();
  await hold.reached;
  await open(page, b);
  await prompt.fill("b stuff");
  await hold.release();
  await page.unroute("**/api/sessions");
  await expect(toast).toContainText(`Continued ${a.slice(0, 8)} in`);
  await expect(toast.getByRole("button", { name: "Restore draft" })).toHaveCount(0);
  await expect(prompt).toHaveValue("b stuff");
  await toast.getByRole("button", { name: "Open" }).click();
  await expect(page).not.toHaveURL(new RegExp(`#/s/(${a}|${b})$`));
  const a2 = openId(page);
  await expect(prompt).toHaveValue("plan X");

  // (c) Back on the link before it lands, text typed meanwhile: the next link opens with all of it.
  await prompt.fill("more");
  hold = await holdContinue(page);
  await page.locator("#infoContinueBtn").click();
  await hold.reached;
  await open(page, b);
  await expect(prompt).toHaveValue("b stuff");
  await open(page, a2);
  await expect(prompt).toHaveValue("more");
  await prompt.press("End");
  await prompt.pressSequentially(" plus");
  await hold.release();
  await page.unroute("**/api/sessions");
  await expect(page).not.toHaveURL(new RegExp(`#/s/${a2}$`));
  await expect(prompt).toHaveValue("more plus");
  await expect(prompt).toBeFocused();
  await expect(toast).toContainText(`Continued ${a2.slice(0, 8)} in`);
  await expect(toast.getByRole("button", { name: "Restore draft" })).toHaveCount(0);
  const a3 = openId(page);
  await open(page, b);
  await expect(prompt).toHaveValue("b stuff");

  // (d) A continue made elsewhere (the terminal, a schedule, another tab: the API), the page on B:
  // the draft is in the new link when it opens.
  // The pointer leaves the strip first: open() clicked a card, and a hovered strip holds its
  // drawn order (lists_view.js listOrder), so the new link's card would go after every card
  // held and, with this worker's chi holding earlier tests' sessions, past the strip's cut.
  const continueElsewhere = async (id) => {
    await page.mouse.move(0, 0);
    const res = await page.request.post(new URL("/api/sessions", page.url()).href, { data: { continues: id, idle: true } });
    expect(res.status()).toBe(201);
    const next = (await res.json()).id;
    await expect(page.locator(`#topStrip .card[data-id="${next}"]`)).toHaveCount(1);
    return next;
  };
  const a4 = await continueElsewhere(a3);
  await expect(prompt).toHaveValue("b stuff");
  await open(page, a4);
  await expect(prompt).toHaveValue("more plus");

  // (e) The same while the link is on view: the box keeps the text; leaving it moves the draft.
  const a5 = await continueElsewhere(a4);
  await expect(prompt).toHaveValue("more plus");
  await open(page, b);
  await expect(prompt).toHaveValue("b stuff");
  await open(page, a5);
  await expect(prompt).toHaveValue("more plus");
});
