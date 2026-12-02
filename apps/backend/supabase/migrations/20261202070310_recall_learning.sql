begin;

alter table flashcards_private.app_owner add column daily_new_limit integer not null default 5
  check (daily_new_limit between 0 and 100);
alter table flashcards_private.cards add column buried_on date;
alter table flashcards_private.round_items
  add column returning_card boolean not null default false,
  add column omitted text check (omitted in ('aside','undone'));
alter table flashcards_private.reviews
  add column previous_due_at timestamptz,
  add column previous_review_at timestamptz,
  add column previous_state jsonb;
create index reviews_owner_time on flashcards_private.reviews(owner_id,reviewed_at);

-- The grading transaction already holds the card lock. Capture the exact before-image,
-- including the original due time of a never-studied card, before FSRS advances it.
create function flashcards_private.capture_recall_schedule() returns trigger
language plpgsql set search_path = '' as $$
begin
  select c.due_at,c.last_review_at,c.scheduler_state
    into new.previous_due_at,new.previous_review_at,new.previous_state
  from flashcards_private.cards c where c.owner_id=new.owner_id and c.id=new.card_id
    and c.kind in ('fact','habit-recall');
  if found and exists (select from flashcards_private.round_items i
    where i.owner_id=new.owner_id and i.event_id=new.review_id and i.omitted is not null) then
    raise exception using errcode='PT409',message='This attempt is closed.';
  end if;
  return new;
end $$;
revoke all on function flashcards_private.capture_recall_schedule() from public,anon,authenticated,service_role;
create trigger capture_recall_schedule before insert on flashcards_private.reviews
  for each row execute function flashcards_private.capture_recall_schedule();

create function flashcards_private.study_day(at_time timestamptz) returns date
language sql immutable parallel safe set search_path = '' as $$
  select (at_time at time zone 'America/Los_Angeles')::date
$$;

-- Count a first grade once in the owner's Pacific day. Reserve places for ungraded
-- new cards in open sets, even when those sets were started on another device.
create function flashcards_private.new_card_budget(p_owner uuid,p_keep_primary boolean default false)
returns table (daily_limit integer, introduced integer, remaining integer)
language sql stable set search_path = '' as $$
  with used as (
    select count(distinct v.card_id)::integer n from flashcards_private.reviews v
    join flashcards_private.cards c on (c.owner_id,c.id)=(v.owner_id,v.card_id)
    where v.owner_id=p_owner and c.kind in ('fact','habit-recall')
      and v.fsrs_log->>'state'='0'
      and v.reviewed_at >= flashcards_private.study_day(now())::timestamp at time zone 'America/Los_Angeles'
  ), reserved as (
    select count(distinct i.card_id)::integer n from flashcards_private.practice_rounds r
    join flashcards_private.round_items i using(owner_id,round_id)
    join flashcards_private.cards c on (c.owner_id,c.id)=(i.owner_id,i.card_id)
    where r.owner_id=p_owner and r.finished_at is null and (not p_keep_primary or r.independent)
      and i.item_kind='review' and i.omitted is null
      and c.last_review_at is null and c.active and c.revision=i.revision
  )
  select e.daily_new_limit,used.n,greatest(0,e.daily_new_limit-used.n-reserved.n)
    from flashcards_private.app_owner e,used,reserved where e.owner_id=p_owner
$$;
revoke all on function flashcards_private.new_card_budget(uuid,boolean),flashcards_private.study_day(timestamptz)
  from public,anon,authenticated,service_role;

-- Keep the same action reservations and category rules. Apply the introduction
-- budget only after excluding other saved sets and filtering by the chosen labels.
create or replace function flashcards_private.study_candidates(p_labels text[], p_one_per_action boolean, p_keep_primary boolean default false)
returns table (item_kind text, card_id uuid, revision integer, front text, back text,
  opportunity_id uuid, due_at timestamptz, paired_action boolean, priority_at timestamptz)
