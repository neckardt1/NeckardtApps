import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import { readFile } from 'node:fs/promises';
import { test } from 'node:test';
import { PGlite } from '@electric-sql/pglite';
import { bootstrap, rpc } from '../../web/tests/paired-habit-browser.mjs';
import { gradeHandler, schedulerFor } from '../supabase/functions/recall-grade/grade.ts';
import * as fsrs from 'ts-fsrs';

test('a pre-upgrade primary round, grades and idempotent receipts survive independent labeled sets', async () => {
  const migration = '20261128204952_habits_study_sets.sql';
  const db = new PGlite(),
    owner = randomUUID(),
    other = randomUUID();
  try {
    await bootstrap(db, migration);
    await db.query('insert into auth.users(id) values($1),($2)', [owner, other]);
    await db.query(
      `insert into flashcards_private.cards(owner_id,front,back)
      select $1,'Sample '||i,'Answer' from generate_series(1,12) i`,
      [owner]
    );
    const original = await rpc(db, owner, 'recall_open_round', {
      p_round_id: randomUUID(),
      p_review_limit: 5
    });
    const card = original[0];
    const asService = async (name, args) => (await rpc(db, null, name, args))[0];
    const grade = gradeHandler({
      getOwner: async () => owner,
      schedule: schedulerFor(fsrs),
      prepare: (args) => asService('recall_prepare_answer', args),
      commit: (args) => asService('recall_commit_answer', args)
    });
    const payload = {
      review_id: card.event_id,
      card_id: card.card_id,
      revision: card.revision,
      grade: 'medium',
      reviewed_at: new Date().toISOString()
    };
    const submit = () =>
      grade(
        new Request('https://fixture.invalid/grade', {
          method: 'POST',
          headers: { Authorization: 'Bearer fixture' },
          body: JSON.stringify(payload)
        })
      );
    assert.equal((await submit()).status, 200);
    const before = await rpc(db, owner, 'recall_latest_round');
    const history = await db.query('select * from flashcards_private.reviews order by review_id');
    const schedule = await db.query(
      'select id,revision,due_at,scheduler_state,last_review_at from flashcards_private.cards order by id'
    );
    await db.exec(await readFile(new URL('../supabase/migrations/' + migration, import.meta.url), 'utf8'));
    assert.deepEqual(await rpc(db, owner, 'recall_latest_round'), before);
    assert.deepEqual(
      (await db.query('select * from flashcards_private.reviews order by review_id')).rows,
      history.rows
    );
    assert.deepEqual(
      (
        await db.query(
          'select id,revision,due_at,scheduler_state,last_review_at from flashcards_private.cards order by id'
        )
      ).rows,
      schedule.rows
    );
    const request = { p_id: randomUUID(), p_size: 3, p_guided: false };
    const create = async (args) =>
      (await rpc(db, owner, 'recall_start_study_set', args))[0].recall_start_study_set;
    const id = await create(request);
    assert.equal(await create(request), id);
    const fresh = await rpc(db, owner, 'recall_study_manifest', { p_id: id });
    assert.equal(fresh.length, 3);
    assert.equal(new Set([...fresh, ...before].map((i) => i.card_id)).size, 8);
    assert.deepEqual(await rpc(db, owner, 'recall_open_round', { p_round_id: randomUUID() }), before);
    assert.deepEqual(await rpc(db, other, 'recall_study_manifest', { p_id: id }), []);
    assert.equal((await submit()).status, 200);
    assert.deepEqual((await db.query('select * from flashcards_private.reviews')).rows, history.rows);
    // During a cross-tab sign-in change, the browser can dispatch A's request with B's credentials.
    for (const [name,args] of [
      ['recall_study_home',{}],['recall_start_study_set',{...request,p_labels:['A private label']}],
      ['recall_study_manifest',{p_id:id}],['recall_card_categories',{p_id:card.card_id}],
      ['recall_release_study_set',{p_id:id}],['recall_finish_round',{p_round_id:id}]
    ]) await assert.rejects(rpc(db,other,name,{...args,p_owner:owner}),{code:'42501'});
    assert.deepEqual((await rpc(db,other,'recall_study_home'))[0].recall_study_home.rounds,[]);
    const reserved = new Set(fresh.map(row=>row.card_id));
    assert((await rpc(db,owner,'recall_due')).every(row=>!reserved.has(row.card_id)));
    assert.equal((await rpc(db,owner,'recall_round_preview'))[0].due_reviews,8);
    await rpc(db,owner,'recall_release_study_set',{p_id:id});
    await rpc(db,owner,'recall_release_study_set',{p_id:id});
    assert.deepEqual(await rpc(db,owner,'recall_latest_round'),before);
    assert.equal((await rpc(db,owner,'recall_round_preview'))[0].due_reviews,11);
    assert.deepEqual((await db.query('select * from flashcards_private.reviews')).rows,history.rows);
    await rpc(db,owner,'recall_release_study_set',{p_id:original[0].round_id});
    await assert.rejects(rpc(db,owner,'recall_open_round',{p_round_id:original[0].round_id}),{code:'PT409'});
    const upgraded=await rpc(db,owner,'recall_study_manifest',{p_id:original[0].round_id});
    assert.equal(upgraded[0].event_id,card.event_id);
    assert.equal(upgraded[0].answer,'medium');
    assert.equal(upgraded[1].answer,'released');
    // If Finish and End arrive in either order after the last grade, both preserve
    // the ordinary completion and its one notification event.
    for (const releaseFirst of [true,false]) {
      const single=await create({p_id:randomUUID(),p_guided:false,p_size:1});
      const [item]=await rpc(db,owner,'recall_study_manifest',{p_id:single});
      const response=await grade(new Request('https://fixture.invalid/grade',{
        method:'POST',headers:{Authorization:'Bearer fixture'},body:JSON.stringify({...payload,
        review_id:item.event_id,card_id:item.card_id,revision:item.revision,reviewed_at:new Date().toISOString()})
      }));
      assert.equal(response.status,200);
      const finish=()=>rpc(db,owner,'recall_finish_round',{p_owner:owner,p_round_id:single});
      const release=()=>rpc(db,owner,'recall_release_study_set',{p_id:single});
      if (releaseFirst) { await release(); await finish(); }
      else { await finish(); await release(); }
      const {rows}=await db.query('select r.released,c.review_count from flashcards_private.practice_rounds r join flashcards_private.round_completions c using(owner_id,round_id) where r.owner_id=$1 and r.round_id=$2',[owner,single]);
      assert.deepEqual(rows,[{released:false,review_count:1}]);
    }
    await db.transaction(async (tx) => {
      await tx.exec('set local role authenticated');
      await tx.query("select set_config('request.jwt.claim.sub',$1,true)", [owner]);
      for (const extra of [{ is_anonymous: true }, { client_id: 'fixture-oauth' }]) {
        await tx.query("select set_config('request.jwt.claims',$1,true)", [
          JSON.stringify({
            sub: owner,
            role: 'authenticated',
            aud: 'authenticated',
            is_anonymous: false,
            ...extra
          })
        ]);
        for (const [name, argumentsSql] of [
          ['recall_study_home', 'auth.uid()'],
          ['recall_study_manifest', 'auth.uid(),gen_random_uuid()'],
          ['recall_start_study_set', 'auth.uid(),gen_random_uuid(),1,false'],
          ['recall_card_categories', 'auth.uid(),gen_random_uuid()'],
          ['recall_release_study_set','auth.uid(),gen_random_uuid()'],
          ['recall_finish_round','gen_random_uuid(),auth.uid()']
        ]) {
          await tx.exec('savepoint caller');
          await assert.rejects(tx.query('select public.' + name + '(' + argumentsSql + ')'), {
            code: '42501'
          });
          await tx.exec('rollback to savepoint caller');
        }
      }
    });
  } finally {
    await db.close();
  }
});
