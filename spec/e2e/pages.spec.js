// Pages in chi web (docs/pages.md), the shared path once: the top bar's
// pages pill appears live when the first page's script is made (the hub's
// `pages` event, no reload), opens the Pages list, whose card opens the
// page; Refresh runs its script and changes the result, a script that raises
// keeps the last result under the failure line, Back returns to the list.
// All sessions has no Pages group. The page is the usage fixture of Build
// 1's specs (spec/fixtures/pages), written into this worker's config and
// removed after.
import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { test, expect } from "./support/fixtures.js";
import { chiCli, seedSession, usePage, useScript } from "./support/env.js";

const FIXTURES = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "../fixtures/pages");
const USAGE_RB = fs.readFileSync(path.join(FIXTURES, "usage.rb"), "utf8");
const USAGE_JSON = fs.readFileSync(path.join(FIXTURES, "usage.json"), "utf8");

test("a page: the pill appears live, opens the Pages list, a card opens the page; Refresh changes the result, a failed run keeps it under the failure line", async ({ page, chi }) => {
  await page.goto(`${chi.baseURL}/#/sessions`);
  const pill = page.locator("#pagesBtn");
  await expect(page.locator("#allView")).toBeVisible();
  await expect(pill).toBeHidden();
  let remove = () => {};
  try {
    // Making the script is what the hub sees (a run doesn't touch the scripts folder).
    remove = usePage(chi, "usage", USAGE_RB, { "usage.json": USAGE_JSON });
    await expect(pill).toBeVisible({ timeout: 10_000 });
    await pill.click();

    await expect(page).toHaveURL(/#\/pages$/);
    await expect(pill).toHaveAttribute("aria-pressed", "true");
    const card = page.locator("#pagesList .pg-card", { hasText: "usage" });
    await expect(card).toContainText("never ran");
    await card.click();

    await expect(page).toHaveURL(/#\/p\/usage$/);
    const view = page.locator("#pageView");
    await expect(view.locator(".pg-note")).toHaveText("No result yet: Refresh runs the script.");
    await expect(page.locator("#center")).toBeHidden();

    await view.locator(".pg-refresh").click();
    await expect(view.locator(".pg-title")).toHaveText("Usage, last 7 days");
    await expect(view.locator("tfoot td").last()).toHaveText("$18.1252");
    await expect(view.locator("tbody tr").first().locator("td").first()).toHaveText("claude:sonnet-5-5");
    await expect(view.locator(".pg-meta")).toContainText("ran just now");

    const dir = path.join(chi.dirs.config, "samagotchi", "pages");
    fs.writeFileSync(path.join(dir, "usage.json"), USAGE_JSON.replace('"cost": 18.1252', '"cost": 20.5'));
    await view.locator(".pg-refresh").click();
    await expect(view.locator("tfoot td").last()).toHaveText("$20.5000");

    fs.writeFileSync(path.join(dir, "usage.rb"), 'page "Usage, last 7 days" do |ui|\n  ui.text "x"\n  nil.fetch(:a)\nend\n');
    await view.locator(".pg-refresh").click();
    await expect(view.locator(".pg-failed")).toContainText("The script failed at line 3:");
    await expect(view.locator(".pg-failed")).toContainText("Showing the result from");
    await expect(view.locator(".pg-blocks.pg-kept tfoot td").last()).toHaveText("$20.5000");

    await expect(view.locator(".pg-back")).toHaveText("← Pages");
    await view.locator(".pg-back").click();
    await expect(page).toHaveURL(/#\/pages$/);
    await expect(page.locator("#pagesList .pg-card", { hasText: "Usage, last 7 days" })).toContainText("failed just now");
  } finally {
    remove();
  }
});

// A page whose script declares a param: its choices under the title, a tap
// runs the script with that value (the rows change, the choice is pressed),
// and a reload shows the same stored result and choice.
const PERIODS_RB = `days = param "days", { "7" => "7 days", "30" => "30 days" }, label: "Period"
page "Periods" do |ui|
  ui.table [{ "day" => "last #{days} days", "n" => days.to_i * 2, "id" => 1739284756102938625 }], columns: { "day" => "Days", "n" => "Sessions", "id" => "Id" }
end
`;

test("a page's param: a tap runs the script with that choice, it is pressed, and a reload shows the same", async ({ page, chi }) => {
  let remove = () => {};
  try {
    remove = usePage(chi, "periods", PERIODS_RB);
    await page.goto(`${chi.baseURL}/#/p/periods`);
    const view = page.locator("#pageView");
    await view.locator(".pg-refresh").click();
    const group = view.getByRole("group", { name: "Period" });
    const pressed = group.locator('.pg-choice[aria-pressed="true"]');
    await expect(pressed).toHaveText("7 days");
    await expect(view.locator("tbody td").first()).toHaveText("last 7 days");
    await expect(view.locator("tbody td").last()).toHaveText("1739284756102938625"); // past 2^53, not rounded

    await group.getByRole("button", { name: "30 days" }).click();
    await expect(view.locator("tbody td").first()).toHaveText("last 30 days");
    await expect(pressed).toHaveText("30 days");
    await expect(view.locator(".pg-refresh")).toHaveText("Refresh");

    await page.reload();
    await expect(view.locator("tbody td").first()).toHaveText("last 30 days");
    await expect(view.getByRole("group", { name: "Period" }).locator('.pg-choice[aria-pressed="true"]')).toHaveText("30 days");
  } finally {
    remove();
  }
});

const WALKED_RB = `${PERIODS_RB.replace(/end\n$/, "")}  ui.walk title: "One turn", actors: %w[You Model],
          steps: [{ "id" => "a", "actor" => "You", "does" => "Ask" }, { "id" => "b", "actor" => "Model", "does" => "Answer" }]
end
`;

// A run's time is in whole seconds: a later run is newer only in a later one.
const second = () => Math.floor(Date.now() / 1000);
async function nextSecond() {
  const from = second();
  await expect.poll(second, { intervals: [100] }).toBeGreaterThan(from);
}

// The page stays open while its script runs elsewhere (chi page run): the
// hub sees the output file change, the open page says so and keeps what it
// shows (a walk's step too), and a tap draws the new result. Its own Refresh
// says nothing.
test("a run from a terminal while the page is open: the line, the old value kept, a tap for the new one; none after a Refresh", async ({ page, chi }) => {
  let remove = () => {};
  try {
    remove = usePage(chi, "periods", WALKED_RB);
    chiCli(chi, ["page", "run", "periods"]);
    await page.goto(`${chi.baseURL}/#/p/periods`);
    const view = page.locator("#pageView");
    const cell = view.locator("tbody td").first();
    const line = view.locator(".pg-newer");
    await expect(cell).toHaveText("last 7 days");
    const walk = view.locator(".pg-walk");
    await walk.getByRole("button", { name: /Next/ }).click();
    await expect(walk).toContainText("path 1 → 2");
    await nextSecond();

    chiCli(chi, ["page", "run", "periods", "days=30"]);
    await expect(line).toHaveText("new result, tap to see", { timeout: 10_000 });
    await expect(cell).toHaveText("last 7 days");
    await expect(walk).toContainText("path 1 → 2");
    await line.getByRole("button").click();
    await expect(cell).toHaveText("last 30 days");
    await expect(view.locator('.pg-choice[aria-pressed="true"]')).toHaveText("30 days");
    await expect(line).toHaveCount(0);

    await nextSecond();
    const listed = page.waitForResponse((res) => new URL(res.url()).pathname === "/api/pages");
    await view.locator(".pg-refresh").click();
    await listed; // the hub's event for my own run arrived, and the list was read
    await expect(view.locator(".pg-refresh")).toHaveText("Refresh");
    await expect(line).toHaveCount(0);
  } finally {
    remove();
  }
});

// A session's id in a table is a link: the browser follows it in the same
// tab and Back returns to the page. On a phone it is in the opened row,
// since the row itself is a button.
test("a session's id on a page opens that session in the same tab, and Back returns to the page; on a phone from the opened row", async ({ page, chi }) => {
  let remove = () => {};
  const seeded = await seedSession(chi, { turns: [{ prompt: "Check the CI.", answer: "All green.", at: new Date(Date.now() - 3_600_000) }] });
  try {
    remove = usePage(chi, "runs", `page "Runs" do |ui|
  ui.table [{ "when" => "09:00", "what" => "fired", "session" => "${seeded.id}" }],
           columns: { "when" => "When", "what" => "What", "session" => "Session" }, key: ["what"], format: { "session" => :session }
end
`);
    chiCli(chi, ["page", "run", "runs"]);
    await page.goto(`${chi.baseURL}/#/p/runs`);
    const view = page.locator("#pageView");
    const link = view.getByRole("link", { name: seeded.id.slice(0, 8) });
    const opensAndReturns = async () => {
      await link.click();
      await expect(page).toHaveURL(new RegExp(`#/s/${seeded.id}$`));
      await expect(page.locator("#history .bubble.output")).toContainText("All green.");
      await expect(view).toBeHidden();
      expect(page.context().pages()).toHaveLength(1);
      await page.goBack();
      await expect(page).toHaveURL(/#\/p\/runs$/);
      await expect(view.locator(".pg-title")).toHaveText("Runs");
      await expect(page.locator("#center")).toBeHidden();
    };
    await opensAndReturns();

    await page.setViewportSize({ width: 390, height: 844 });
    await expect(link).toHaveCount(0);
    await view.locator("button.pg-row-main").click();
    await opensAndReturns();
  } finally {
    remove();
    seeded.remove();
  }
});

// chi page expect (its rules are pages_expect_spec's): the page names the
// session, a press in the browser reaches it, and the next message has one
// note about it, whatever was pressed on the way.
test("chi expects a choice: the page links the session, and what was pressed is one note before the next message", async ({ page, chi }) => {
  let remove = () => {};
  const seeded = await seedSession(chi, { turns: [{ prompt: "Make me a usage page.", answer: "Pick the period, then ask me.", at: new Date(Date.now() - 60_000) }] });
  try {
    useScript(chi, "plain");
    remove = usePage(chi, "periods", PERIODS_RB);
    chiCli(chi, ["page", "run", "periods"]);
    const said = chiCli(chi, ["page", "expect", "periods"], { extraEnv: { SAMAGOTCHI_PARENT_SESSION: seeded.id } });
    expect(said).toContain("(now Period: 7 days)");

    await page.goto(`${chi.baseURL}/#/p/periods`);
    const view = page.locator("#pageView");
    const line = view.locator(".pg-expecting");
    await expect(line).toHaveText("chi sees your choice here: Make me a usage page.");
    const pressed = view.locator('.pg-choice[aria-pressed="true"]');
    for (const choice of ["30 days", "7 days", "30 days"]) {
      await view.getByRole("button", { name: choice }).click();
      await expect(pressed).toHaveText(choice);
    }

    await line.getByRole("link").click();
    await expect(page).toHaveURL(new RegExp(`#/s/${seeded.id}$`));
    await expect(page.locator('.ctx-chip[data-name="page-periods"]')).toBeVisible();
    await page.locator("#prompt").fill("Why is this so high?");
    await page.locator("#prompt").press("Enter");
    const notes = async () => {
      const show = await (await page.request.get(`${chi.baseURL}/api/sessions/${seeded.id}`)).json();
      return show.messages.map((m) => JSON.stringify(m)).filter((m) => m.includes("page-periods"));
    };
    await expect(page.locator("#history .bubble.output")).toHaveCount(2);
    await expect.poll(async () => (await notes()).length).toBe(1);
    expect((await notes())[0]).toContain("> Period: 30 days");
  } finally {
    remove();
    seeded.remove();
  }
});
