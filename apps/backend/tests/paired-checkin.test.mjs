import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import { readFile } from 'node:fs/promises';
import { test } from 'node:test';
import { PGlite } from '@electric-sql/pglite';
import { bootstrap, fixtureGrader, rpc } from '../../web/tests/paired-habit-browser.mjs';

const migration = '20261205202056_paired_checkin_after_cue.sql';

async function habitDeck(db, size) {
  const owner = randomUUID();
  await db.query('insert into auth.users(id) values ($1)', [owner]);
  const { rows: pairs } = await db.query(`
    with cues as (
      insert into flashcards_private.cards(owner_id,kind,front,back)
      select $1,'habit-recall','Cue ' || i,'Answer' from generate_series(1,$2::int) i
      returning owner_id,id,front
    )
    insert into flashcards_private.cards(owner_id,kind,cue_card_id,front,back)
    select owner_id,'habit-action',id,'Check ' || front,'Criterion' from cues
    returning id,cue_card_id`, [owner, size]);
  const call = (name, args) => rpc(db, owner, name, args);
  const start = async size => {
    const [{ recall_start_study_set: id }] = await call('recall_start_study_set', {
      p_id: randomUUID(), p_guided: false, p_size: size
    });
    return call('recall_study_manifest', { p_id: id });
  };
  const handler = fixtureGrader(db, owner, 'fixture');
  const submit = body => handler(new Request('https://fixture.invalid/grade', {
    method: 'POST', headers: { Authorization: 'Bearer fixture' }, body: JSON.stringify(body)
  }));
  return { owner, pairs, call, start, submit };
}

function gradeCue(deck, item, grade, time) {
  return deck.submit({
    card_id: item.card_id, review_id: item.event_id, revision: item.revision,
    grade, reviewed_at: time.toISOString()
  });
}

test('six new pairs fill a five-prompt set with cues, then unlock each check-in on the next Pacific day', async t => {
  const db = new PGlite();
  t.after(() => db.close());
  await bootstrap(db);
  const deck = await habitDeck(db, 6);
  const other = await habitDeck(db, 1);
  const available = async () => (await deck.call('recall_browse_cards')).filter(c => c.check_in_available).map(c => c.card_id);
  const actionFor = item => deck.pairs.find(pair => pair.cue_card_id === item.card_id).id;
  const [{ recall_study_home: home }] = await deck.call('recall_study_home');
  assert.deepEqual([home.recalls, home.actions], [5, 0]);
  const items = await deck.start(5);
  assert.equal(items.length, 5);
  assert.equal(new Set(items.map(i => i.card_id)).size, 5);
  assert(items.every(i => i.item_kind === 'review' && actionFor(i)));
  const [prior, today, corrected] = items;
  const { rows: [{ midnight }] } = await db.query("select date_trunc('day', now(), 'America/Los_Angeles') as midnight");
  const beforeMidnight = new Date(+midnight - 1);
  await db.query(`insert into flashcards_private.action_opportunities(owner_id,card_id,prompt)
    values ($1,$2,'Logged occasion')`, [deck.owner, actionFor(today)]);
  assert.deepEqual(await deck.call('recall_action_queue'), []);
  assert.equal((await gradeCue(deck, today, 'miss', midnight)).status, 200);
  assert.deepEqual(await available(), []);
  assert.equal((await gradeCue(deck, prior, 'miss', beforeMidnight)).status, 200);
  assert.deepEqual(await available(), [actionFor(prior)]);
  assert.equal((await gradeCue(deck, { ...prior, revision: 1, event_id: randomUUID() }, 'easy', midnight)).status, 200);
  assert.deepEqual(await available(), [actionFor(prior)], 'grading again today keeps yesterday’s unlock');

  assert.equal((await gradeCue(deck, corrected, 'easy', beforeMidnight)).status, 200);
  assert((await available()).includes(actionFor(corrected)));
  await deck.call('recall_learning_round', { p_id: corrected.round_id, p_operation: 'undo', p_event: corrected.event_id });
  assert.deepEqual(await available(), [actionFor(prior)], 'undoing the only grade withdraws the unlock');

  assert.equal((await other.call('recall_study_home'))[0].recall_study_home.actions, 0);
  const [automatic] = await deck.start(1);
  assert.equal(automatic.item_kind, 'action');
  assert.equal(automatic.card_id, actionFor(prior));
  const { rows: [reservation] } = await db.query(`select due_checkin_day is not null as automatic
    from flashcards_private.action_opportunities where owner_id=$1 and opportunity_id=$2`, [deck.owner, automatic.opportunity_id]);
  assert.equal(reservation.automatic, true);
  assert.deepEqual(await other.call('recall_study_manifest', { p_id: automatic.round_id }), []);
  assert.equal((await other.submit({
    action_id: automatic.event_id, opportunity_id: automatic.opportunity_id, card_id: automatic.card_id,
    revision: automatic.revision, outcome: 'yes', answered_at: new Date().toISOString()
  })).status, 404);
});

