import assert from 'node:assert/strict';
import { gradeRound, resetRound } from '../hosted-worker.mjs';

// Requires the reviewed study-set migration on the chosen target.
export default async function studySets(worker) {
  const { page, origin, id } = worker;
  const card = await resetRound(worker);
  await page.goto(origin + '/recall/');
  const heading = page.getByRole('heading', { name: 'Overall progress' });
  const legacy = page.getByRole('button', { name: 'Start round', exact: true });
  await heading.or(legacy).waitFor();
  assert(
    await heading.isVisible(),
    'The target still serves the pre-study-set database. Run this scenario after installing habits_study_sets on the selected target.'
  );
  const button = (name) => page.getByRole('button', { name, exact: true });
  await page.getByText('1 recall card across all categories').waitFor();
  await button('Browse all cards').click();
  await page.getByText('Worker card ' + id, { exact: true }).click();
  await button('Edit categories').click();
  await page.getByLabel('Categories, one per line').fill('Attention\nField notes');
  await button('Save categories').click();
  await page.getByText('Categories saved.').waitFor();
  await page.getByRole('link', { name: 'Habits home' }).click();
  await page.getByText(/1 prompt available/).waitFor();
  await button('Filter study set').click();
  await page.getByRole('checkbox', { name: /Attention/ }).uncheck();
  await page.getByText(/Field notes · 1 prompt available/).waitFor();
  await page.getByRole('checkbox', { name: /Field notes/ }).uncheck();
  await page.getByText(/0 prompts available/).waitFor();
  assert(await button('No prompts available').isDisabled());
  await button('Select all').click();
  await button('Done').click();
  await button('Set size').click();
  assert.equal(await page.getByRole('slider').getAttribute('max'), '1');
  await button('Start 1-prompt set').click();
  await button('Reveal answer').click();
  await button('Habits home').click();
  await page.getByText('Saved · 0 of 1 answered').waitFor();
  await page.reload();
  await button('Resume').click();
  await page.getByText('Fixture answer', { exact: true }).waitFor();
  await button('Hide answer').waitFor();
  await gradeRound(worker, card, true);
  await button('Habits home').click();
  await page.getByText('1 answer today').waitFor();
}
