// A bundle's button on an answer (message_actions.js), with its first user:
// btw's Ask aside. The question goes to the model with the conversation up to
// the answer it was asked about, and to nothing else.
import fs from "node:fs";
import path from "node:path";
import { test, expect } from "./support/fixtures.js";
import { chiCli, seedSession } from "./support/env.js";

test("Ask aside on an older answer of an idle session: the request ends with that answer, the card stays over a reload", async ({ page, chi, script }) => {
  chiCli(chi, ["bundle", "install", "btw"]);
  const seeded = await seedSession(chi, { turns: [
    { prompt: "How should I store the reports?", answer: "Store the reports as one file per day.", at: new Date(Date.now() - 7_200_000) },
    { prompt: "Add the nightly clean-up.", answer: "Done. It runs each night.", at: new Date(Date.now() - 3_600_000) },
  ] });
  try {
    script("plain");
    await page.evaluate((hash) => { location.hash = hash; }, `#/s/${seeded.id}`);
    const older = page.locator("#history .bubble.output", { hasText: "one file per day" });
    await older.hover();
    await page.getByRole("button", { name: "Ask aside: Store the reports as one file per day." }).click();
    const chip = page.locator("#actionChip");
    await expect(chip).toContainText("Ask aside: Store the reports as one file per day.");
    // Kept with the draft: a reload finds both. Typed, a command is the question's text.
    await page.locator("#prompt").fill("/model x: why not a database?");
    await page.reload();
    await expect(page.locator("#prompt")).toHaveValue("/model x: why not a database?");
    await expect(chip).toContainText("Ask aside: Store the reports");
    await expect(page.locator("#history .message-action-btn.armed")).toHaveText("Ask aside…");
    await page.locator("#prompt").press("Enter");

    const card = page.locator("#history .plugin-card");
    await expect(card).toContainText("btw: /model x: why not a database?");
    await expect(card).toContainText("About: “Store the reports as one file per day.”");
    await expect(card).toContainText("PONG from the fake model.");
    await expect(chip).toBeHidden();
    await expect(page.locator("#prompt")).toHaveValue("");
    await expect(page.locator("#history .bubble.user")).toHaveCount(2);

    const asked = fs.readFileSync(path.join(chi.dirs.fake, "requests.log"), "utf8").trim().split("\n")
      .map((line) => JSON.parse(line).body).filter((body) => body.includes("why not a database?"));
    expect(asked).toHaveLength(1);
    expect(asked[0]).toContain("one file per day");
    expect(asked[0]).not.toContain("nightly clean-up");

    await page.reload();
    await expect(card).toContainText("PONG from the fake model.");
    await expect(chip).toBeHidden();
  } finally {
    chiCli(chi, ["sessions", "stop", seeded.id]);
    chiCli(chi, ["bundle", "uninstall", "btw"]);
    seeded.remove();
  }
});
