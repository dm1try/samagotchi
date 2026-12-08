import { expect } from "@playwright/test";

// The participants bundle's Participants chip (a view panel's, plugin_panel.js) and its panel (view_panel.js).
export const PARTICIPANTS_CHIP = '#infoText .panel-chip[data-panel="participants/share"]';
export const PARTICIPANTS_PANEL = "#viewPanelPopover";

// Opens the Participants panel: its chip where it is on the row, else its ⋯ row (the panels' rows are one bar
// item, info_bar_model.js "panels"); Start when the panel says the session isn't running (a look never starts
// one); then the panel's reply (its list or its Invite form).
export async function openParticipants(page) {
  const chip = page.locator(PARTICIPANTS_CHIP);
  if (await chip.isVisible()) await chip.click();
  else {
    await page.locator("#infoMoreBtn").click();
    await page.locator('#moreSheet [data-row="panels"][data-act="go:panel=participants/share"]').click();
  }
  const panel = page.locator(PARTICIPANTS_PANEL);
  const reply = panel.locator("form.pp-invite, .pp-list, .pp-link");
  const start = panel.locator(".pnl-foot .pnl-btn", { hasText: "Start" });
  await expect(reply.or(start).first()).toBeVisible();
  if (await start.isVisible() && await start.isEnabled()) await start.click();
  await expect(reply.first()).toBeVisible({ timeout: 15_000 });
  return panel;
}

// The owner invites someone through the open participants panel: the Invite
// form's who field (found by its placeholder: the form's inputs are named by
// their place, reply_drawer.js), its Invite button, and the link it shows
// once. The panel must be open (openParticipants).
// @return the invite link
export async function inviteInPanel(page, name = "Alex") {
  const panel = page.locator(PARTICIPANTS_PANEL);
  await panel.getByPlaceholder("Who (Alex)").fill(name);
  await panel.locator(".pp-invite-btn").click();
  return panel.locator(".pp-link input").inputValue();
}
