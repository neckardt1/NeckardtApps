begin;

-- Categories are metadata on the original card. Existing cards, schedules and receipts
-- retain their IDs. The empty category list is displayed as Uncategorized.
alter table flashcards_private.cards add column study_labels text[] not null default '{}';
alter table flashcards_private.practice_rounds
  add column independent boolean not null default false,
  add column selected_labels text[],
  add column released boolean not null default false;
drop index flashcards_private.practice_rounds_one_open;
create unique index practice_rounds_one_open on flashcards_private.practice_rounds(owner_id)
  where finished_at is null and not independent;
create index practice_rounds_saved on flashcards_private.practice_rounds(owner_id, opened_at desc)
  where finished_at is null;

create function flashcards_private.study_labels(labels text[]) returns text[]
language sql immutable parallel safe set search_path = '' as $$
  select case when cardinality(labels) = 0 then array['Uncategorized'] else labels end
$$;

-- The displayed account must still own the token at dispatch, including after another tab signs in.
create function flashcards_private.require_study_owner(p_owner uuid) returns void
language plpgsql stable security invoker set search_path = '' as $$
begin
  perform flashcards_private.require_browser_account();
  if p_owner is null or p_owner is distinct from auth.uid() then
    raise exception using errcode='42501',message='The signed-in account changed.';
  end if;
end $$;
revoke all on function flashcards_private.require_study_owner(uuid) from public,anon,authenticated,service_role;
grant execute on function flashcards_private.require_study_owner(uuid) to authenticated;

-- Shared by the preview and the manifest builder. Category membership never expands
-- a candidate into multiple rows. Real occasions keep their own check-in semantics.
create function flashcards_private.study_candidates(p_labels text[], p_one_per_action boolean, p_keep_primary boolean default false)
returns table (item_kind text, card_id uuid, revision integer, front text, back text,
  opportunity_id uuid, due_at timestamptz, paired_action boolean, priority_at timestamptz)
language plpgsql stable security definer set search_path = '' as $$
begin
  perform flashcards_private.require_browser_account();
  return query with eligible as (
    select 'action'::text kind, a.card_id, a.revision, a.prompt, a.cue, a.opportunity_id,
      null::timestamptz due, a.scheduled paired, a.available_at priority,
      row_number() over (partition by a.card_id order by a.available_at, a.opportunity_id) ordinal
    from flashcards_private.eligible_habit_actions() a
    union all
    select 'review', c.id, c.revision, c.front, c.back, null::uuid, c.due_at, false, c.due_at, 1
    from flashcards_private.cards c
    where c.owner_id = (select auth.uid()) and c.active and c.due_at <= now()
      and flashcards_private.recall_card_supported(c.owner_id,c.id)
  )
  select e.kind,e.card_id,e.revision,e.prompt,e.cue,e.opportunity_id,e.due,e.paired,e.priority
  from eligible e join flashcards_private.cards c on c.id=e.card_id and c.owner_id=(select auth.uid())
  where (not p_one_per_action or e.ordinal=1)
    and (p_labels is null or flashcards_private.study_labels(c.study_labels) && p_labels)
    and not exists (
      select 1 from flashcards_private.practice_rounds r join flashcards_private.round_items i using(owner_id,round_id)
      where r.owner_id=c.owner_id and r.finished_at is null and (not p_keep_primary or r.independent) and i.card_id=e.card_id and i.item_kind=e.kind
    );
end $$;

create function flashcards_private.build_study_round(p_id uuid,p_labels text[],p_size integer,p_independent boolean,p_legacy boolean)
returns uuid language plpgsql volatile set search_path = '' as $$
declare actor uuid := auth.uid();
begin
  insert into flashcards_private.practice_rounds(owner_id,round_id,independent,selected_labels)
    values(actor,p_id,p_independent,p_labels);
  insert into flashcards_private.round_items(owner_id,round_id,"position",item_kind,card_id,revision,front,back,opportunity_id,due_at,paired_action)
  select actor,p_id,(row_number() over w - 1)::integer,q.item_kind,q.card_id,q.revision,q.front,q.back,q.opportunity_id,q.due_at,q.paired_action
  from (
    select c.*,row_number() over(partition by c.item_kind order by c.priority_at,coalesce(c.opportunity_id,c.card_id)) ordinal
    from flashcards_private.study_candidates(p_labels,not p_legacy) c
  ) q
  where not p_legacy or q.ordinal <= case when q.item_kind='action' then 100 else p_size end
  window w as (order by q.item_kind,q.priority_at,coalesce(q.opportunity_id,q.card_id))
  order by q.item_kind,q.priority_at,coalesce(q.opportunity_id,q.card_id)
  limit case when p_legacy then 100+p_size else p_size end;
  if found then return p_id; end if;
  delete from flashcards_private.practice_rounds where owner_id=actor and round_id=p_id;
  return null;
