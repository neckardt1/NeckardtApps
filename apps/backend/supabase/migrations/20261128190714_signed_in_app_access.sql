begin;

-- The numbered slots identify the original Household and its two members.
-- An ordinary private list has no Household slot.
alter table tasks_private.lists alter column slot drop not null,
  drop constraint lists_check,
  add check ((slot is not distinct from 0) = (owner_id is null));
create or replace function tasks_private.visible_lists(p_actor uuid) returns uuid[]
language sql stable set search_path = '' as $$
  select array(select l.id from tasks_private.lists l
    where l.owner_id = p_actor or (l.slot = 0 and exists (
      select 1 from tasks_private.lists member where member.owner_id = p_actor and member.slot in (1, 2))))
$$;

-- Empty decks should disappear with their Auth accounts. Existing references
-- from cards and practice data still protect nonempty decks from deletion.
alter table flashcards_private.app_owner drop constraint app_owner_owner_id_fkey,
  add foreign key (owner_id) references auth.users(id) on delete cascade;

create function flashcards_private.provision_personal_apps() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  insert into flashcards_private.app_owner(owner_id) values (new.id) on conflict (owner_id) do nothing;
  insert into tasks_private.lists(owner_id) values (new.id) on conflict (owner_id) do nothing;
  return new;
end $$;
revoke all on function flashcards_private.provision_personal_apps() from public, anon, authenticated, service_role;
create trigger provision_personal_apps after insert or update of is_anonymous on auth.users
  for each row when (new.is_anonymous is false)
  execute function flashcards_private.provision_personal_apps();

insert into flashcards_private.app_owner(owner_id)
  select id from auth.users where is_anonymous is false
  on conflict (owner_id) do nothing;
insert into tasks_private.lists(owner_id)
  select id from auth.users where is_anonymous is false
  on conflict (owner_id) do nothing;

-- A permanent account can retain the UUID it used as a guest. Check the
-- current browser token before reading or changing its now-populated deck.
create function flashcards_private.require_browser_account() returns void
language plpgsql stable security invoker set search_path = '' as $$
declare claims jsonb := nullif(current_setting('request.jwt.claims', true),'')::jsonb;
begin
  if auth.uid() is null or claims->>'role' is distinct from 'authenticated' or claims->>'aud' is distinct from 'authenticated'
     or claims->'is_anonymous' is distinct from 'false'::jsonb or claims ? 'client_id'
     or claims->'amr' @> '[{"method":"oauth_provider/authorization_code"}]'::jsonb then
    raise exception using errcode='42501', message='Sign in to Habit Practice with your account.';
  end if;
end $$;
revoke all on function flashcards_private.require_browser_account() from public, anon, authenticated, service_role;
grant execute on function flashcards_private.require_browser_account() to authenticated;

create or replace function public.demo_flashcards_due(p_limit integer default 5)
returns table(card_id uuid, front text, back text, revision integer, due_at timestamptz)
language sql stable security invoker set search_path = '' as $$
  select flashcards_private.require_browser_account();
  select * from flashcards_private.recall_due(least(5,greatest(1,coalesce(p_limit,5))))
$$;

create or replace function public.recall_due(p_limit integer default 100)
returns table(card_id uuid, front text, back text, revision integer, due_at timestamptz)
language sql stable security invoker set search_path = '' as $$
  select flashcards_private.require_browser_account();
  select * from flashcards_private.recall_due(p_limit)
$$;

create or replace function public.recall_action_queue(p_limit integer default 100)
returns table(opportunity_id uuid, card_id uuid, revision integer, prompt text, cue text, scheduled boolean)
language sql stable security invoker set search_path = '' as $$
  select flashcards_private.require_browser_account();
  select * from flashcards_private.recall_action_queue(p_limit)
$$;

create or replace function public.recall_opportunities(p_limit integer default 100)
returns table(opportunity_id uuid, card_id uuid, revision integer, prompt text, cue text)
language sql stable security invoker set search_path = '' as $$
  select flashcards_private.require_browser_account();
  select * from flashcards_private.recall_opportunities(p_limit)
$$;

create or replace function public.recall_check_in(
  p_action_id uuid,p_opportunity_id uuid,p_card_id uuid,p_revision integer,p_outcome text,p_answered_at timestamptz
) returns table(action_id uuid, opportunity_id uuid, card_id uuid, revision integer, outcome text, answered_at timestamptz)
language sql volatile security invoker set search_path = '' as $$
  select flashcards_private.require_browser_account();
  select a.action_id, a.opportunity_id, a.card_id, a.revision, a.outcome, a.answered_at
    from flashcards_private.recall_check_in(p_action_id,p_opportunity_id,p_card_id,p_revision,p_outcome,p_answered_at) a
$$;

