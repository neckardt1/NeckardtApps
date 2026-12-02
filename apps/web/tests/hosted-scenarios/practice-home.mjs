import assert from "node:assert/strict";
import { resetRound, startButton } from "../hosted-worker.mjs";
import { checkSuiteNavigation, checkBottomAction, phones } from "../mobile-layout.mjs";

export default async function practiceHome(worker) {
  const { page, origin } = worker;
  const card = "Worker card " + worker.id;
  const button = name => page.getByRole("button", { name, exact: true });
  const home = page.getByRole("link", { name: "Habits home", exact: true });
  const original = page.viewportSize();
  const opens = [];
  const opening = request => {
    if (/\/rpc\/recall_(open_round|start_study_set)$/.test(new URL(request.url()).pathname)) opens.push(request);
  };
  page.on("request", opening);
  try {
    await resetRound(worker);
    await page.goto(origin + "/recall/");
    await startButton(page).waitFor();
    const combined=await page.getByRole("heading",{name:"Study library"}).isVisible();
    for (const size of phones) {
      await page.setViewportSize(size);
      await checkSuiteNavigation(page, "Habits");
      if (combined) {
        await checkBottomAction(page, startButton(page));
        assert(await page.evaluate(()=>document.documentElement.scrollWidth<=innerWidth));
      } else {
        await checkBottomAction(page, startButton(page), {right:true});
        await checkBottomAction(page, button("Browse all cards"));
      }
    }
    await button("Browse all cards").click();
    await page.getByLabel("Search cards").fill("no-such-fixture");
    await page.getByText("No matching cards.").waitFor();
    await page.getByLabel("Search cards").fill("Fixture answer");
    await page.getByText(card, { exact: true }).click();
    await page.getByText("Fixture answer", { exact: true }).waitFor();
    for (const size of phones) {
      await page.setViewportSize(size);
      await checkSuiteNavigation(page, "Habits");
    }
    await home.focus();
    await page.keyboard.press("Enter");
    await startButton(page).waitFor();
    assert(await page.locator("main").evaluate(el => el === document.activeElement));
    await page.goBack();
    await page.getByLabel("Search cards").waitFor();
    await page.goForward();
    await startButton(page).waitFor();
    assert.equal(opens.length, 0);
    await startButton(page).click();
    await checkBottomAction(page, button("Reveal answer"), { right: true });
    await button("Reveal answer").click();
    await page.getByRole("button", { name: "Good", exact: true }).waitFor();
    await home.click();
    await button(combined?"Resume set":"Continue round").waitFor();
    await page.reload();
    const resume = button(combined?"Resume set":"Continue round");
    for (const size of phones) {
      await page.setViewportSize(size);
      await checkBottomAction(page, resume, { right: !combined });
    }
    const largerText = await page.addStyleTag({ content: ":root { font-size: 200%; }" });
    for (const size of phones) {
      await page.setViewportSize(size);
      await checkBottomAction(page, resume, { right: !combined });
      const browseCards = button("Browse all cards");
      if (combined) {
        await checkBottomAction(page, button("Choose a set"));
        // Library browsing scrolls with the categories above the fixed study actions.
        await browseCards.evaluate(el => el.scrollIntoView({ block: "center" }));
        await browseCards.click({ trial: true });
      }
      const browse = await browseCards.boundingBox();
      const round = await resume.boundingBox();
      assert.ok(browse.y >= 0 && browse.y + browse.height <= round.y);
      const lines = await resume.evaluate(el => {
        const label = document.createRange();
        label.selectNodeContents(el);
        return label.getClientRects().length;
      });
      assert.ok(lines <= 2, "Continue round wraps at a word boundary with enlarged text.");
    }
    await largerText.evaluate(el => el.remove());
    await resume.click();
    await page.getByRole("heading", { name: card }).waitFor();
    await page.getByText("Fixture answer", { exact: true }).waitFor();
    for (const size of phones) {
      await page.setViewportSize(size);
      await checkBottomAction(page, button("Good"), { right: true });
    }
    await button("Good").click();
    await page.getByRole("heading", { name: "Saved." }).or(button("Finish")).waitFor();
    if (await button("Finish").isVisible()) await button("Finish").click();
    await page.getByRole("heading", { name: "Saved." }).waitFor();
    await home.click();
    await (combined ? button("No prompts available") : page.getByText("No cards due right now.")).waitFor();
    await page.goBack();
    if (combined) await page.getByRole("heading",{name:"Saved."}).waitFor();
    else await page.getByText("No cards due right now.").waitFor();
  } finally {
    page.off("request", opening);
    if (original) await page.setViewportSize(original);
  }
}
