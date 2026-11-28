import assert from "node:assert/strict";
import { randomUUID } from "node:crypto";
import { resetRound, startButton } from "../hosted-worker.mjs";
import { checkSuiteNavigation, phones } from "../mobile-layout.mjs";

export default async function cardMotion(worker) {
  const { page, origin } = worker;
  const first = await resetRound(worker);
  const endpoint = worker.config.url + "/rest/v1/rpc/recall_{open_round,study_manifest}";
  const second = randomUUID(), nextEvent = randomUUID();
  await page.route(endpoint, async route => {
    const response = await route.fetch();
    const [item] = await response.json();
    // Keep the first real fixture review and receipt. A second display-only
    // item lets us observe navigation without grading an invented card.
    await route.fulfill({ response, json: [item, { ...item, card_id: second, event_id: nextEvent,
      position: 1, front: "Second fixture prompt", back: "Second fixture answer. ".repeat(200) }] });
  });
  const button = name => page.getByRole("button", { name, exact: true });
  const surface = page.locator(".card-surface"), rotor = page.locator(".card-rotor");
  const touch = await page.context().newCDPSession(page);
  const touchEvent = (type, touchPoints) => touch.send("Input.dispatchTouchEvent", { type, touchPoints });
  const grades = [];
  const record = req => {
    if (req.method() === "POST" && req.url().endsWith("/functions/v1/recall-grade") && req.postDataJSON()?.grade) grades.push(req.postDataJSON());
  };
  page.on("request", record);
  try {
    await page.goto(origin + "/recall/");
    await startButton(page).click();
    let firstFlip = true;
    for (const { width, height } of phones) {
      await page.setViewportSize({ width, height });
      for (const colorScheme of ["light", "dark"]) {
        await page.emulateMedia({ colorScheme });
        await button("Reveal answer").dblclick({ position: { x: width * .8, y: 20 } });
        if (firstFlip) {
          await button("Hide answer").waitFor();
          firstFlip = false;
        } else {
          await button("Reveal answer").waitFor();
        }
        // Only the first flip has a time gate. A subsequent double-tap may
        // turn over twice, but can never submit the grade underneath it.
        assert.equal(grades.length, 0);
        await rotor.evaluate(async el => { await Promise.all(el.getAnimations().map(a => a.finished)); });
        if (await button("Hide answer").count()) await button("Hide answer").click();
        await button("Reveal answer").waitFor();
        await checkSuiteNavigation(page, "Habits");
        const question = page.getByRole("heading", { name: "Worker card " + worker.id, exact: true });
        const questionBox = await question.boundingBox();
        await surface.click({ position: { x: 20, y: 20 } });
        await button("Hide answer").waitFor();
        await rotor.evaluate(async el => { await Promise.all(el.getAnimations().map(a => a.finished)); });
        const { x, y } = await surface.boundingBox();
        const start = x + 15;
        await page.mouse.move(start, y + 30);
        await page.mouse.down();
        const initial = await rotor.evaluate(el => parseFloat(el.style.transform.slice(8)));
        await page.mouse.move(start + width / 8, y + 30);
        assert.deepEqual(await question.boundingBox(), questionBox, "The question stays still through the turn.");
        await page.mouse.move(start + width / 4, y + 30);
        const angle = () => rotor.evaluate(el => parseFloat(el.style.transform.slice(8)));
        assert.ok(Math.abs(await angle() - initial - 180) < 2);
        await page.mouse.move(start + width / 2, y + 30);
        assert.ok(Math.abs(await angle() - initial - 360) < 2);
        await page.mouse.move(start + width / 4, y + 30);
        await page.mouse.up();
        await button("Reveal answer").waitFor();
        assert.equal(await button("Easy").count(), 0);
        assert.equal(await page.locator(".card-enter").count(), 0);
      }
    }
    // Hold the fixture round's persistence lock while flipping. The face
    // should still respond, and grading must wait for the durable state.
    await page.evaluate(({scope,first}) => new Promise(ready => {
      const key=Object.keys(localStorage).find(k=>(k===`recall.round.v3.${scope}` || k.startsWith(`recall.study.v1.${scope}.`))
        && !k.endsWith('.dismissed') && JSON.parse(localStorage.getItem(k)).cards?.some(c=>c.card_id===first));
      if (!key) throw new Error("Fixture round has no durable store.");
      void navigator.locks.request(key, () => new Promise(release => {
        window.releaseCardMotionLock = release;
        ready();
      }));
    }), {scope:worker.config.url+"."+worker.id,first});
    try {
      await button("Reveal answer").click();
      assert(await button("Easy").isDisabled());
      await page.locator(".screen-content").focus();
      await page.keyboard.press("Space");
      await button("Hide answer").waitFor();
      await button("Hide answer").click();
      await button("Reveal answer").waitFor();
    } finally {
      await page.evaluate(() => window.releaseCardMotionLock());
    }
    await page.emulateMedia({ reducedMotion: "reduce" });
    await button("Reveal answer").focus();
    await page.keyboard.press("Space");
    await button("Hide answer").waitFor();
    assert.equal(await rotor.evaluate(el => getComputedStyle(el).transform), "none");
    const box = await surface.boundingBox();
    const start = box.x + box.width - 15;
    await page.mouse.move(start, box.y + 30);
    await page.mouse.down();
    await page.mouse.move(start - page.viewportSize().width / 4, box.y + 30);
    await page.mouse.up();
    await button("Reveal answer").waitFor();
    assert.equal(grades.length, 0);
    await page.emulateMedia({ reducedMotion: "no-preference" });
    await rotor.evaluate(el => Promise.all(el.getAnimations().map(a => a.finished)));
    await touch.send("Emulation.setTouchEmulationEnabled", { enabled: true });
    const x = box.x + 15, y = box.y + 30, width = page.viewportSize().width;
    await touchEvent("touchStart", [{ x, y }]);
    for (const fraction of [.06, .12, .18, .25]) {
      await touchEvent("touchMove", [{ x: x + width * fraction, y }]);
    }
    await touchEvent("touchEnd", []);
    const good = button("Good");
    await good.click({ trial: true });
    const gradeBox = await good.boundingBox();
    const response = page.waitForResponse(r => r.url().endsWith("/functions/v1/recall-grade") && r.request().postDataJSON()?.grade === "medium");
    await touchEvent("touchStart", [{ x: gradeBox.x + gradeBox.width / 2, y: gradeBox.y + gradeBox.height / 2 }]);
    await touchEvent("touchEnd", []);
    const receipt = await response;
    assert.equal((await receipt.json()).card_id, first);
    assert.equal(grades.length, 1);
    await page.getByRole("heading", { name: "Second fixture prompt" }).waitFor();
    assert.equal(await page.locator(".card-enter").count(), 1);
    await button("Reveal answer").click();
    await button("Hide answer").waitFor();
    const tile = await surface.boundingBox();
    for (const sideways of [0, 1.2]) {
      const x = tile.x + 20, y = tile.y + 160;
      await touchEvent("touchStart", [{ x, y }]);
      const before = await page.evaluate(() => window.scrollY);
      for (const distance of [10, 25, 50, 90]) {
        await touchEvent("touchMove", [{ x: x + distance * sideways, y: y - distance }]);
        assert.equal(await rotor.getAttribute("data-dragging"), null);
      }
      await page.waitForFunction(before => window.scrollY > before, before);
      await touchEvent("touchEnd", []);
      await button("Hide answer").waitFor();
    }
  } finally {
    await touch.detach();
    page.off("request", record);
    await page.unroute(endpoint);
  }
}