create or replace function public.recall_latest_round()
returns table (round_id uuid, finished_at timestamptz, "position" integer, item_kind text, event_id uuid,
  card_id uuid, revision integer, front text, back text, opportunity_id uuid, due_at timestamptz,
  answer text, answered_at timestamptz, paired_action boolean)
language sql volatile security invoker set search_path = '' as $$
  select flashcards_private.require_browser_account();
  select * from flashcards_private.request_round('latest', null::uuid) order by "position"
$$;

create or replace function public.recall_open_round(p_round_id uuid, p_review_limit integer default 5)
returns table (round_id uuid, finished_at timestamptz, "position" integer, item_kind text, event_id uuid,
  card_id uuid, revision integer, front text, back text, opportunity_id uuid, due_at timestamptz,
  answer text, answered_at timestamptz, paired_action boolean)
language sql volatile security invoker set search_path = '' as $$
  select flashcards_private.require_browser_account();
  select * from flashcards_private.request_round('open', p_round_id, p_review_limit) order by "position"
$$;

create or replace function public.recall_finish_round(p_round_id uuid)
returns table (round_id uuid, finished_at timestamptz, "position" integer, item_kind text, event_id uuid,
  card_id uuid, revision integer, front text, back text, opportunity_id uuid, due_at timestamptz,
  answer text, answered_at timestamptz, paired_action boolean)
language sql volatile security invoker set search_path = '' as $$
  select flashcards_private.require_browser_account();
  select * from flashcards_private.request_round('finish', p_round_id) order by "position"
$$;

create or replace function public.recall_browse_cards(p_after uuid default null)
returns table(card_id uuid, front text, back text, kind text, active boolean, due_at timestamptz,
              cue_card_id uuid, check_in_available boolean)
language sql stable security invoker set search_path = '' as $$
  select flashcards_private.require_browser_account();
  select c.id, c.front, c.back, c.kind, c.active, c.due_at, c.cue_card_id,
         c.id in (select a.card_id from flashcards_private.eligible_habit_actions() a)
  from flashcards_private.cards c
  where c.owner_id = (select auth.uid()) and (p_after is null or c.id > p_after)
  order by c.id limit 100
$$;

create or replace function public.recall_round_preview()
returns table(due_reviews bigint, check_ins bigint, next_review_at timestamptz)
language sql stable security invoker set search_path = '' as $$
  select flashcards_private.require_browser_account();
  select count(*) filter (where c.due_at <= now()),
         (select count(*) from flashcards_private.recall_action_queue(100)),
         min(c.due_at) filter (where c.due_at > now())
  from flashcards_private.cards c
  where c.owner_id = (select auth.uid()) and c.active and c.kind in ('fact', 'habit-recall')
$$;

create or replace function public.recall_set_cards_active(p_card_ids uuid[], p_active boolean)
returns integer language plpgsql volatile security invoker set search_path = '' as $$
declare
  actor uuid := auth.uid();
  matched integer;
begin
  perform flashcards_private.require_browser_account();
  if actor is null or not exists (select 1 from flashcards_private.app_owner o where o.owner_id = actor) then
    raise exception using errcode='42501', message='Deck enrollment required';
  end if;
  if p_active is null or coalesce(cardinality(p_card_ids), 0) = 0
     or array_ndims(p_card_ids) <> 1
     or cardinality(p_card_ids) <> (select count(distinct id) from unnest(p_card_ids) id) then
    raise exception using errcode='22023', message='Select distinct cards';
  end if;
  update flashcards_private.cards c set active = p_active
    where c.owner_id = actor and c.id = any(p_card_ids);
  get diagnostics matched = row_count;
  if matched <> cardinality(p_card_ids) then
    raise exception using errcode='22023', message='Selection unavailable';
  end if;
  return matched;
end
$$;

-- Each receipt is tied to an offer. Keep the original scoped offers and receipts,
-- and allow one integration-wide offer per app. Deleting either kind still cascades.
alter table neckardt_mcp.account_apps add column offer_id uuid not null default gen_random_uuid();
alter table neckardt_mcp.session_apps add column offer_id uuid,
  add foreign key (owner_id) references auth.users(id) on delete cascade;
update neckardt_mcp.session_apps s set offer_id = o.offer_id from neckardt_mcp.account_apps o
  where (s.owner_id,s.client_id,s.app) = (o.owner_id,o.client_id,o.app);
alter table neckardt_mcp.session_apps alter column offer_id set not null,
  drop constraint session_apps_owner_id_client_id_app_fkey;
alter table neckardt_mcp.account_apps drop constraint account_apps_pkey,
  add primary key (offer_id), alter column owner_id drop not null,
  add unique nulls not distinct (owner_id,client_id,app);
alter table neckardt_mcp.session_apps add foreign key (offer_id) references neckardt_mcp.account_apps on delete cascade;
create index session_apps_by_offer on neckardt_mcp.session_apps(offer_id);