language plpgsql stable security definer set search_path = '' as $$
begin
  perform flashcards_private.require_browser_account();
  return query with logged as materialized (
    select * from flashcards_private.eligible_habit_actions()
  ), eligible as (
    select 'action'::text kind, a.card_id, a.revision, a.prompt, a.cue, a.opportunity_id,
      null::timestamptz due, a.scheduled paired, a.available_at priority,
      row_number() over (partition by a.card_id order by a.available_at, a.opportunity_id) ordinal
    from logged a
    union all
    select 'action', c.id, c.revision, c.front, cue.front, null::uuid,
      null::timestamptz, true, c.due_at, 1
    from flashcards_private.cards c
    join flashcards_private.cards cue on (cue.owner_id,cue.id)=(c.owner_id,c.cue_card_id)
    where c.owner_id=(select auth.uid()) and c.active and cue.active and c.due_at<=now()
      and not exists (select from logged a where a.card_id=c.id)
      and not exists (
        select from flashcards_private.action_opportunities o where o.owner_id=c.owner_id and o.card_id=c.id
          and o.due_checkin_day=(now() at time zone 'America/Los_Angeles')::date
      )
      and not exists (
        select from flashcards_private.action_responses r where r.owner_id=c.owner_id and r.card_id=c.id
          and r.answered_at >= date_trunc('day',now() at time zone 'America/Los_Angeles') at time zone 'America/Los_Angeles'
      )
    union all
    select 'review', c.id, c.revision, c.front, c.back, null::uuid, c.due_at, false, c.due_at, 1
    from flashcards_private.cards c
    where c.owner_id = (select auth.uid()) and c.active and c.due_at <= now()
      and flashcards_private.recall_card_supported(c.owner_id,c.id)
  ), selected as (
    select e.*,e.kind='review' and c.last_review_at is null as is_new
    from eligible e join flashcards_private.cards c on c.id=e.card_id and c.owner_id=(select auth.uid())
    where (not p_one_per_action or e.ordinal=1)
      and (e.kind<>'review' or c.buried_on is distinct from flashcards_private.study_day(now()))
      and (p_labels is null or flashcards_private.study_labels(c.study_labels) && p_labels)
      and not exists (
        select 1 from flashcards_private.practice_rounds r join flashcards_private.round_items i using(owner_id,round_id)
        where r.owner_id=c.owner_id and r.finished_at is null and (not p_keep_primary or r.independent) and i.card_id=e.card_id and i.item_kind=e.kind
          and not exists (select from flashcards_private.round_items retired
            where retired.owner_id=i.owner_id and retired.round_id=i.round_id and retired.card_id=i.card_id
              and retired.item_kind='review' and retired.omitted='aside' and i.item_kind='review')
      )
  ), ranked as (
    select s.*,row_number() over(partition by s.is_new order by s.due,s.card_id) as new_position
    from selected s
  )
  select r.kind,r.card_id,r.revision,r.prompt,r.cue,r.opportunity_id,r.due,r.paired,
    case when r.is_new then 'infinity'::timestamptz else r.priority end
    from ranked r where not r.is_new or r.new_position <=
      (select b.remaining from flashcards_private.new_card_budget((select auth.uid()),p_keep_primary) b);
end $$;

create or replace function flashcards_private.build_study_round(p_id uuid,p_labels text[],p_size integer,p_independent boolean,p_legacy boolean)
returns uuid language plpgsql volatile set search_path = '' as $$
declare actor uuid := auth.uid();
begin
  insert into flashcards_private.practice_rounds(owner_id,round_id,independent,selected_labels)
    values(actor,p_id,p_independent,p_labels);
  insert into flashcards_private.round_items(owner_id,round_id,"position",item_kind,card_id,revision,front,back,opportunity_id,due_at,paired_action)
  select actor,p_id,(row_number() over w - 1)::integer,q.item_kind,q.card_id,q.revision,q.front,q.back,q.opportunity_id,q.due_at,q.paired_action
  from (
    select c.*,row_number() over(partition by c.item_kind order by c.priority_at,c.due_at,coalesce(c.opportunity_id,c.card_id)) ordinal
    from flashcards_private.study_candidates(p_labels,not p_legacy) c
  ) q
  where not p_legacy or q.ordinal <= case when q.item_kind='action' then 100 else p_size end
  window w as (order by q.item_kind,q.priority_at,q.due_at,coalesce(q.opportunity_id,q.card_id))
  order by q.item_kind,q.priority_at,q.due_at,coalesce(q.opportunity_id,q.card_id)
  limit case when p_legacy then 100+p_size else p_size end;
  if found then return p_id; end if;
  delete from flashcards_private.practice_rounds where owner_id=actor and round_id=p_id;
  return null;
end $$;

create or replace function public.recall_due(p_limit integer default 100)
returns table(card_id uuid,front text,back text,revision integer,due_at timestamptz)
language sql stable security invoker set search_path = '' as $$
  select c.card_id,c.front,c.back,c.revision,c.due_at from flashcards_private.study_candidates(null,false,true) c
  where c.item_kind='review' order by c.priority_at,c.due_at,c.card_id limit least(100,greatest(1,coalesce(p_limit,100)))
$$;
create function flashcards_private.set_new_limit(p_owner uuid,p_limit integer) returns integer
language plpgsql set search_path = '' as $$
begin
  if p_limit is null or p_limit not between 0 and 100 then
    raise exception using errcode='22023',message='Choose 0 to 100 new cards per day.';
  end if;
  update flashcards_private.app_owner set daily_new_limit=p_limit where owner_id=p_owner;
  if not found then raise exception using errcode='42501',message='Deck enrollment required'; end if;
  return p_limit;
end $$;
create function public.recall_set_new_limit(p_owner uuid,p_limit integer) returns integer
language plpgsql security definer set search_path = '' as $$
begin
  perform flashcards_private.require_study_owner(p_owner);
  return flashcards_private.set_new_limit(p_owner,p_limit);
end $$;

