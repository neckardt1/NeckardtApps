import assert from "node:assert/strict";

export const phones = [{ width: 320, height: 568 }, { width: 390, height: 844 }];

function labelFits(el) {
  const text = document.createRange();
  text.selectNodeContents(el.lastChild);
  const glyphs = text.getBoundingClientRect();
  const label = el.getBoundingClientRect();
  const target = el.closest("a, button").getBoundingClientRect();
  return text.getClientRects().length === 1
    && glyphs.left >= Math.max(label.left, target.left) - .5
    && glyphs.right <= Math.min(label.right, target.right) + .5;
}

async function checkTaskTabLabels(views) {
  for (const tab of await views.getByRole("button").all()) {
    assert.ok(await tab.evaluate(labelFits), `${await tab.textContent()} fits inside its button on one line.`);
  }
}

// Measure before clicking. Playwright's click would scroll an offscreen target into view.
export async function checkBottomAction(page, control, { right = false } = {}) {
  await control.waitFor();
  const nav = await page.locator(".topbar").boundingBox();
  const box = await control.boundingBox();
  assert.ok(box && nav && box.width >= 44 && box.height >= 44);
  assert.ok(box.y >= nav.y - 125 && box.y + box.height <= nav.y + 1,
    `Action at ${box.y}..${box.y + box.height}, navigation starts at ${nav.y}`);
  const x = right ? Math.min(box.x + box.width - 6, nav.width * .85) : box.x + box.width / 2;
  if (right) assert.ok(x >= nav.width * .65, "The right thumb can reach the action.");
  assert.ok(await control.evaluate((el, point) => el.contains(document.elementFromPoint(point.x, point.y)),
    { x, y: box.y + box.height / 2 }), "The action receives a tap at this point.");
}

export async function checkSuiteNavigation(page, appName, bottomInset = 0) {
  const suite = page.locator(".topbar");
  const account = suite.getByRole("link", { name: /^Account/ });
  const apps = suite.getByRole("button", { name: "Apps", exact: true });
  const home = suite.getByRole("link", { name: "Home", exact: true });
  const current = appName && suite.getByRole("link", { name: appName + " home", exact: true });
  const controls = [account];
  if (current) controls.push(current);
  controls.push(apps, home);
  const { width, height } = page.viewportSize();
  const bar = await suite.boundingBox();
  assert.ok(bar && Math.abs(bar.y + bar.height - height) <= 1, "Suite bar touches the bottom edge.");
  const bounds = [];
  for (const control of controls) {
    const box = await control.boundingBox();
    assert.ok(box && box.width >= 44 && box.height >= 44 && box.x >= 0 && box.x + box.width <= width + 1,
      `${await control.getAttribute("class")} at ${JSON.stringify(box)}, viewport ${width}×${height}`);
    for (const earlier of bounds) {
      assert.ok(box.x >= earlier.x + earlier.width - 1 || box.y >= earlier.y + earlier.height - 1
        || box.y + box.height <= earlier.y + 1, "Navigation controls are separate and ordered within each row.");
    }
    assert.ok(box.y >= bar.y && box.y + box.height <= height - bottomInset);
    assert.ok(await control.evaluate(el => {
      const r = el.getBoundingClientRect();
      return el.contains(document.elementFromPoint(r.x + r.width / 2, r.y + r.height / 2));
    }));
    bounds.push(box);
  }
  assert.ok(await apps.locator("svg").first().isVisible(), "Apps shows the four-block launcher.");
  assert.ok(await home.locator("svg").isVisible(), "Home has a visible icon.");
  const label = current ? current.getByText(appName, { exact: true }) : apps.getByText("Apps", { exact: true });
  assert.ok(await label.isVisible() && await label.evaluate(labelFits), "The switcher label fits inside its control on one line.");
  assert.ok(await label.evaluate(el => Number(getComputedStyle(el).fontWeight) <= 500), "The switcher uses regular or medium-weight text.");
  const center = bar.x + bar.width / 2;
  const centered = await (current ? label : apps).boundingBox();
  assert.ok(Math.abs(centered.x + centered.width / 2 - center) <= 1, "The app name or standalone launcher is centered.");
  if (current) {
    assert.ok(await current.locator(".app-tile-icon").isVisible(), "The current app uses its launcher artwork.");
    assert.ok((await apps.boundingBox()).x >= center, "Apps is on the right of the app name.");
    assert.equal(await current.evaluate(el => getComputedStyle(el).textDecorationLine), "none");
  }
  const last = bounds.at(-1);
  assert.ok(bounds[0].x < width * .1 && last.x + last.width > width * .9);
}