-- Widen the link-only Muse registration in place only if its identity still matches.
-- A clean installation has no Muse registration until an operator registers it.
do $$
declare muse constant uuid := '2b48e1b6-1f01-44ca-9d86-7feeb15ccd10';
begin
  if exists (select 1 from neckardt_mcp.clients where client_id = muse) then
    update neckardt_mcp.clients c set owner_id = null
    where c.client_id = muse and c.callback_url = 'https://agent.meta.ai/api/hatch/oauth/callback'
      and c.scopes = array['openid'] and not c.subscriptions and cardinality(c.data_tools) = 0
      and exists (select 1 from auth.oauth_clients a where a.id=c.client_id and a.redirect_uris=c.callback_url
        and a.deleted_at is null and a.registration_type='manual' and a.client_type='public' and a.token_endpoint_auth_method='none');
    if not found then raise exception 'Muse registration changed. Review its identity and permissions before rollout.'; end if;
  end if;
end $$;

insert into neckardt_mcp.account_apps(client_id,app)
  select c.client_id, scope.app from neckardt_mcp.clients c
  cross join (values ('habit_cards'),('tasks')) scope(app)
  where (c.client_id,c.callback_url) in (
    ('99658a13-b445-411d-bcc8-6a01bc5358ff'::uuid,'https://chatgpt.com/connector/oauth/2ULNAMaEaROG'),
    ('2b48e1b6-1f01-44ca-9d86-7feeb15ccd10'::uuid,'https://agent.meta.ai/api/hatch/oauth/callback'))
    and c.owner_id is null and cardinality(c.data_tools)=0;

drop function neckardt_mcp.app_sessions(uuid,uuid);
create function neckardt_mcp.app_sessions(actor uuid, integration uuid default null)
returns table(client_id uuid, callback_url text, session_id uuid, connected_at timestamptz,
  consent_id uuid, granted_at timestamptz, app text, receipt uuid, offer_id uuid)
language plpgsql stable set search_path = '' as $$
begin
  return query select c.client_id, c.callback_url, s.id, s.created_at, g.id, g.granted_at, o.app, o.receipt, o.offer_id
  from neckardt_mcp.clients c
  join auth.oauth_clients ac on ac.id=c.client_id and ac.redirect_uris=c.callback_url and ac.deleted_at is null
    and ac.registration_type='manual' and ac.client_type='public' and ac.token_endpoint_auth_method='none'
  join auth.oauth_consents g on g.user_id=actor and g.client_id=c.client_id and g.revoked_at is null
  join auth.sessions s on s.user_id=actor and s.oauth_client_id=c.client_id and (s.not_after is null or s.not_after > now())
  cross join lateral (
    select distinct on (a.app) a.app, a.offer_id, accepted.receipt from neckardt_mcp.account_apps a
    left join neckardt_mcp.session_apps accepted on accepted.offer_id=a.offer_id and accepted.app=a.app
      and accepted.owner_id=actor and accepted.client_id=c.client_id and accepted.session_id=s.id
      and accepted.consent_id=g.id and accepted.granted_at=g.granted_at and accepted.callback_url=c.callback_url
    where a.client_id=c.client_id and (a.owner_id=actor or a.owner_id is null)
    order by a.app, accepted.receipt nulls last, a.owner_id nulls last
  ) o
  where (c.owner_id is null or c.owner_id=actor) and (integration is null or integration=c.client_id);
end
$$;
revoke all on function neckardt_mcp.app_sessions(uuid,uuid) from public, anon, authenticated, service_role;

create or replace function public.neckardt_mcp_allow_apps(p_client uuid,p_session uuid,p_consent uuid,
  p_granted_at timestamptz,p_callback text,p_apps text[]) returns void
language plpgsql security definer set search_path = '' as $$
declare actor uuid := neckardt_mcp.browser_owner(); matched integer;
begin
  with shown as (
    select s.* from neckardt_mcp.app_sessions(actor,p_client) s
    where s.session_id=p_session and s.consent_id=p_consent and s.granted_at=p_granted_at and s.callback_url=p_callback
  ), consented as (
    insert into neckardt_mcp.session_apps(owner_id,client_id,app,session_id,consent_id,granted_at,callback_url,receipt,offer_id)
      select actor,p_client,app,p_session,p_consent,p_granted_at,p_callback,coalesce(receipt,gen_random_uuid()),offer_id
      from shown where p_apps=(select array_agg(app order by app) from shown)
      on conflict (owner_id,client_id,app,session_id) do update set
        consent_id=excluded.consent_id, granted_at=excluded.granted_at, callback_url=excluded.callback_url,
        receipt=excluded.receipt, offer_id=excluded.offer_id
      returning 1
  ) select count(*) into matched from consented;
  if matched=0 then raise exception using errcode='PT409',message='Connection changed. Reload before allowing access.'; end if;
end $$;

notify pgrst, 'reload schema';
commit;