-- Keep legacy manifests readable. A deliberately omitted attempt is settled without a grade.
create or replace view flashcards_private.round_manifest with (security_invoker = true) as
select i.owner_id, i.round_id, r.finished_at, i."position", i.item_kind, i.event_id,
  i.card_id, i.revision, i.front, i.back, i.opportunity_id, i.due_at,
  case
    when r.finished_at is not null then i.final_answer
    when i.omitted is not null then 'superseded'
    when v.review_id is not null then v.grade
    when a.action_id is not null then a.outcome
    when c.id is null or not c.active then 'superseded'
    when i.item_kind = 'review' and
      (c.revision <> i.revision or not flashcards_private.recall_card_supported(i.owner_id, i.card_id))
      then 'superseded'
    when i.item_kind = 'action' and
      (o.opportunity_id is null or not o.active or o.card_id <> i.card_id
       or o.available_at > now() or o.expires_at <= now()
       or (case when i.paired_action then c.revision else o.revision end) <> i.revision
       or (not i.paired_action and c.kind = 'habit-action' and c.cue_card_id is not null)
       or (i.paired_action and (c.kind <> 'habit-action' or c.due_at > now() or not exists (
         select 1 from flashcards_private.cards cue where cue.owner_id = i.owner_id
           and cue.id = c.cue_card_id and cue.kind = 'habit-recall' and cue.active)))
       or exists (select 1 from flashcards_private.action_responses other
                  where other.owner_id = i.owner_id and other.opportunity_id = i.opportunity_id
                    and (other.outcome in ('yes','no') or
                         (i.paired_action and other.outcome = 'no_opportunity'))))
      then 'superseded'
  end as answer,
  case when r.finished_at is not null then i.final_answered_at
       else coalesce(v.reviewed_at, a.answered_at) end as answered_at,
  i.paired_action,i.returning_card,i.omitted
from flashcards_private.round_items i
join flashcards_private.practice_rounds r using (owner_id, round_id)
left join flashcards_private.cards c on c.owner_id = i.owner_id and c.id = i.card_id
left join flashcards_private.action_opportunities o
  on o.owner_id = i.owner_id and o.opportunity_id = i.opportunity_id
left join flashcards_private.reviews v on i.item_kind = 'review' and v.owner_id = i.owner_id
  and v.review_id = i.event_id and v.card_id = i.card_id and v.card_revision = i.revision
left join flashcards_private.action_responses a on i.item_kind = 'action' and a.owner_id = i.owner_id
  and a.action_id = i.event_id and a.opportunity_id = i.opportunity_id
  and a.card_id = i.card_id and a.revision = i.revision;

create or replace function flashcards_private.recall_prepare_answer(
  p_owner uuid, p_review_id uuid, p_card_id uuid, p_revision integer, p_grade text, p_reviewed_at timestamptz,
  p_opportunity_id uuid default null
) returns table(kind text, review_id uuid, card_id uuid, revision integer, due_at timestamptz, scheduler_state jsonb)
language plpgsql volatile security definer set search_path = '' as $$
declare
  c flashcards_private.cards%rowtype;
  r flashcards_private.reviews%rowtype;
  a flashcards_private.action_responses%rowtype;
  o flashcards_private.action_opportunities%rowtype;
  restored_new boolean := false;
begin
  if not exists (select 1 from flashcards_private.app_owner e where e.owner_id=p_owner) then
    raise exception using errcode='42501', message='Deck enrollment required';
  end if;
  if p_review_id is null or p_card_id is null or p_revision is null or p_revision < 0
     or p_grade is null or p_grade not in ('miss','hard','medium','easy')
     or p_reviewed_at is null or not isfinite(p_reviewed_at) then
    raise exception using errcode='22023', message='Invalid answer';
  end if;
  select * into c from flashcards_private.cards x where x.owner_id=p_owner and x.id=p_card_id;
  if not found then raise exception using errcode='PT404', message='Card not found'; end if;

  -- Look for a receipt before any mutable eligibility check. Even if the card
  -- is edited, retired, or its opportunity expires, a lost ack is recoverable.
  select * into a from flashcards_private.action_responses x where x.owner_id=p_owner and x.action_id=p_review_id;
  select * into r from flashcards_private.reviews x where x.owner_id=p_owner and x.review_id=p_review_id;
  if found then
    if (r.card_id, r.card_revision, r.grade, r.reviewed_at, a.opportunity_id)
       is distinct from (p_card_id, p_revision, p_grade, p_reviewed_at, p_opportunity_id) then
      raise exception using errcode='22023', message='Answer ID already belongs to a different response';
    end if;
    return query select 'replay'::text, r.review_id, r.card_id, r.card_revision+1, r.next_due_at, null::jsonb;
    return;
  end if;
  if a.action_id is not null then
    raise exception using errcode='22023', message='Answer ID already belongs to a check-in';
  end if;
  if not c.active or c.revision<>p_revision then
    raise exception using errcode='PT409', message='Card changed';
  end if;
  if p_reviewed_at > now()+interval '5 minutes' or p_reviewed_at <= c.last_review_at then
    raise exception using errcode='22023', message='Invalid answer time';
  end if;
  if p_opportunity_id is null then
    if c.buried_on=flashcards_private.study_day(now()) then
      raise exception using errcode='PT409',message='Card set aside for today.';
    end if;
    if c.kind not in ('fact','habit-recall') then
      raise exception using errcode='22023', message='This card does not support memory grading';
    end if;
  else
    select * into o from flashcards_private.action_opportunities x
      where x.owner_id=p_owner and x.opportunity_id=p_opportunity_id and x.card_id=c.id;
    if not found then raise exception using errcode='PT404', message='Opportunity not found'; end if;
    if p_grade not in ('miss','medium') then
      raise exception using errcode='22023', message='A fresh action accepts only Yes or No';
    end if;
    if c.kind<>'habit-action' or c.cue_card_id is null or not o.active
       or c.due_at>now() or o.available_at>now()
       or not exists (select 1 from flashcards_private.cards cue where cue.owner_id=p_owner
         and cue.id=c.cue_card_id and cue.kind='habit-recall' and cue.active)
       or exists (select 1 from flashcards_private.action_responses x where x.owner_id=p_owner
         and x.opportunity_id=o.opportunity_id and x.outcome in ('yes','no','no_opportunity')) then
      raise exception using errcode='PT409', message='Action is no longer eligible';
    end if;
    if p_reviewed_at<o.available_at or p_reviewed_at>=o.expires_at then
      raise exception using errcode='22023', message='Answer was outside this opportunity';
    end if;
  end if;
  -- Undo restores a pristine card with a newer revision so queued stale answers
  -- cannot acquire the same revision again. Require evidence of that exact undo.
  if c.scheduler_state is null and c.last_review_at is null and c.revision >= 2 then
    select exists (select from flashcards_private.round_items i
      where i.owner_id=p_owner and i.card_id=c.id and i.revision=c.revision-2 and i.omitted='undone')
      into restored_new;
  end if;
  if c.scheduler_state is null and not restored_new and (c.revision<>0 or c.last_review_at is not null) then
    raise exception using errcode='22023', message='Missing schedule for previously reviewed card';
  elsif c.scheduler_state is not null and jsonb_typeof(c.scheduler_state)<>'object' then
    raise exception using errcode='22023', message='Invalid stored schedule';
  end if;
  return query select case when restored_new then 'restored_new_card' when c.scheduler_state is null then 'new_card' else 'studied_card' end,
    p_review_id, c.id, c.revision, c.due_at, c.scheduler_state;
