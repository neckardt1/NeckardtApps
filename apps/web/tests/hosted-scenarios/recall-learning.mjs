import assert from 'node:assert/strict';
import { prepareRound } from '../hosted-worker.mjs';

// The local compiled-site test calls the same interaction against the candidate SQL.
export async function checkLearningSession(page) {
  const button = name => page.getByRole('button', {name, exact:true});
  const rate = async grade => {
    await button('Reveal answer').click();
    await button(grade).click();
  };
  await rate('Again');
  await button('Review now').waitFor();
  await page.getByText('1 of 1 card studied · 1 attempt', {exact:true}).waitFor();
  await button('Undo last grade').click();
  await page.getByText('0 of 1 card studied · 0 attempts', {exact:true}).waitFor();
  await rate('Good');
  await button('Review now').click();
  await rate('Good');
  await page.getByRole('heading', {name:'Ready to finish'}).waitFor();
  assert.equal(await button('Review now').count(),0);
  await page.getByText('1 of 1 card studied · 2 attempts', {exact:true}).waitFor();
  await button('Undo last grade').click();
  await button('Set aside until tomorrow').click();
  await button('Finish').click();
  await page.getByRole('heading', {name:'Saved.'}).waitFor();
  await page.getByText(/1 of 1 card studied · 1 attempt/).waitFor();
}

export default async function recallLearning(worker) {
  await prepareRound(worker);
  assert(await worker.page.getByRole('button', {name:'Set aside until tomorrow'}).isVisible(),
    'The selected target needs the recall_learning migration and matching recall-grade function.');
  await checkLearningSession(worker.page);
}