end $$;

revoke all on function flashcards_private.study_labels(text[]),
  flashcards_private.study_candidates(text[],boolean,boolean),
  flashcards_private.build_study_round(uuid,text[],integer,boolean,boolean) from public,anon,authenticated,service_role;

grant execute on function flashcards_private.study_candidates(text[],boolean,boolean) to authenticated;

-- Cached clients resume their primary round. Exclude separately reserved prompts from their previews.
create or replace function public.recall_due(p_limit integer default 100)
returns table(card_id uuid,front text,back text,revision integer,due_at timestamptz)
language sql stable security invoker set search_path = '' as $$
  select c.card_id,c.front,c.back,c.revision,c.due_at from flashcards_private.study_candidates(null,false,true) c
  where c.item_kind='review' order by c.due_at,c.card_id limit least(100,greatest(1,coalesce(p_limit,100)))
$$;
create or replace function public.recall_action_queue(p_limit integer default 100)
returns table(opportunity_id uuid,card_id uuid,revision integer,prompt text,cue text,scheduled boolean)
language sql stable security invoker set search_path = '' as $$
  select c.opportunity_id,c.card_id,c.revision,c.front,c.back,c.paired_action from flashcards_private.study_candidates(null,false,true) c
  where c.item_kind='action' order by c.priority_at,c.opportunity_id limit least(100,greatest(1,coalesce(p_limit,100)))
$$;
create or replace function public.recall_opportunities(p_limit integer default 100)
returns table(opportunity_id uuid,card_id uuid,revision integer,prompt text,cue text)
language sql stable security invoker set search_path = '' as $$
  select c.opportunity_id,c.card_id,c.revision,c.front,c.back from flashcards_private.study_candidates(null,false,true) c
  where c.item_kind='action' and not c.paired_action order by c.priority_at,c.opportunity_id
  limit least(100,greatest(1,coalesce(p_limit,100)))
$$;
create or replace function public.demo_flashcards_due(p_limit integer default 5)
returns table(card_id uuid,front text,back text,revision integer,due_at timestamptz)
language sql stable security invoker set search_path = '' as $$
  select * from public.recall_due(least(5,greatest(1,coalesce(p_limit,5))))
$$;
create or replace function public.recall_round_preview()
returns table(due_reviews bigint,check_ins bigint,next_review_at timestamptz)
language sql stable security invoker set search_path = '' as $$
  select count(*) filter(where c.item_kind='review'),least(100,count(*) filter(where c.item_kind='action')),
    (select min(f.due_at) from flashcards_private.cards f where f.owner_id=(select auth.uid()) and f.active
      and f.kind in ('fact','habit-recall') and f.due_at>now())
  from flashcards_private.study_candidates(null,false,true) c
$$;

-- Keep the original primary round for cached clients. Finish continues to freeze the original receipts.
create or replace function flashcards_private.request_round(p_action text, p_round_id uuid, p_review_limit integer default 5)
returns table (round_id uuid, finished_at timestamptz, "position" integer, item_kind text, event_id uuid,
  card_id uuid, revision integer, front text, back text, opportunity_id uuid, due_at timestamptz,
  answer text, answered_at timestamptz, paired_action boolean)
language plpgsql volatile security definer set search_path = '' as $$
declare
  actor uuid := auth.uid();
  chosen uuid;
  completed timestamptz;