end $$;

-- Intentional corrections stay in the manifest for offline clients and never count
-- as superseded responses or appear in an opted-in round debrief.
create function flashcards_private.finish_study_round(actor uuid,chosen uuid) returns void
language plpgsql set search_path = '' as $$
declare completed timestamptz;
begin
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
          from flashcards_private.round_items i where i.owner_id = actor and i.round_id = chosen and i.omitted is null
          group by i.item_kind, i.final_answer) t;
  end if;
end $$;
revoke all on function flashcards_private.finish_study_round(uuid,uuid) from public,anon,authenticated,service_role;

create or replace function flashcards_private.request_round(p_action text, p_round_id uuid, p_review_limit integer default 5)
returns table (round_id uuid, finished_at timestamptz, "position" integer, item_kind text, event_id uuid,
  card_id uuid, revision integer, front text, back text, opportunity_id uuid, due_at timestamptz,
  answer text, answered_at timestamptz, paired_action boolean)
language plpgsql volatile security definer set search_path = '' as $$
declare
  actor uuid := auth.uid();
  chosen uuid;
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
    perform flashcards_private.finish_study_round(actor,chosen);
  end if;
  return query select m.round_id, m.finished_at, m."position", m.item_kind, m.event_id, m.card_id,
    m.revision, m.front, m.back, m.opportunity_id, m.due_at,
    case when m.answer='released' then 'superseded' else m.answer end, m.answered_at, m.paired_action
    from flashcards_private.round_manifest m where m.owner_id = actor and m.round_id = chosen order by m."position";
end $$;

create or replace function public.habit_notify_rpc(action text, payload jsonb) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  actor uuid := (payload->>'owner_id')::uuid;
  key uuid := (payload->>'delivery_id')::uuid;
  response jsonb;
begin
  case action
  when 'subscribe' then
    if payload->>'expires_at' is null or (payload->>'expires_at')::timestamptz <= clock_timestamp() then
      raise exception using errcode = '22023', message = 'Invalid expiry';
    end if;
    delete from habit_notify.listeners where owner_id = actor and expires_at <= clock_timestamp();
    insert into habit_notify.listeners as l(owner_id,id,url,secret,expires_at) values
      (actor,payload->>'id',payload->>'url',payload->>'secret',(payload->>'expires_at')::timestamptz)
      on conflict (owner_id) do update set secret = excluded.secret, expires_at = excluded.expires_at
      where l.id = excluded.id and l.url = excluded.url;
    if not found then raise exception using errcode = 'PT409', message = 'A different Dot listener is active'; end if;
  when 'unsubscribe' then
    delete from habit_notify.listeners where owner_id = actor and id = payload->>'id';
  when 'claim' then
    -- A second pg_net request, including one racing the first, gets no payload.
    update habit_notify.deliveries d set state = 'claimed'
      from habit_notify.armed_rounds a join habit_notify.listeners l using (registration),
        flashcards_private.round_completions c
      where d.delivery_id = key and d.state = 'pending' and l.expires_at > clock_timestamp()
        and (a.owner_id, a.round_id) = (d.owner_id, d.round_id)
        and (c.owner_id, c.round_id) = (d.owner_id, d.round_id)
      returning jsonb_build_object('delivery_id',key,'id',key,'url',l.url,'secret',l.secret,
        'subscription_id',l.id,'finished_at',c.finished_at,'review_count',c.review_count,
        'action_count',c.action_count,'superseded_count',c.superseded_count,'outcomes',
        (select coalesce(jsonb_object_agg(k,v),'{}'::jsonb) from jsonb_each(c.outcomes) as o(k,v)
         where k in ('miss','hard','medium','easy','yes','no','no_opportunity','skip')
           and jsonb_typeof(v) = 'number' and v::text ~ '^[0-9]{1,10}$')) ||
        case when a.share_items then jsonb_build_object(
          'round_id', c.round_id, 'items', (
            select coalesce(jsonb_agg(jsonb_build_object(
              'position', i.presentation_index, 'item_kind', i.item_kind, 'card_id', i.card_id,
              'card_name', coalesce(i.action_card_name, i.front), 'front', i.front, 'back', i.back, 'answer', i.final_answer,
              'grade', r.grade, 'answered_at', i.final_answered_at,
              'due_at', i.due_at, 'next_due_at', r.next_due_at
            ) order by i.presentation_index), '[]'::jsonb)
            from (
              select ri.*, row_number() over (
                order by case when exists (
                  select from flashcards_private.round_items repeat
                    where (repeat.owner_id,repeat.round_id)=(c.owner_id,c.round_id) and repeat.returning_card
                ) then ri.final_answered_at end nulls last, ri."position"
              ) - 1 as presentation_index
              from flashcards_private.round_items ri
              where (ri.owner_id,ri.round_id)=(c.owner_id,c.round_id) and ri.omitted is null
            ) i
            left join flashcards_private.reviews r
              on (r.owner_id, r.review_id, r.card_id, r.card_revision) =
                 (i.owner_id, i.event_id, i.card_id, i.revision)
              and (i.item_kind = 'review' or i.paired_action)
              and i.final_answer <> 'superseded'
          )
        ) else '{}'::jsonb end into response;
    return response;
  when 'ack' then
    update habit_notify.deliveries set http_status = (payload->>'http_status')::integer,
      state = case when (payload->>'http_status')::integer between 200 and 299 then 'accepted' else 'failed' end
      where delivery_id = key and state = 'claimed';
  else raise exception using errcode = '22023', message = 'Unknown notification operation';
  end case;
  return 'true'::jsonb;
