begin;

-- Read the cue's grade history so a later review cannot postpone the unlock.
-- Undo removes the corresponding grade from this history.
create function flashcards_private.checkin_cue_ready(p_owner uuid, p_cue uuid, p_at timestamptz default now())
returns boolean language sql stable set search_path = '' as $$
  select exists (
    select from flashcards_private.cards cue
    join flashcards_private.reviews v on (v.owner_id,v.card_id)=(cue.owner_id,cue.id)
    where cue.owner_id=p_owner and cue.id=p_cue and cue.kind='habit-recall' and cue.active
      and flashcards_private.study_day(v.reviewed_at) < flashcards_private.study_day(p_at)
  )
$$;
revoke all on function flashcards_private.checkin_cue_ready(uuid,uuid,timestamptz)
  from public,anon,authenticated,service_role;

create or replace function flashcards_private.eligible_habit_actions()
returns table(opportunity_id uuid, card_id uuid, revision integer, prompt text, cue text, scheduled boolean, available_at timestamptz)
language plpgsql stable security definer set search_path = '' as $$
declare v_owner uuid := auth.uid();
begin
  if not exists (select 1 from flashcards_private.app_owner a where a.owner_id = v_owner) then
    raise exception using errcode = '42501', message = 'Deck enrollment required';
  end if;
  return query
    with candidates as (
      select o.opportunity_id, o.card_id,
             case when c.cue_card_id is null then o.revision else c.revision end as revision,
             o.prompt, o.cue, c.cue_card_id is not null as scheduled, o.available_at,
             row_number() over (partition by o.card_id order by o.due_checkin_day is not null, o.available_at, o.opportunity_id) as ordinal
        from flashcards_private.action_opportunities o
        join flashcards_private.cards c on (c.owner_id, c.id) = (o.owner_id, o.card_id)
       where o.owner_id = v_owner and o.active and c.active and o.available_at <= now()
         and (o.expires_at is null or o.expires_at > now())
         and (o.due_checkin_day is null or (o.due_checkin_day=(now() at time zone 'America/Los_Angeles')::date and not exists (
           select from flashcards_private.action_responses r
           where r.owner_id=o.owner_id and r.card_id=o.card_id and r.answered_at>=o.due_checkin_day::timestamp at time zone 'America/Los_Angeles'
         )))
         and (c.cue_card_id is null or
              (c.due_at <= now() and flashcards_private.checkin_cue_ready(c.owner_id,c.cue_card_id)))
         and not exists (
           select 1 from flashcards_private.action_responses r
            where (r.owner_id, r.opportunity_id) = (o.owner_id, o.opportunity_id)
              and (r.outcome in ('yes','no') or (c.cue_card_id is not null and (
                r.outcome = 'no_opportunity' or (r.outcome = 'skip' and
                  (r.answered_at at time zone 'America/Los_Angeles')::date >=
                  (now() at time zone 'America/Los_Angeles')::date)))))
    )
    select q.opportunity_id, q.card_id, q.revision, q.prompt, q.cue, q.scheduled, q.available_at
      from candidates q where not q.scheduled or q.ordinal = 1
     order by q.available_at, q.opportunity_id;
end $$;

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
    where c.owner_id=(select auth.uid()) and c.active and c.due_at<=now()
      and flashcards_private.checkin_cue_ready(c.owner_id,c.cue_card_id)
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

-- On resume, settle premature prompts through the existing superseded-item path.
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
       or (i.paired_action and (c.kind <> 'habit-action' or c.due_at > now() or
         not flashcards_private.checkin_cue_ready(i.owner_id,c.cue_card_id)))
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

-- Queued answers must have been eligible when answered. Both writers replay a
-- committed receipt before checking the cue.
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
       or not flashcards_private.checkin_cue_ready(p_owner,c.cue_card_id,least(p_reviewed_at,now()))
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

create or replace function flashcards_private.recall_check_in(
  p_action_id uuid,p_opportunity_id uuid,p_card_id uuid,p_revision integer,p_outcome text,p_answered_at timestamptz
) returns setof flashcards_private.action_responses language plpgsql volatile security definer set search_path = '' as $$
declare
  v_owner uuid := auth.uid();
  o flashcards_private.action_opportunities%rowtype;
  c flashcards_private.cards%rowtype;
  r flashcards_private.action_responses%rowtype;
begin
  if not exists (select 1 from flashcards_private.app_owner a where a.owner_id = v_owner) then
    raise exception using errcode='42501', message='Deck enrollment required';
  end if;
  -- Lock in the same order as the grading transaction.
  select * into c from flashcards_private.cards where owner_id=v_owner and id=p_card_id for update;
  if not found then raise exception using errcode='PT404', message='Card not found'; end if;
  if c.cue_card_id is null then
    perform flashcards_private.recall_record_legacy_action(
      p_action_id,p_opportunity_id,p_card_id,p_revision,p_outcome,p_answered_at);
    return query select a.* from flashcards_private.action_responses a
      where a.owner_id=v_owner and a.action_id=p_action_id;
    return;
  end if;
  select * into o from flashcards_private.action_opportunities
    where owner_id=v_owner and opportunity_id=p_opportunity_id for update;
  if not found then raise exception using errcode='PT404', message='Opportunity not found'; end if;
  select * into r from flashcards_private.action_responses where owner_id=v_owner and action_id=p_action_id;
  if found then
    if (r.opportunity_id,r.card_id,r.revision,r.outcome,r.answered_at)
      is distinct from (p_opportunity_id,p_card_id,p_revision,p_outcome,p_answered_at) then
      raise exception using errcode='22023',message='Action ID belongs to a different response';
    end if;
  else
    if p_action_id is null or p_outcome is null or p_outcome not in ('no_opportunity','skip') then
      raise exception using errcode='22023', message='Paired Yes and No require scheduled grading';
    end if;
    if not c.active or not o.active or o.card_id <> c.id or c.revision is distinct from p_revision
       or not flashcards_private.checkin_cue_ready(v_owner,c.cue_card_id,least(p_answered_at,now()))
       or exists (select 1 from flashcards_private.action_responses a where a.owner_id=v_owner
           and a.opportunity_id=o.opportunity_id and a.outcome in ('yes','no','no_opportunity')) then
      raise exception using errcode='PT409', message='Opportunity changed';
    end if;
    if p_answered_at is null or not isfinite(p_answered_at) or p_answered_at>now()+interval '5 minutes'
       or o.available_at>now() or p_answered_at<o.available_at
       or (o.expires_at is not null and p_answered_at>=o.expires_at) then
      raise exception using errcode='22023',message='Invalid opportunity response time';
    end if;
    insert into flashcards_private.action_responses(owner_id,action_id,opportunity_id,card_id,revision,outcome,answered_at)
      values(v_owner,p_action_id,p_opportunity_id,p_card_id,p_revision,p_outcome,p_answered_at) returning * into r;
  end if;
  return next r;
end $$;

commit;