begin
  if actor is null or not exists (
    select 1 from flashcards_private.app_owner e where e.owner_id = actor
  ) then
    raise exception using errcode = '42501', message = 'Deck enrollment required';
  end if;
  if p_action is null or p_action not in ('latest','open','finish')
     or (p_action <> 'latest' and p_round_id is null)
     or p_review_limit is null or p_review_limit not between 1 and 100 then
    raise exception using errcode = '22023', message = 'Invalid round request';
  end if;

  if p_action = 'latest' then
    select r.round_id into chosen from flashcards_private.practice_rounds r
      where r.owner_id = actor and not r.independent and not r.released
      order by (r.finished_at is null) desc, r.finished_at desc, r.opened_at desc, r.round_id desc limit 1;
  elsif p_action = 'open' then
    -- Serialize starts even when the deck has no round row yet.
    perform 1 from flashcards_private.app_owner e where e.owner_id = actor for update;
    select r.round_id into chosen from flashcards_private.practice_rounds r
      where r.owner_id = actor and not r.independent and (r.round_id = p_round_id or r.finished_at is null)
      order by (r.round_id = p_round_id) desc limit 1;
    -- An already-loaded legacy browser treats any finished, superseded item as a
    -- settled grade. Keep its original local outbox intact until it can load the
    -- owner-bound manifest and reconcile a release explicitly.
    if chosen=p_round_id and exists(select 1 from flashcards_private.practice_rounds r
        where r.owner_id=actor and r.round_id=chosen and r.released) then
      raise exception using errcode='PT409',message='This set ended on another device. Reload Habit Practice to sync saved answers.';
    end if;
    if chosen is null then
      chosen := flashcards_private.build_study_round(p_round_id,null,p_review_limit,false,true);
    end if;
  else
    chosen := p_round_id;
    select r.finished_at into completed from flashcards_private.practice_rounds r
      where r.owner_id = actor and r.round_id = chosen for update;
    if not found then
      raise exception using errcode = 'PT404', message = 'Round not found';
    end if;
    if completed is null then
      update flashcards_private.round_items i
        set final_answer = m.answer, final_answered_at = m.answered_at
        from flashcards_private.round_manifest m
        where m.owner_id = actor and m.round_id = chosen
          and i.owner_id = m.owner_id and i.event_id = m.event_id;
      if exists (select 1 from flashcards_private.round_items i where i.owner_id = actor
                 and i.round_id = chosen and i.final_answer is null) then
        raise exception using errcode = 'PT409', message = 'Some responses are still pending';
      end if;
      completed := clock_timestamp();
      update flashcards_private.practice_rounds r set finished_at = completed
        where r.owner_id = actor and r.round_id = chosen;
      insert into flashcards_private.round_completions
        (owner_id, round_id, finished_at, review_count, action_count, superseded_count, outcomes)
      select actor, chosen, completed,
        coalesce(sum(t.n) filter (where t.kind = 'review' and t.answer <> 'superseded'),0)::integer,
        coalesce(sum(t.n) filter (where t.kind = 'action' and t.answer <> 'superseded'),0)::integer,
        coalesce(sum(t.n) filter (where t.answer = 'superseded'),0)::integer,
        coalesce(jsonb_object_agg(t.answer, t.n) filter (where t.answer <> 'superseded'),'{}'::jsonb)
      from (select i.item_kind as kind, i.final_answer as answer, count(*) as n
            from flashcards_private.round_items i where i.owner_id = actor and i.round_id = chosen
            group by i.item_kind, i.final_answer) t;
    end if;
  end if;
  return query select m.round_id, m.finished_at, m."position", m.item_kind, m.event_id, m.card_id,
    m.revision, m.front, m.back, m.opportunity_id, m.due_at,
    case when m.answer='released' then 'superseded' else m.answer end, m.answered_at, m.paired_action
    from flashcards_private.round_manifest m where m.owner_id = actor and m.round_id = chosen order by m."position";