end $$;

create function flashcards_private.saved_set_progress(actor uuid, p_memory_only boolean default false) returns jsonb
language sql stable set search_path = '' as $$
  with progress as (
    select m.owner_id,m.round_id,m.item_kind,
      case when m.item_kind='review' then m.card_id else m.event_id end as prompt,
      bool_or(m.answer is not null and m.answer not in ('superseded','released')) as answered,
      bool_and(m.answer is not distinct from 'superseded') and bool_or(m.omitted is null) as superseded,
      count(*) filter(where m.item_kind='review' and m.answer in ('miss','hard','medium','easy')) as attempts
    from flashcards_private.practice_rounds r join flashcards_private.round_manifest m using(owner_id,round_id)
    where r.owner_id=actor and r.finished_at is null and (not p_memory_only or m.item_kind='review')
    group by 1,2,3,4
  ), saved as (
    select r.round_id id, r.independent, r.selected_labels labels,r.opened_at,
      count(*) total, count(*) filter(where m.answered) answered,
      count(*) filter(where m.superseded) superseded, sum(m.attempts)::integer attempts
    from flashcards_private.practice_rounds r join progress m using(owner_id,round_id)
    where r.owner_id=actor and r.finished_at is null group by r.owner_id,r.round_id
  ) select coalesce((select jsonb_agg(to_jsonb(s) order by opened_at desc,id) from saved s),'[]'::jsonb)
$$;
create function flashcards_private.learning_summary(actor uuid) returns jsonb
language sql stable set search_path = '' as $$
  with days as materialized (
    -- Only the first retrieval of a day measures retention. Exclude first exposures
    -- from that denominator. Multiple forgotten attempts in one day count as one miss day.
    select v.card_id,flashcards_private.study_day(v.reviewed_at) as study_date,
      (array_agg(v.fsrs_log->>'state' order by v.reviewed_at,v.card_revision))[1] <> '0' as tested,
      (array_agg(v.grade order by v.reviewed_at,v.card_revision))[1] <> 'miss' as recalled,
      bool_or(v.grade='miss') as missed
    from flashcards_private.reviews v join flashcards_private.cards c on (c.owner_id,c.id)=(v.owner_id,v.card_id)
    where v.owner_id=actor and c.kind in ('fact','habit-recall')
      and v.reviewed_at >= (flashcards_private.study_day(now())-29)::timestamp at time zone 'America/Los_Angeles'
    group by 1,2
  ) select jsonb_build_object('daily_limit',b.daily_limit,'introduced',b.introduced,
      'retained',count(*) filter(where days.tested and days.recalled),'tested',count(*) filter(where days.tested),
      'rewrite',coalesce((select jsonb_agg(flag.card_id order by flag.card_id) from (
        select card_id from days where missed group by card_id having count(*) >= 3
      ) flag),'[]'::jsonb),
      'aside',coalesce((select jsonb_agg(c.id) from flashcards_private.cards c where c.owner_id=actor
        and c.kind in ('fact','habit-recall') and c.buried_on=flashcards_private.study_day(now())),'[]'::jsonb))
      from flashcards_private.new_card_budget(actor) b left join days on true group by b.daily_limit,b.introduced
$$;
revoke all on function flashcards_private.saved_set_progress(uuid,boolean),flashcards_private.learning_summary(uuid)
  from public,anon,authenticated,service_role;

