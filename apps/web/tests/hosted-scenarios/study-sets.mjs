import assert from 'node:assert/strict';
import { gradeRound, resetRound } from '../hosted-worker.mjs';

// Requires the reviewed study-set migration on the chosen target.
export default async function studySets(worker) {
  const { page, origin, id } = worker;
  const card = await resetRound(worker);
  await page.goto(origin + '/recall/');
  const heading = page.getByRole('heading', { name: 'Study library' });
  const legacy = page.getByRole('button', { name: 'Start round', exact: true });
  await heading.or(legacy).waitFor();
  assert(
    await heading.isVisible(),
    'The target still serves the pre-study-set database. Run this scenario after installing habits_study_sets on the selected target.'
  );
  const button = (name) => page.getByRole('button', { name, exact: true });
  await page.getByText('1 recall card across 1 category').waitFor();
  await button('Browse all cards').click();
  await page.getByText('Worker card ' + id, { exact: true }).click();
  await button('Edit categories').click();
  await page.getByLabel('Categories, one per line').fill('Attention\nField notes');
  await button('Save categories').click();
  await page.getByText('Categories saved.').waitFor();
  await page.getByRole('link', { name: 'Habits home' }).click();
  await page.locator('.library-summaries').getByText(/1 prompt available/).waitFor();
  await page.setViewportSize({ width: 390, height: 844 });
  const choose = button('Choose a set');
  const left = await choose.boundingBox();
  const right = await button('Start 1-prompt set').boundingBox();
  assert(right.x >= left.x + left.width, 'Start should be on the right.');
  await choose.click();
  const dialog = page.getByRole('dialog');
  await page.getByRole('checkbox', { name: /Attention/ }).uncheck();
  await page.getByText(/Field notes · 1 prompt available/).waitFor();
  await page.getByRole('checkbox', { name: /Field notes/ }).uncheck();
  await dialog.getByText(/0 prompts available/).waitFor();
  assert(await dialog.getByRole('button',{name:'No prompts available'}).isDisabled());
  await dialog.getByRole('checkbox', { name: 'All categories', exact: true }).check();
  assert.equal(await page.getByRole('slider').getAttribute('max'), '1');
  const start = dialog.getByRole('button', { name: 'Start 1-prompt set' });
  const mix = await dialog.locator('footer small').boundingBox();
  assert((await start.boundingBox()).x >= mix.x + mix.width);
  await start.click();
  await button('Reveal answer').click();
  await button('Habits home').click();
  await page.getByText('Saved · 0 of 1 answered').waitFor();
  await page.reload();
  await button('Resume set').click();
  await page.getByText('Fixture answer', { exact: true }).waitFor();
  await button('Hide answer').waitFor();
  await gradeRound(worker, card, true);
  await button('Habits home').click();
  await page.getByText('1 answer today').waitFor();
}