end $$;
-- Use the existing authenticated browser boundary and owner-specific enrollment.
create function flashcards_private.study_home(p_owner uuid,p_labels text[])
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare actor uuid := auth.uid(); result jsonb;
begin
  perform flashcards_private.require_study_owner(p_owner);
  if not exists(select 1 from flashcards_private.app_owner where owner_id=actor) then
    raise exception using errcode='42501',message='Deck enrollment required';
  end if;
  with deck as materialized (
    select flashcards_private.study_labels(c.study_labels) labels,
      c.kind in ('habit-recall','fact') is_recall,
      case when c.last_review_at is null then 'new'
        when c.due_at-c.last_review_at >= interval '21 days' then 'long' else 'learning' end stage
    from flashcards_private.cards c where c.owner_id=actor
  ), groups as (
    select label, count(*) filter(where is_recall and stage='new') fresh,
      count(*) filter(where is_recall and stage='learning') learning,
      count(*) filter(where is_recall and stage='long') longer
    from deck cross join lateral (select distinct unnest(labels) label) membership group by label
  ), saved as (
    select r.round_id id, r.independent, r.selected_labels labels,r.opened_at,
      count(*) total, count(*) filter(where m.answer is not null and m.answer<>'superseded') answered,
      count(*) filter(where m.answer='superseded') superseded
    from flashcards_private.practice_rounds r join flashcards_private.round_manifest m using(owner_id,round_id)
    where r.owner_id=actor and r.finished_at is null group by r.owner_id,r.round_id
  ), ready as (select * from flashcards_private.study_candidates(p_labels,true)),
  today as (select (date_trunc('day', now() at time zone 'America/Los_Angeles') at time zone 'America/Los_Angeles') start_at)
  select jsonb_build_object(
    'guided_finished_at',(select max(r.finished_at) from flashcards_private.practice_rounds r where r.owner_id=actor
      and not r.independent and not r.released),
    'overall',(select jsonb_build_object('fresh',count(*) filter(where stage='new'),'learning',count(*) filter(where stage='learning'),
      'longer',count(*) filter(where stage='long')) from deck where is_recall),
    'categories',coalesce((select jsonb_agg(to_jsonb(g) order by label) from groups g),'[]'::jsonb),
    'rounds',coalesce((select jsonb_agg(to_jsonb(s) order by opened_at desc,id) from saved s),'[]'::jsonb),
    'next_review_at',(select min(c.due_at) from flashcards_private.cards c where c.owner_id=actor and c.active
      and c.kind in ('fact','habit-recall') and c.due_at>now() and (p_labels is null or flashcards_private.study_labels(c.study_labels) && p_labels)),
    'recalls',(select count(*) from ready where item_kind='review'), 'actions',(select count(*) from ready where item_kind='action'),
    'today_recalls',(select count(*) from flashcards_private.reviews v join flashcards_private.cards c on c.owner_id=v.owner_id and c.id=v.card_id
      where v.owner_id=actor and c.kind in ('fact','habit-recall') and v.reviewed_at >= (select start_at from today)),
    'today_actions',(select count(*) from flashcards_private.action_responses a where a.owner_id=actor and a.answered_at >= (select start_at from today))
  ) into result;
  return result;
end $$;

-- Newly requested sets use a cap on the complete prompt count. Existing sets always
-- reuse their frozen items; novel starts are serialized with starts from older clients.
create function flashcards_private.start_study_set(p_owner uuid,p_id uuid,p_labels text[],p_size integer,p_guided boolean)
returns uuid language plpgsql volatile security definer set search_path = '' as $$
declare actor uuid := auth.uid(); chosen uuid;
begin
  perform flashcards_private.require_study_owner(p_owner);
  perform 1 from flashcards_private.app_owner where owner_id=actor for update;
  if not found then raise exception using errcode='42501',message='Deck enrollment required'; end if;
  if p_id is null or p_size is null or p_size not between 1 and 100 or p_guided is null
      or (p_guided and p_labels is not null) then raise exception using errcode='22023',message='Invalid study set'; end if;
  select round_id into chosen from flashcards_private.practice_rounds
    where owner_id=actor and (round_id=p_id or (p_guided and not independent and finished_at is null))
    order by (round_id=p_id) desc limit 1;
  if found then return chosen; end if;
  return flashcards_private.build_study_round(p_id,p_labels,p_size,not p_guided,false);
end $$;

create function flashcards_private.study_manifest(p_owner uuid,p_id uuid)
returns setof flashcards_private.round_manifest language plpgsql stable security definer set search_path = '' as $$
begin
  perform flashcards_private.require_study_owner(p_owner);
  return query select m.* from flashcards_private.round_manifest m
    where m.owner_id=(select auth.uid()) and m.round_id=p_id order by m."position";
end $$;