export async function checkTaskActions(page) {
  const original = page.viewportSize();
  const add = page.getByRole("button", { name: "Add task", exact: true });
  const views = page.getByRole("navigation", { name: "Task views" });
  try {
    for (const size of phones) {
      await page.setViewportSize(size);
      await checkSuiteNavigation(page, "Tasks");
      const bar = await page.locator(".topbar").boundingBox();
      const suite = page.locator(".topbar");
      await suite.getByRole("link", { name: /^Account/ }).focus();
      for (const control of [suite.getByRole("link", { name: "Tasks home" }), suite.getByRole("button", { name: "Apps" }), suite.getByRole("link", { name: "Home", exact: true })]) {
        await page.keyboard.press("Tab");
        assert.ok(await control.evaluate(el => el === document.activeElement && el.matches(":focus-visible")
          && getComputedStyle(el).outlineStyle !== "none"), "Tab follows the controls with a visible focus ring.");
      }
      const addBox = await add.boundingBox();
      assert.ok(addBox.width >= 44 && addBox.height >= 44 && addBox.x > size.width * .75);
      let end = 0;
      for (const name of ["Inbox", "Today", "Upcoming", "Browse"]) {
        const tab = views.getByRole("button", { name, exact: true });
        const box = await tab.boundingBox();
        assert.ok(box.x >= end && box.width >= 44 && box.height >= 44);
        assert.ok(box.y >= bar.y - 60 && box.y + box.height <= bar.y);
        assert.ok(Math.abs(box.y + box.height / 2 - addBox.y - addBox.height / 2) < 2);
        assert.ok(await tab.evaluate(el => {
          const rect = el.getBoundingClientRect();
          return el.contains(document.elementFromPoint(rect.x + rect.width / 2, rect.y + rect.height / 2));
        }));
        end = box.x + box.width;
        await tab.tap();
        await page.getByRole("heading", { name, exact: true }).waitFor();
        assert.equal(await tab.getAttribute("aria-current"), "page");
        await checkSuiteNavigation(page, "Tasks");
      }
      assert.ok(end <= addBox.x + 1);
      const directory = page.getByRole("navigation", { name: "Task lists" });
      assert.deepEqual(await directory.getByRole("button").allTextContents(), ["Private", "Household"]);
      for (const choice of await directory.getByRole("button").all()) {
        const box = await choice.boundingBox();
        assert.ok(box.y + box.height / 2 >= size.height / 2 && box.height >= 44 && box.y + box.height <= addBox.y);
      }
      await directory.getByRole("button", { name: "Household" }).click();
      await page.getByRole("heading", { name: "Household" }).waitFor();
      assert.equal(await views.getByRole("button", { name: "Browse" }).getAttribute("aria-current"), "page");
      await add.click();
      const editor = page.getByRole("dialog", { name: "New task" });
      assert.equal(await editor.locator("option:checked").textContent(), "Household");
      assert.ok(await editor.getByLabel("Title").evaluate(el => el === document.activeElement));
      await page.setViewportSize({ width: size.width, height: 320 });
      await editor.getByLabel("Show after date").scrollIntoViewIfNeeded();
      const save = editor.getByRole("button", { name: "Add task" });
      const box = await save.boundingBox();
      assert.ok(box && box.x + box.width / 2 > size.width / 2 && box.y > 220 && box.y + box.height <= 320);
      await save.click({ trial: true });
      await page.keyboard.press("Escape");
      assert.ok(await add.evaluate(el => el === document.activeElement));
      await page.setViewportSize(size);
      const enlarged = await page.addStyleTag({ content: ":root { font-size: 200%; }" });
      try {
        await views.getByRole("button", { name: "Browse" }).tap();
        await checkTaskTabLabels(views);
        await checkSuiteNavigation(page, "Tasks");
        const apps = suite.getByRole("button", { name: "Apps", exact: true });
        await apps.tap();
        await page.getByRole("dialog", { name: "Apps" }).waitFor();
        await page.keyboard.press("Escape");
        assert.ok(await apps.evaluate(el => el === document.activeElement));
        await suite.getByRole("link", { name: "Tasks home" }).tap();
      } finally { await enlarged.evaluate(el => el.remove()); }
      await page.getByRole("heading", { name: "Today", exact: true }).waitFor();
      await page.goBack();
      await page.getByRole("heading", { name: "Browse", exact: true }).waitFor();
      await page.goBack();
      await page.getByRole("heading", { name: "Household" }).waitFor();
      await views.getByRole("button", { name: "Today" }).click();
    }
    await page.setViewportSize({ width: 402, height: 874 });
    const enlarged = await page.addStyleTag({ content: ":root { font-size: 150%; }" });
    try {
      await views.getByRole("button", { name: "Upcoming" }).tap();
      await checkTaskTabLabels(views);
      await views.getByRole("button", { name: "Today" }).tap();
    } finally { await enlarged.evaluate(el => el.remove()); }
  } finally { if (original) await page.setViewportSize(original); }
}
