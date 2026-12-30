// A bundle on demand (config.yml's bundle.on_demand) in the page, the whole
// path: a new session without it (no button, no chip, its block as plain
// code, with no worker running too), its command's Load button, and everything
// there with no reload by hand, for good.
import path from "node:path";
import { fileURLToPath } from "node:url";
import { test, expect } from "./support/fixtures.js";
import { chiCli } from "./support/env.js";

const NAME = "e2e-on-demand";
const SOURCE = path.join(path.dirname(fileURLToPath(import.meta.url)), "support/bundles", NAME);

test("a bundle that is out of the session shows nothing in the page until its command's Load button loads it", async ({ page, chi, script, configExtra }) => {
  chiCli(chi, ["bundle", "install", SOURCE]);
  configExtra(`bundle:\n  on_demand: [${NAME}]\n`);
  const prompt = page.locator("#prompt");
  const answer = page.locator("#history .bubble.output", { hasText: "Here it is." });
  const button = page.locator("#history .message-action-btn");
  const chip = page.locator('#infoText .panel-chip[data-panel="e2e-on-demand/later"]');
  const picture = answer.locator("figure.block-drawn img");
  const say = async (line) => { await prompt.fill(line); await prompt.press("Enter"); };
  let id;
  try {
    script("on_demand");
    await say("Draw it");
    await expect(answer).toBeVisible();
    id = await page.evaluate(() => location.hash.split("/").pop());
    const nothing = async () => {
      await expect(answer.locator("pre")).toBeVisible();
      await expect(answer.locator("pre")).toContainText("first line");
      const read = await page.request.get(`${chi.baseURL}/api/sessions/${id}/context`);
      const { message_actions, panels, chips } = await read.json();
      expect([...message_actions, ...panels, ...chips].filter((row) => row.bundle === NAME)).toEqual([]);
      await expect(picture).toHaveCount(0);
      await expect(button).toHaveCount(0);
      await expect(chip).toHaveCount(0);
    };
    await nothing();
    chiCli(chi, ["sessions", "stop", id]);
    const listed = page.waitForResponse((r) => new URL(r.url()).pathname === "/api/block_renderers");
    await page.reload();
    await (await listed).finished();
    await page.waitForTimeout(1500); // eslint-disable-line no-restricted-syntax -- the window a wrong picture would come in
    await nothing();

    // Its word says how to load it, with text after it too; nothing is asked of the model.
    await say(`/${NAME} what is this?`);
    const offer = page.locator("#history .bubble.command").last();
    await expect(offer).toContainText(`/bundle ${NAME} loads it`);
    await expect(offer).toContainText("Nothing was sent.");
    await expect(page.locator("#history .bubble.user")).toHaveCount(1);

    await page.evaluate(() => { window.__sameLoad = true; });
    await offer.getByRole("button", { name: "Load", exact: true }).click();
    await expect(page.locator("#history .bubble.command").last()).toContainText("is in this session from now on");
    const everything = async () => {
      await expect(picture).toHaveCount(1);
      await expect(button).toHaveCount(1);
      await expect(chip).toHaveCount(1);
    };
    await everything();
    expect(await page.evaluate(() => window.__sameLoad)).toBe(true);
    await say("/e2e-later x");
    await expect(page.locator("#history .bubble.command").last()).toContainText("later ran: x");

    // For good: a new worker, a new page.
    chiCli(chi, ["sessions", "stop", id]);
    await page.reload();
    await everything();
  } finally {
    if (id) chiCli(chi, ["sessions", "stop", id]);
    chiCli(chi, ["bundle", "uninstall", NAME]);
  }
});