create function public.recall_study_home(p_owner uuid,p_labels text[] default null) returns jsonb
language sql stable security invoker set search_path = '' as $$ select flashcards_private.study_home(p_owner,p_labels) $$;
create function public.recall_start_study_set(p_owner uuid,p_id uuid,p_size integer,p_guided boolean,p_labels text[] default null) returns uuid
language sql volatile security invoker set search_path = '' as $$ select flashcards_private.start_study_set(p_owner,p_id,p_labels,p_size,p_guided) $$;
create function public.recall_study_manifest(p_owner uuid,p_id uuid)
returns table(round_id uuid,finished_at timestamptz,"position" integer,item_kind text,event_id uuid,card_id uuid,
  revision integer,front text,back text,opportunity_id uuid,due_at timestamptz,answer text,answered_at timestamptz,paired_action boolean)
language sql stable security invoker set search_path = '' as $$
  select m.round_id,m.finished_at,m."position",m.item_kind,m.event_id,m.card_id,m.revision,m.front,m.back,
    m.opportunity_id,m.due_at,m.answer,m.answered_at,m.paired_action from flashcards_private.study_manifest(p_owner,p_id) m order by m."position"
$$;

-- A device may send an original, timely answer after another device released its set.
-- The usual card revision, opportunity and FSRS checks still run in the grading transaction.
create or replace function flashcards_private.guard_round_receipt()
returns trigger language plpgsql security invoker set search_path = '' as $$
declare
  answer_id uuid;
  target record;
  recorded_at timestamptz;
begin
  if tg_table_name = 'reviews' then
    answer_id := new.review_id;
    recorded_at := new.reviewed_at;
  else
    answer_id := new.action_id;
    recorded_at := new.answered_at;
  end if;

  select r.finished_at, r.released, i.final_answer, i.item_kind, i.paired_action, i.card_id, i.revision, i.opportunity_id
    into target
    from flashcards_private.round_items i
    join flashcards_private.practice_rounds r using (owner_id, round_id)
    where i.owner_id = new.owner_id and i.event_id = answer_id
    for share of r;
  if not found then return new; end if;
  if target.finished_at is not null and not (
    target.released and target.final_answer='released' and recorded_at <= target.finished_at
  ) then
    raise exception using errcode = 'PT409', message = 'Round is already finished';
  end if;
  if target.card_id <> new.card_id then
    raise exception using errcode = '22023', message = 'Answer belongs to a different card';
  end if;
  if tg_table_name = 'reviews' then
    -- A scheduled action records its own FSRS grade and opportunity receipt.
    if (target.item_kind <> 'review' and not target.paired_action)
       or target.revision <> new.card_revision then
      raise exception using errcode = '22023', message = 'Review does not match round item';
    end if;
  else
    if target.item_kind <> 'action' or target.opportunity_id <> new.opportunity_id
       or target.revision <> new.revision then
      raise exception using errcode = '22023', message = 'Opportunity does not match round item';
    end if;
  end if;
  if target.released and (tg_table_name='action_responses' or target.item_kind='review') then
    -- The receipt insert and this snapshot change succeed or roll back together.
    update flashcards_private.round_items set final_answer=case when tg_table_name='reviews'
      then to_jsonb(new)->>'grade' else to_jsonb(new)->>'outcome' end, final_answered_at=recorded_at
      where owner_id=new.owner_id and event_id=answer_id;
  end if;
  return new;
end $$;

-- A voluntary exit freezes the original manifest for other devices without grading unanswered cards
-- or emitting a round-completion notification. Its original event IDs remain available for replay.
create function flashcards_private.release_study_set(p_owner uuid,p_id uuid) returns uuid
language plpgsql volatile security definer set search_path = '' as $$
declare completed timestamptz;
begin
  perform flashcards_private.require_study_owner(p_owner);
  perform 1 from flashcards_private.app_owner where owner_id=p_owner for update;
  select r.finished_at into completed from flashcards_private.practice_rounds r
    where r.owner_id=p_owner and r.round_id=p_id for update;
  if not found then raise exception using errcode='PT404',message='Study set unavailable'; end if;
  if completed is null then
    -- A stale exit can race the final acknowledged grade. Finish it normally, including
    -- its one completion event, when every prompt is already settled.
    if (select bool_and(m.answer is not null) and bool_or(m.answer <> 'superseded')
        from flashcards_private.round_manifest m where m.owner_id=p_owner and m.round_id=p_id) then
      perform 1 from flashcards_private.request_round('finish',p_id);
      return p_id;
    end if;
    update flashcards_private.round_items i
      set final_answer=coalesce(m.answer,'released'),final_answered_at=m.answered_at
      from flashcards_private.round_manifest m
      where m.owner_id=p_owner and m.round_id=p_id and i.owner_id=m.owner_id and i.event_id=m.event_id;
    update flashcards_private.practice_rounds set finished_at=clock_timestamp(),released=true
      where owner_id=p_owner and round_id=p_id;
  end if;
  return p_id;
