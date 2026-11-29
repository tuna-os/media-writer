// The "Plan your apps" card is hidden until the engine applies chosen apps
// (media-writer#16). The page still builds the app list into the build
// request and share links, so these specs reveal the card to keep that code
// covered.
async function openAppPlanner(page) {
  await page.locator("#apps-card").evaluate((card) => { card.hidden = false; });
  await page.locator("#apps-options > summary").click();
}

module.exports = { openAppPlanner };
