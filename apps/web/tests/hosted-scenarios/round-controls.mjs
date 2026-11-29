import assert from "node:assert/strict";
import { resetRound, startButton } from "../hosted-worker.mjs";

export default async function roundControls(worker) {
  const { page, origin } = worker;
  const card = "Worker card " + worker.id;
  const button = name => page.getByRole("button", { name, exact: true });
  const opens = [];
  const recordOpen = req => {
    if (req.method() === "POST" && /\/rpc\/recall_(open_round|start_study_set)$/.test(req.url())) opens.push(req.postDataJSON());
  };
  page.on("request", recordOpen);
  try {
    await resetRound(worker);
    await page.setViewportSize({ width: 390, height: 844 });
    await page.goto(origin + "/recall/");
    await startButton(page).waitFor();
    const combined=await page.getByRole("heading",{name:"Study library"}).isVisible();
    if (combined) await page.locator(".library-summaries").getByText(/1 prompt available/).waitFor();
    else {
      await page.getByText("0 check-ins · 1 recall card",{exact:true}).waitFor();
      assert.equal(await page.getByLabel("Recall cards per round").inputValue(),"5");
    }
    await button("Browse all cards").click();
    const summary = page.locator("summary").filter({ hasText: card });
    await summary.getByText(/Due now/).waitFor();
    const due = await summary.locator("time").getAttribute("datetime");
    await button("Select cards").click();
    await page.getByRole("checkbox", { name: "Select " + card, exact: true }).check();
    await button("Pause 1").click();
    await summary.getByText(/Paused/).waitFor();
    assert.equal(await summary.locator("time").getAttribute("datetime"), due);
    await page.getByRole("link", { name: "Habits home" }).click();
    await (combined ? button("No prompts available") : page.getByText("No cards due right now.")).waitFor();
    assert.equal(await button("Start round").count(), 0);
    await button("Browse all cards").click();
    await page.getByLabel("Status", { exact: true }).selectOption("paused");
    await summary.click();
    await button("Resume card").click();
    await page.getByText("No matching cards.").waitFor();
    await page.getByLabel("Status", { exact: true }).selectOption("active");
    await summary.getByText(/Due now/).waitFor();
    assert.equal(await summary.locator("time").getAttribute("datetime"), due);
    await page.getByRole("link", { name: "Habits home" }).click();
    if (combined) { await button("Choose a set").click(); assert.equal(await page.getByRole("slider").inputValue(),"1"); }
    else await page.getByLabel("Recall cards per round").selectOption("10");
    assert.equal(opens.length, 0);
    await (combined ? page.getByRole("dialog").getByRole("button", { name: "Start 1-prompt set" }) : startButton(page)).click();
    await page.getByRole("heading", { name: card }).waitFor();
    assert.equal(combined ? opens[0].p_size : opens[0].p_review_limit, combined ? 1 : 10);
    await page.reload();
    await page.getByText(combined ? "Saved · 0 of 1 answered" : "0 check-ins · 1 recall card left").waitFor();
    assert.equal(await page.getByLabel("Recall cards per round").count(), 0);
    await button(combined ? "Resume set" : "Continue round").click();
    await page.getByRole("heading", { name: card }).waitFor();
    if (combined) assert.equal(opens.length,1);
    else assert.equal(opens.at(-1).p_round_id,opens[0].p_round_id);
  } finally { page.off("request", recordOpen); }
}