test('an upgrade supersedes premature saved check-ins and preserves both kinds of committed receipt', async t => {
  const db = new PGlite();
  t.after(() => db.close());
  await bootstrap(db, migration);
  const deck = await habitDeck(db, 6);
  const items = await deck.start(5);
  assert.deepEqual(items.map(i => i.item_kind), Array(5).fill('action'));
  const [rated, skipped, locked, eligible, gradedToday] = items;
  const answeredAt = new Date().toISOString();
  const answer = (item, outcome, time = answeredAt) => ({
    action_id: item.event_id, opportunity_id: item.opportunity_id, card_id: item.card_id,
    revision: item.revision, outcome, answered_at: time
  });
  const checkIn = event => deck.call('recall_check_in', Object.fromEntries(
    Object.entries(event).map(([key, value]) => ['p_' + key, value])));
  const yes = answer(rated, 'yes'), skip = answer(skipped, 'skip');
  const original = await deck.submit(yes);
  assert.equal(original.status, 200);
  const receipt = await original.json();
  const skipReceipt = await checkIn(skip);

  const cueFor = item => ({
    card_id: deck.pairs.find(pair => pair.id === item.card_id).cue_card_id,
    event_id: randomUUID(), revision: 0
  });
  const { rows: [{ previousDay }] } = await db.query(`select
    date_trunc('day', now(), 'America/Los_Angeles') - interval '1 hour' as "previousDay"`);
  assert.equal((await gradeCue(deck, cueFor(eligible), 'miss', previousDay)).status, 200);
  assert.equal((await gradeCue(deck, cueFor(gradedToday), 'medium', new Date())).status, 200);
  // This reservation spans the first grade and its following midnight.
  await db.query(`update flashcards_private.action_opportunities set available_at=$2::timestamptz - interval '1 hour'
    where opportunity_id=$1`, [eligible.opportunity_id, previousDay]);
  await db.exec(await readFile(new URL('../supabase/migrations/' + migration, import.meta.url), 'utf8'));

  const round = { p_id: locked.round_id };
  const [{ recall_learning_round: resumed }] = await deck.call('recall_learning_round', round);
  assert.deepEqual(resumed.items.map(i => i.answer), ['yes', 'skip', 'superseded', null, 'superseded']);
  assert.deepEqual(resumed.items.map(i => i.event_id), items.map(i => i.event_id));
  assert.deepEqual(await (await deck.submit(yes)).json(), receipt);
  assert.deepEqual(await checkIn(skip), skipReceipt);
  for (const outcome of ['yes', 'no']) assert.equal((await deck.submit(answer(locked, outcome))).status, 409);
  for (const outcome of ['no_opportunity', 'skip'])
    await assert.rejects(checkIn(answer(locked, outcome)), { code: 'PT409' });

  const sameDayAnswer = new Date(+previousDay + 1000).toISOString();
  assert.equal((await deck.submit(answer(eligible, 'no', sameDayAnswer))).status, 409);
  await assert.rejects(checkIn(answer(eligible, 'no_opportunity', sameDayAnswer)), { code: 'PT409' });
  await checkIn(answer(eligible, 'no_opportunity'));
  const [{ recall_learning_round: finished }] = await deck.call('recall_learning_round', { ...round, p_operation: 'finish' });
  assert.deepEqual(finished.items.map(i => i.answer), ['yes', 'skip', 'superseded', 'no_opportunity', 'superseded']);
  assert(finished.items[0].finished_at);
  assert.deepEqual((await db.query(`select action_count, superseded_count from flashcards_private.round_completions
    where owner_id=$1 and round_id=$2`, [deck.owner, locked.round_id])).rows, [{ action_count: 3, superseded_count: 2 }]);
});