end $$;
create function public.recall_release_study_set(p_owner uuid,p_id uuid) returns uuid
language sql volatile security invoker set search_path = '' as $$ select flashcards_private.release_study_set(p_owner,p_id) $$;

-- Preserve the one-argument contract of deployed clients; new clients bind completion to their displayed account.
create function public.recall_finish_round(p_round_id uuid,p_owner uuid)
returns table (round_id uuid, finished_at timestamptz, "position" integer, item_kind text, event_id uuid,
  card_id uuid, revision integer, front text, back text, opportunity_id uuid, due_at timestamptz,
  answer text, answered_at timestamptz, paired_action boolean)
language plpgsql volatile security invoker set search_path = '' as $$
begin
  perform flashcards_private.require_study_owner(p_owner);
  perform 1 from flashcards_private.request_round('finish',p_round_id);
  return query select * from public.recall_study_manifest(p_owner,p_round_id) m order by m."position";
end $$;

-- Card details own label edits. An edit changes metadata on exactly one of the caller's
-- cards without altering its scheduling revision, its pair, or any saved manifests.
create function public.recall_card_categories(p_owner uuid,p_id uuid,p_labels text[] default null,p_expected text[] default null) returns text[]
language plpgsql volatile security invoker set search_path = '' as $$
declare labels text[];
begin
  perform flashcards_private.require_study_owner(p_owner);
  if p_labels is null then
    select c.study_labels into labels from flashcards_private.cards c where c.id=p_id and c.owner_id=(select auth.uid());
  else
    if p_expected is null or cardinality(p_labels)>16 or (cardinality(p_labels)>0 and array_ndims(p_labels)<>1) or exists(
      select 1 from unnest(p_labels) x where x is null or length(btrim(x)) not between 1 and 64 or lower(btrim(x))='uncategorized'
    ) then raise exception using errcode='22023',message='Use up to 16 category names of 1–64 characters'; end if;
    labels:=array(select distinct btrim(x) from unnest(p_labels) x order by 1);
    update flashcards_private.cards c set study_labels=labels
      where c.id=p_id and c.owner_id=(select auth.uid()) and (c.study_labels=p_expected or c.study_labels=labels)
      returning c.study_labels into labels;
    if not found then raise exception using errcode='PT409',message='Categories unavailable or changed. Reopen the editor.'; end if;
  end if;
  if not found then raise exception using errcode='PT404',message='Card unavailable'; end if;
  return labels;
end $$;
grant select(study_labels),update(study_labels) on flashcards_private.cards to authenticated;
revoke all on function flashcards_private.study_home(uuid,text[]),flashcards_private.start_study_set(uuid,uuid,text[],integer,boolean),
  flashcards_private.study_manifest(uuid,uuid),public.recall_study_home(uuid,text[]),public.recall_start_study_set(uuid,uuid,integer,boolean,text[]),
  public.recall_study_manifest(uuid,uuid),public.recall_card_categories(uuid,uuid,text[],text[]),public.recall_finish_round(uuid,uuid),
  flashcards_private.release_study_set(uuid,uuid),public.recall_release_study_set(uuid,uuid) from public,anon,authenticated,service_role;
grant execute on function flashcards_private.study_home(uuid,text[]),flashcards_private.start_study_set(uuid,uuid,text[],integer,boolean),
  flashcards_private.study_manifest(uuid,uuid),public.recall_study_home(uuid,text[]),public.recall_start_study_set(uuid,uuid,integer,boolean,text[]),
  public.recall_study_manifest(uuid,uuid),public.recall_card_categories(uuid,uuid,text[],text[]),public.recall_finish_round(uuid,uuid),
  flashcards_private.release_study_set(uuid,uuid),public.recall_release_study_set(uuid,uuid) to authenticated;
notify pgrst,'reload schema';
commit;
