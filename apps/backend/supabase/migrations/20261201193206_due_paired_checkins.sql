begin;

-- A scheduled question is a prompt to check for an occasion. Only an answer is evidence.
alter table flashcards_private.action_opportunities add column due_checkin_day date;
create unique index one_due_checkin_per_day on flashcards_private.action_opportunities(owner_id,card_id,due_checkin_day)
  where due_checkin_day is not null;
create index action_responses_card_time on flashcards_private.action_responses(owner_id,card_id,answered_at);

-- When both exist, use the explicitly logged occasion before an unanswered scheduled question.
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
        left join flashcards_private.cards cue_card on (cue_card.owner_id, cue_card.id) = (c.owner_id, c.cue_card_id)
       where o.owner_id = v_owner and o.active and c.active and o.available_at <= now()
         and (o.expires_at is null or o.expires_at > now())
         and (o.due_checkin_day is null or (o.due_checkin_day=(now() at time zone 'America/Los_Angeles')::date and not exists (
           select from flashcards_private.action_responses r
           where r.owner_id=o.owner_id and r.card_id=o.card_id and r.answered_at>=o.due_checkin_day::timestamp at time zone 'America/Los_Angeles'
         )))
         and (c.cue_card_id is null or
              (c.due_at <= now() and cue_card.active and cue_card.kind = 'habit-recall'))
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

-- Only the subset actually reserved needs an identity for the existing answer and retry paths.
-- Both set builders serialize starts on the owner's enrollment row.
create function flashcards_private.reserve_due_checkin() returns trigger
language plpgsql security invoker set search_path = '' as $$
declare
  seattle_day date := (now() at time zone 'America/Los_Angeles')::date;
begin
  insert into flashcards_private.action_opportunities(owner_id,card_id,revision,prompt,cue,available_at,due_checkin_day)
    values(new.owner_id,new.card_id,new.revision,new.front,new.back,
      now(),seattle_day)
    returning opportunity_id into new.opportunity_id;
  return new;
end $$;
revoke all on function flashcards_private.reserve_due_checkin() from public,anon,authenticated,service_role;
create trigger reserve_due_checkin before insert on flashcards_private.round_items
  for each row when (new.paired_action and new.opportunity_id is null)
  execute function flashcards_private.reserve_due_checkin();

-- Older queue-only clients can answer only a check-in with a persisted opportunity ID.
create or replace function public.recall_action_queue(p_limit integer default 100)
returns table(opportunity_id uuid,card_id uuid,revision integer,prompt text,cue text,scheduled boolean)
language sql stable security invoker set search_path = '' as $$
  select c.opportunity_id,c.card_id,c.revision,c.front,c.back,c.paired_action from flashcards_private.study_candidates(null,false,true) c
  where c.item_kind='action' and c.opportunity_id is not null order by c.priority_at,c.opportunity_id limit least(100,greatest(1,coalesce(p_limit,100)))
$$;
create or replace function public.recall_browse_cards(p_after uuid default null)
returns table(card_id uuid, front text, back text, kind text, active boolean, due_at timestamptz,
              cue_card_id uuid, check_in_available boolean)
language sql stable security invoker set search_path = '' as $$
  select flashcards_private.require_browser_account();
  select c.id, c.front, c.back, c.kind, c.active, c.due_at, c.cue_card_id,
         c.id in (select a.card_id from flashcards_private.study_candidates(null,true) a where a.item_kind='action')
  from flashcards_private.cards c
  where c.owner_id = (select auth.uid()) and (p_after is null or c.id > p_after)
  order by c.id limit 100
$$;

commit;