create or replace function flashcards_private.study_home(p_owner uuid,p_labels text[])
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
  ), ready as (select * from flashcards_private.study_candidates(p_labels,true)),
  today as (select (date_trunc('day', now() at time zone 'America/Los_Angeles') at time zone 'America/Los_Angeles') start_at)
  select jsonb_build_object(
    'guided_finished_at',(select max(r.finished_at) from flashcards_private.practice_rounds r where r.owner_id=actor
      and not r.independent and not r.released),
    'learning',flashcards_private.learning_summary(actor),
    'overall',(select jsonb_build_object('fresh',count(*) filter(where stage='new'),'learning',count(*) filter(where stage='learning'),
      'longer',count(*) filter(where stage='long')) from deck where is_recall),
    'categories',coalesce((select jsonb_agg(to_jsonb(g) order by label) from groups g),'[]'::jsonb),
    'rounds',flashcards_private.saved_set_progress(actor),
    'next_review_at',(select min(c.due_at) from flashcards_private.cards c where c.owner_id=actor and c.active
      and c.kind in ('fact','habit-recall') and c.due_at>now() and c.buried_on is distinct from flashcards_private.study_day(now()) and (p_labels is null or flashcards_private.study_labels(c.study_labels) && p_labels)),
    'recalls',(select count(*) from ready where item_kind='review'), 'actions',(select count(*) from ready where item_kind='action'),
    'today_recalls',(select count(*) from flashcards_private.reviews v join flashcards_private.cards c on c.owner_id=v.owner_id and c.id=v.card_id
      where v.owner_id=actor and c.kind in ('fact','habit-recall') and v.reviewed_at >= (select start_at from today)),
    'today_actions',(select count(*) from flashcards_private.action_responses a where a.owner_id=actor and a.answered_at >= (select start_at from today))
  ) into result;
  return result;
end $$;

-- The latest acknowledged memory grade in this set. Check-ins, including paired
-- actions that also wrote an FSRS receipt, never enter the learning queue.
create function flashcards_private.last_set_grade(p_owner uuid,p_id uuid)
returns setof flashcards_private.reviews language sql stable set search_path = '' as $$
  select v.* from flashcards_private.round_items i join flashcards_private.reviews v
    on (v.owner_id,v.review_id)=(i.owner_id,i.event_id)
  where i.owner_id=p_owner and i.round_id=p_id and i.item_kind='review'
  order by v.recorded_at desc,v.reviewed_at desc,v.review_id limit 1
$$;
revoke all on function flashcards_private.last_set_grade(uuid,uuid) from public,anon,authenticated,service_role;

-- Both grade and correction lock the card before the round. A prior event ID is
-- permanently retired, even when undo restores the schedule of a brand-new card.
create function flashcards_private.correct_set_attempt(p_owner uuid,p_id uuid,p_event uuid,p_undo boolean)
returns void language plpgsql set search_path = '' as $$
declare
  item flashcards_private.round_items%rowtype;
  card flashcards_private.cards%rowtype;
  grade flashcards_private.reviews%rowtype;
  finished timestamptz;
begin
  select * into item from flashcards_private.round_items i
    where i.owner_id=p_owner and i.round_id=p_id and i.event_id=p_event and i.item_kind='review';
  if not found then raise exception using errcode='PT404',message='Recall attempt unavailable.'; end if;
  select * into strict card from flashcards_private.cards c where c.owner_id=p_owner and c.id=item.card_id for update;
  select r.finished_at into finished from flashcards_private.practice_rounds r
    where r.owner_id=p_owner and r.round_id=p_id for update;
  select * into strict item from flashcards_private.round_items i where i.owner_id=p_owner and i.event_id=p_event;
  if item.omitted = (case when p_undo then 'undone' else 'aside' end) then return; end if;
  if finished is not null or item.omitted is not null or not card.active then
    raise exception using errcode='PT409',message='This attempt changed. Refresh the set.';
  end if;
  if not p_undo then
    if card.revision<>item.revision then
      raise exception using errcode='PT409',message='This card already changed.';
    end if;
    update flashcards_private.cards set buried_on=flashcards_private.study_day(now())
      where owner_id=p_owner and id=card.id;
    update flashcards_private.round_items set omitted='aside' where owner_id=p_owner and event_id=p_event;
    return;
  end if;

  select * into grade from flashcards_private.last_set_grade(p_owner,p_id);
  if grade.review_id is distinct from p_event or grade.previous_due_at is null
     or card.buried_on=flashcards_private.study_day(now())
     or card.revision<>item.revision+1 then
    raise exception using errcode='PT409',message='Only the latest unchanged grade can be undone.';
  end if;
  delete from flashcards_private.reviews where owner_id=p_owner and review_id=p_event;
  update flashcards_private.cards set revision=card.revision+1,due_at=grade.previous_due_at,
      last_review_at=grade.previous_review_at,scheduler_state=grade.previous_state
    where owner_id=p_owner and id=card.id;
  update flashcards_private.round_items set omitted='undone'
    where owner_id=p_owner and round_id=p_id and card_id=card.id and item_kind='review'
      and (event_id=p_event or revision=card.revision);
  insert into flashcards_private.round_items(owner_id,round_id,"position",item_kind,card_id,revision,front,back,due_at,paired_action,returning_card)
    select p_owner,p_id,max(i."position")+1,'review',card.id,card.revision+1,
      card.front,card.back,grade.previous_due_at,false,true
    from flashcards_private.round_items i where i.owner_id=p_owner and i.round_id=p_id;
end $$;
revoke all on function flashcards_private.correct_set_attempt(uuid,uuid,uuid,boolean) from public,anon,authenticated,service_role;

