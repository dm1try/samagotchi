// The start page's own few commands (start_commands.js): no session is open,
// so no command list, but the first line may be one of a bundle's.
import fs from "node:fs";
import path from "node:path";
import { test, expect } from "./support/fixtures.js";
import { chiCli } from "./support/env.js";

test("the start page offers a bundle's command: a pick waits for its words, and the line runs in the new session", async ({ page, chi, script }) => {
  const chats = () => fs.readFileSync(path.join(chi.dirs.fake, "requests.log"), "utf8").split("\n").filter((l) => l.includes("/chat/completions")).length;
  chiCli(chi, ["bundle", "install", "cost-cap"]);
  try {
    await page.reload();
    const prompt = page.locator("#prompt");
    const rows = page.locator("#commandList .command-option .command-name");
    const asked = chats();

    await prompt.pressSequentially("/");
    await expect(rows).toHaveText(["/cap", "/objectives", "/title"]);
    await prompt.pressSequentially("ca");
    await expect(rows).toHaveText(["/cap"]);
    await prompt.press("Enter");
    await expect(prompt).toHaveValue("/cap ");
    // Nothing after it: said here, and no session is made.
    await prompt.press("Enter");
    await expect(page.locator("#notice")).toHaveText("/cap needs something after it here: /cap 5");
    // It stays to be finished, the caret after it.
    await expect(prompt).toHaveValue("/cap ");
    await prompt.pressSequentially("x");
    await expect(prompt).toHaveValue("/cap x");
    await prompt.fill("/help");
    await prompt.press("Enter");
    await expect(page.locator("#notice")).toHaveText("/help runs in a session: send a first message, then type it there");
    await expect(prompt).toHaveValue("");
    expect(new URL(page.url()).hash).not.toMatch(/#\/s\//);

    await prompt.pressSequentially("/cap");
    await prompt.press("Enter");
    await expect(prompt).toHaveValue("/cap ");
    await prompt.pressSequentially("5");
    await prompt.press("Enter");
    await expect(page).toHaveURL(/#\/s\/[0-9a-f-]+$/);
    const ran = page.locator("#history .bubble.command").last();
    await expect(ran).toContainText("/cap 5");
    await expect(ran).toContainText("$5.00");
    await expect(page.locator("#history .bubble.user")).toHaveCount(0);
    expect(chats(), "the model wasn't asked").toBe(asked);

    // The first message names the session, not the command.
    const card = page.locator(`#topStrip .card[data-id="${page.url().split("/").pop()}"]`);
    await expect(card).toContainText("/cap 5");
    script("plain");
    await prompt.fill("Say pong");
    await prompt.press("Enter");
    await expect(card).toContainText("Say pong");
    await expect(card).not.toContainText("/cap 5");
  } finally {
    chiCli(chi, ["bundle", "uninstall", "cost-cap"]);
  }
});
