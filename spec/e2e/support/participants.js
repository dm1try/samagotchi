// The owner invites someone through the open participants panel: the Invite
// form's who field (found by its placeholder: the form's inputs are named by
// their place, reply_drawer.js), its Invite button, and the link it shows
// once. The panel must be open (clickBarItem(page, "participants")).
// @return the invite link
export async function inviteInPanel(page, name = "Alex") {
  const panel = page.locator("#participantsPopover");
  await panel.getByPlaceholder("Who (Alex)").fill(name);
  await panel.locator(".pp-invite-btn").click();
  return panel.locator(".pp-link input").inputValue();
}