-- A future step remains a scheduler due time until the user accepts it. The
-- ordinary Finish operation can therefore close a set without dropping a grade
-- or leaving a phantom attempt in the completion/debrief.
create function flashcards_private.learning_round(p_owner uuid,p_id uuid,p_operation text,p_event uuid)
returns jsonb language plpgsql set search_path = '' as $$
declare
  finished timestamptz;
  last_grade flashcards_private.reviews%rowtype;
  candidate record;
  pending boolean;
  pending_return boolean;
  waiting uuid;
  repeats integer := 0;
  undo_id uuid;
  items jsonb;
begin
  if p_operation is null or p_operation not in ('next','ahead','aside','undo','finish')
    or ((p_operation in ('next','finish')) <> (p_event is null)) then
    raise exception using errcode='22023',message='Invalid learning request.';
  end if;
  if p_operation='finish' then
    perform flashcards_private.finish_study_round(p_owner,p_id);
  elsif p_operation in ('aside','undo') then
    perform flashcards_private.correct_set_attempt(p_owner,p_id,p_event,p_operation='undo');
  end if;
  select r.finished_at into finished from flashcards_private.practice_rounds r
    where r.owner_id=p_owner and r.round_id=p_id for update;
  if not found then raise exception using errcode='PT404',message='Study set unavailable.'; end if;
  if finished is null then
    select * into last_grade from flashcards_private.last_set_grade(p_owner,p_id);
    if last_grade.previous_due_at is not null and exists (
      select from flashcards_private.cards c where c.owner_id=p_owner and c.id=last_grade.card_id
        and c.active and c.revision=last_grade.card_revision+1
        and c.buried_on is distinct from flashcards_private.study_day(now())
    ) then undo_id:=last_grade.review_id; end if;

    select count(*)>0,coalesce(bool_or(m.returning_card or m.item_kind='action'),false) into pending,pending_return
      from flashcards_private.round_manifest m
      where m.owner_id=p_owner and m.round_id=p_id and m.answer is null;
    select c.*,v.review_id as source,count(*) over() as retry_count into candidate
        from flashcards_private.round_items i join flashcards_private.reviews v
          on (v.owner_id,v.review_id)=(i.owner_id,i.event_id)
        join flashcards_private.cards c on (c.owner_id,c.id)=(v.owner_id,v.card_id)
        where i.owner_id=p_owner and i.round_id=p_id and i.item_kind='review' and c.active
          and not exists (select from flashcards_private.round_items retired where retired.owner_id=p_owner
            and retired.round_id=p_id and retired.card_id=c.id and retired.omitted='aside')
          and c.revision=v.card_revision+1 and c.scheduler_state->>'state' in ('1','3')
          and c.due_at<=now()+interval '20 minutes' and c.buried_on is distinct from flashcards_private.study_day(now())
        order by (c.due_at>now()),(c.id=last_grade.card_id),c.due_at,c.id limit 1;
    if found then
      repeats:=candidate.retry_count;
      if not pending_return then
        if (p_operation<>'ahead' and candidate.due_at<=now() and candidate.id<>last_grade.card_id)
           or (p_operation='ahead' and not pending and p_event=candidate.source) then
          insert into flashcards_private.round_items(owner_id,round_id,"position",item_kind,card_id,revision,front,back,due_at,paired_action,returning_card)
            select p_owner,p_id,max(i."position")+1,'review',candidate.id,candidate.revision,
              candidate.front,candidate.back,candidate.due_at,false,true
            from flashcards_private.round_items i where i.owner_id=p_owner and i.round_id=p_id;
        elsif not pending then
          waiting:=candidate.source;
        end if;
      end if;
    end if;
  end if;
  select jsonb_agg(to_jsonb(m) - 'owner_id'
    order by m."position") into items
    from flashcards_private.round_manifest m
    where m.owner_id=p_owner and m.round_id=p_id;
  return jsonb_build_object('items',items,'waiting',waiting,'repeats',repeats,'undo',undo_id);
end $$;
create function public.recall_learning_round(p_owner uuid,p_id uuid,p_operation text default 'next',p_event uuid default null)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
begin
  perform flashcards_private.require_study_owner(p_owner);
  return flashcards_private.learning_round(p_owner,p_id,p_operation,p_event);
end $$;
revoke all on function flashcards_private.learning_round(uuid,uuid,text,uuid),public.recall_learning_round(uuid,uuid,text,uuid),
  flashcards_private.set_new_limit(uuid,integer),public.recall_set_new_limit(uuid,integer) from public,anon,authenticated,service_role;
grant execute on function public.recall_learning_round(uuid,uuid,text,uuid),public.recall_set_new_limit(uuid,integer) to authenticated;

-- Use the existing verified client, live app receipt, connection and signed actor.
-- Account-bound integrations keep their explicitly registered operations.
create or replace function public.neckardt_mcp_data(p_client uuid, p_actor uuid, operation text, args jsonb,
  p_session uuid default null, p_receipts uuid[] default null)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  allowed text[];
  cards jsonb;
  page_size integer;
  previous_client text;
  learning jsonb;
  task_id text := args->>'task_id';
begin
  select c.data_tools into allowed from neckardt_mcp.clients c where c.client_id = p_client and c.owner_id = p_actor;
  if p_session is not null and cardinality(p_receipts)>0 then
    select coalesce(allowed, '{}'::text[]) || coalesce(array_agg(t.tool order by t.tool), '{}'::text[])
      into allowed from neckardt_mcp.app_sessions(p_actor,p_client) s
      cross join lateral unnest(case s.app
        when 'habit_cards' then array['get_cards','create_cards'] ||
          case when (s.client_id,s.callback_url) in (
            ('99658a13-b445-411d-bcc8-6a01bc5358ff'::uuid,'https://chatgpt.com/connector/oauth/2ULNAMaEaROG'),
            ('2b48e1b6-1f01-44ca-9d86-7feeb15ccd10'::uuid,'https://agent.meta.ai/api/hatch/oauth/callback')
          ) then array['get_habit_learning','set_habit_new_limit','review_habit_set'] else '{}'::text[] end
        when 'sites' then array['upload_private_site']
        when 'tasks' then array['list_tasks','create_task','update_task','complete_task','set_task_focus'] end) t(tool)
      where s.session_id=p_session and s.receipt = any(p_receipts);
  end if;
  if operation = 'tools/list' then return to_jsonb(coalesce(allowed, '{}'::text[])); end if;
  if allowed is null or operation is null or not (operation = any(allowed)) then
    raise exception using errcode = '42501', message = 'Tool unavailable.';
  end if;
  if operation in ('get_cards','create_cards','get_habit_learning','set_habit_new_limit','review_habit_set') and not exists (
      select 1 from flashcards_private.app_owner where owner_id = p_actor) then
    raise exception using errcode = '42501', message = 'Tool unavailable.';
  end if;
  -- The Edge verifier supplies p_client independently of the tool arguments.
  -- Restore the caller's setting on success. An error rolls back the local setting.
  if operation in ('create_task', 'update_task', 'complete_task', 'set_task_focus') then
    previous_client := current_setting('tasks_private.oauth_client_id', true);
    perform set_config('tasks_private.oauth_client_id', p_client::text, true);
  end if;
  case operation
    when 'upload_private_site' then
      if not exists (select 1 from auth.users where id=p_actor and is_anonymous is false) then
        raise exception using errcode='42501', message='Account unavailable.';
      end if;
      insert into public.sites(slug,title,owner_id) values(args->>'slug',args->>'title',p_actor);
      insert into public.site_pages(site_slug,path,title,html)
        values (args->>'slug','',args->>'title',args->>'html');
      insert into public.site_pages(site_slug,path,title,html)
        select args->>'slug',p.path,p.title,p.html from jsonb_to_recordset(args->'pages') p(path text,title text,html text);
      return jsonb_build_object('url','https://apps.neckardt.com/sites/' || (args->>'slug'));
    when 'get_habit_learning' then
      return jsonb_build_object('learning',flashcards_private.learning_summary(p_actor),
        'rounds',flashcards_private.saved_set_progress(p_actor,true));
    when 'set_habit_new_limit' then
      return jsonb_build_object('daily_limit',flashcards_private.set_new_limit(p_actor,(args->>'limit')::integer));
    when 'review_habit_set' then
      if not exists (select from flashcards_private.round_items i where i.owner_id=p_actor
          and i.round_id=(args->>'round_id')::uuid and i.item_kind='review') then
        raise exception using errcode='PT404',message='Recall set unavailable.';
      end if;
      learning := flashcards_private.learning_round(p_actor,(args->>'round_id')::uuid,args->>'operation',(args->>'event_id')::uuid);
      -- Keep recall order without exposing positions occupied by private check-ins.
      return jsonb_set(learning,'{items}',(
        select jsonb_agg(item - 'position' order by ordinal)
        from jsonb_array_elements(learning->'items') with ordinality as rows(item,ordinal)
        where item->>'item_kind'='review'
      ));
    when 'get_cards' then
      page_size := case when args ? 'ids' then 100 else least(100, greatest(1, coalesce((args->>'limit')::integer, 50))) end;
      cards := neckardt_mcp.read_cards(p_actor, case when args ? 'ids' then
        array(select jsonb_array_elements_text(args->'ids')::uuid) end, (args->>'after')::uuid, page_size + 1);
      if jsonb_array_length(cards) > page_size then
        cards := cards - page_size;
        return jsonb_build_object('cards', cards, 'next_after', cards->-1->>'id');
      end if;
      return jsonb_build_object('cards', cards, 'next_after', null);
    when 'create_cards' then return neckardt_mcp.create_cards(p_actor, args->'cards');
    when 'list_tasks' then return tasks_private.tasks_read(p_actor);
    when 'create_task' then task_id := tasks_private.tasks_create(
      p_actor, (args->>'list_id')::uuid, (args->>'request_id')::uuid, args->'fields')::text;
    when 'update_task' then perform tasks_private.tasks_update(p_actor, (args->>'task_id')::uuid,
      (args->>'version')::integer, args->'fields');
    when 'complete_task' then perform tasks_private.tasks_complete(p_actor, (args->>'task_id')::uuid,
      (args->>'version')::integer);
    when 'set_task_focus' then perform tasks_private.tasks_focus(p_actor, (args->>'task_id')::uuid, args->>'state');
    else raise exception using errcode = '42501', message = 'Tool unavailable.';
  end case;
  perform set_config('tasks_private.oauth_client_id', coalesce(previous_client, ''), true);
  return jsonb_build_object('id', task_id);
end $$;

notify pgrst,'reload schema';
commit;
