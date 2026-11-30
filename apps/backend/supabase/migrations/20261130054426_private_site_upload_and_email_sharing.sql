begin;

alter table neckardt_mcp.account_apps drop constraint account_apps_app_check,
  add constraint account_apps_app_check check (app in ('habit_cards','tasks','sites'));

-- Offer the additional scope to existing suite registrations. Only the browser
-- consent flow can issue its receipt, and only a fresh token can present it.
insert into neckardt_mcp.account_apps(client_id,app)
  select c.client_id,'sites' from neckardt_mcp.clients c
  where (c.client_id,c.callback_url) in (
    ('99658a13-b445-411d-bcc8-6a01bc5358ff'::uuid,'https://chatgpt.com/connector/oauth/2ULNAMaEaROG'),
    ('2b48e1b6-1f01-44ca-9d86-7feeb15ccd10'::uuid,'https://agent.meta.ai/api/hatch/oauth/callback'))
    and c.owner_id is null and cardinality(c.data_tools)=0;

create or replace function public.neckardt_mcp_data(p_client uuid, p_actor uuid, operation text, args jsonb,
  p_session uuid default null, p_receipts uuid[] default null)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  allowed text[];
  cards jsonb;
  page_size integer;
  previous_client text;
  task_id text := args->>'task_id';
begin
  select c.data_tools into allowed from neckardt_mcp.clients c where c.client_id = p_client and c.owner_id = p_actor;
  if p_session is not null and cardinality(p_receipts)>0 then
    select coalesce(allowed, '{}'::text[]) || coalesce(array_agg(t.tool order by t.tool), '{}'::text[])
      into allowed from neckardt_mcp.app_sessions(p_actor,p_client) s
      cross join lateral unnest(case s.app
        when 'habit_cards' then array['get_cards','create_cards']
        when 'sites' then array['upload_private_site']
        when 'tasks' then array['list_tasks','create_task','update_task','complete_task','set_task_focus'] end) t(tool)
      where s.session_id=p_session and s.receipt = any(p_receipts);
  end if;
  if operation = 'tools/list' then return to_jsonb(coalesce(allowed, '{}'::text[])); end if;
  if allowed is null or operation is null or not (operation = any(allowed)) then
    raise exception using errcode = '42501', message = 'Tool unavailable.';
  end if;
  if operation in ('get_cards', 'create_cards') and not exists (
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

create function public.revoke_site_viewer(p_slug text, p_viewer uuid) returns void
language plpgsql security definer set search_path = '' as $$
declare actor uuid := neckardt_mcp.browser_owner();
begin
  perform 1 from public.sites where slug = p_slug and owner_id = actor for update;
  if not found then raise exception using errcode = '42501', message = 'Site unavailable.'; end if;
  delete from public.site_viewers where site_slug = p_slug and viewer_id = p_viewer;
end $$;

revoke all on function public.revoke_site_viewer(text,uuid) from public, anon, authenticated, service_role;
grant execute on function public.revoke_site_viewer(text,uuid) to authenticated;

create schema site_sharing;
revoke all on schema site_sharing from public, anon, authenticated, service_role;

-- A remembered address or an invitation confers no access. Only site_viewers does.
create table site_sharing.recipients (
  owner_id uuid references auth.users on delete cascade,
  viewer_id uuid references auth.users on delete cascade,
  email text not null,
  recipient_name text check (length(recipient_name) between 1 and 80),
  primary key (owner_id, viewer_id)
);
create table site_sharing.invitations (
  id uuid primary key default gen_random_uuid(),
  site_slug text not null references public.sites on delete cascade,
  owner_id uuid not null references auth.users on delete cascade,
  email text not null,
  recipient_name text check (length(recipient_name) between 1 and 80),
  unique (site_slug, email)
);
create index on site_sharing.invitations (email);
create index on site_sharing.invitations (owner_id);
alter table site_sharing.recipients enable row level security;
alter table site_sharing.invitations enable row level security;
revoke all on all tables in schema site_sharing from public, anon, authenticated, service_role;

-- Beta logins are managed in Supabase with Confirm email enabled. Admin Create
-- user confirms the account without setting email_verified on its email identity.
-- A requested email change is not the account's current login.
create function site_sharing.verified_viewer(address text) returns uuid
language plpgsql stable set search_path = '' as $$
begin
  return (select (array_agg(u.id))[1] from auth.users u
    join auth.identities i on i.user_id = u.id and i.provider = 'email'
    where i.email = address and lower(u.email) = address
      and u.email_confirmed_at is not null and u.is_anonymous is false and u.deleted_at is null
    having count(*) = 1);
end $$;

create function site_sharing.grant_viewer(owner_id uuid, slug text, viewer uuid, address text, recipient_name text)
returns void language sql set search_path = '' as $$
  insert into public.site_viewers(site_slug, viewer_id) values (slug, viewer) on conflict do nothing;
  insert into site_sharing.recipients as r values (owner_id, viewer, address, recipient_name)
    on conflict on constraint recipients_pkey do update set email = excluded.email,
      recipient_name = coalesce(excluded.recipient_name, r.recipient_name);
$$;
revoke all on all functions in schema site_sharing from public, anon, authenticated, service_role;

create function public.share_site_by_email(p_slug text, p_email text, p_known_viewer uuid default null, p_name text default null)
returns text language plpgsql security definer set search_path = '' as $$
declare actor uuid := neckardt_mcp.browser_owner(); address text := lower(btrim(p_email)); viewer uuid;
begin
  if address is null or length(address) > 254 or address !~ '^[^[:space:]@]+@[^[:space:]@]+$' then
    raise exception using errcode = '22023', message = 'Enter an email address.';
  end if;
  p_name := nullif(btrim(p_name), '');
  if length(p_name) > 80 then raise exception using errcode = '22023', message = 'Use a shorter name.'; end if;
  -- Serialize a share with the first verified sign-in even if they overlap.
  perform pg_advisory_xact_lock(hashtextextended(address, 0));
  perform 1 from public.sites where slug = p_slug and owner_id = actor for update;
  if not found then raise exception using errcode = '42501', message = 'Site unavailable.'; end if;

  viewer := site_sharing.verified_viewer(address);
  if p_known_viewer is not null and (p_known_viewer is distinct from viewer or not exists (
    select 1 from site_sharing.recipients r
    where r.owner_id = actor and r.viewer_id = p_known_viewer and r.email = address)) then
    raise exception using errcode = '22023', message = 'Enter the recipient’s current email address.';
  end if;
  if exists (select 1 from auth.users where id = actor and lower(email) = address) then
    raise exception using errcode = '22023', message = 'You already own this site.';
  end if;
  -- A repeated Share must not consume an existing invitation before the recipient signs in.
  if viewer is null or exists (select 1 from site_sharing.invitations i
    where i.site_slug = p_slug and i.owner_id = actor and i.email = address) then
    insert into site_sharing.invitations as i(site_slug, owner_id, email, recipient_name) values (p_slug, actor, address, p_name)
      on conflict (site_slug, email) do update set owner_id = excluded.owner_id,
        recipient_name = case when excluded.owner_id = i.owner_id then coalesce(excluded.recipient_name, i.recipient_name)
          else excluded.recipient_name end;
    return 'pending';
  end if;
  perform site_sharing.grant_viewer(actor, p_slug, viewer, address, p_name);
  delete from site_sharing.invitations where site_slug = p_slug and email = address;
  return 'granted';
end $$;

-- There is no caller-supplied identity, email, or site to claim.
create function public.claim_site_invitations() returns void
language plpgsql security definer set search_path = '' as $$
declare actor uuid := neckardt_mcp.browser_owner(); address text; slugs text[]; invitation record;
begin
  select lower(email) into address from auth.users where id = actor;
  if address is null then return; end if;
  perform pg_advisory_xact_lock(hashtextextended(address, 0));
  if not exists (select 1 from site_sharing.invitations where email = address)
     or site_sharing.verified_viewer(address) is distinct from actor then return; end if;
  -- Keep the same site locks and order as bulk revocation. A canceled invitation
  -- must still exist when consumed, and its issuer must still own the site.
  slugs := array(select s.slug from public.sites s join site_sharing.invitations i on i.site_slug = s.slug
    where i.email = address and i.owner_id = s.owner_id order by s.slug for update of s);
  for invitation in delete from site_sharing.invitations i using public.sites s
    where i.email = address and i.site_slug = any(slugs) and s.slug = i.site_slug and s.owner_id = i.owner_id
    returning i.owner_id, i.site_slug, i.recipient_name loop
    perform site_sharing.grant_viewer(invitation.owner_id, invitation.site_slug, actor, address, invitation.recipient_name);
  end loop;
end $$;

-- Return only this owner's remembered addresses, their actual memberships (which
-- may predate email sharing), and pending items. No lookup by typed text.
create type public.site_sharing_entry as (
  viewer_id uuid, email text, recipient_name text, site_slug text, site_title text, invitation_id uuid
);
create function public.site_sharing_overview() returns public.site_sharing_entry[]
language plpgsql stable security definer set search_path = '' as $$
declare actor uuid := neckardt_mcp.browser_owner();
begin
  -- One snapshot, including owners whose sharing history exceeds the API row limit.
  return array(
    with memberships as (
      select v.viewer_id, s.slug, s.title from public.sites s
      join public.site_viewers v on v.site_slug = s.slug where s.owner_id = actor
    ), known as (select r.* from site_sharing.recipients r where r.owner_id = actor),
    prior_viewers as (select viewer_id from memberships union select viewer_id from known),
    entries as (
      select coalesce(m.viewer_id, k.viewer_id), k.email, k.recipient_name, m.slug, m.title, null::uuid
        from memberships m full join known k using (viewer_id)
      union all
      select v.viewer_id, i.email, coalesce(k.recipient_name, i.recipient_name), s.slug, s.title, i.id
        from site_sharing.invitations i join public.sites s on s.slug = i.site_slug and s.owner_id = i.owner_id
        left join prior_viewers v on v.viewer_id = site_sharing.verified_viewer(i.email)
        left join known k on k.viewer_id = v.viewer_id
        where i.owner_id = actor
    )
    select row(e.*)::public.site_sharing_entry from entries e);
end $$;

create function public.cancel_site_invitation(p_invitation uuid) returns boolean
language plpgsql security definer set search_path = '' as $$
declare actor uuid := neckardt_mcp.browser_owner();
begin
  delete from site_sharing.invitations i using public.sites s where i.id = p_invitation
    and i.owner_id = actor and s.slug = i.site_slug and s.owner_id = actor;
  return found;
end $$;

-- An operator may have added a membership while an invitation was pending.
-- Removing the membership must also prevent that same site's later re-grant.
create function site_sharing.on_viewer_removed() returns trigger
language plpgsql set search_path = '' as $$
begin
  delete from site_sharing.invitations i using public.sites s
    where i.site_slug = old.site_slug and s.slug = i.site_slug and s.owner_id = i.owner_id
      and site_sharing.verified_viewer(i.email) = old.viewer_id;
  return old;
end $$;
revoke all on function site_sharing.on_viewer_removed() from public, anon, authenticated, service_role;
create trigger cancel_revoked_site_invitation after delete on public.site_viewers
  for each row execute function site_sharing.on_viewer_removed();

create function public.revoke_site_recipient(p_viewer uuid) returns void
language plpgsql security definer set search_path = '' as $$
declare actor uuid := neckardt_mcp.browser_owner();
begin
  perform 1 from public.sites where owner_id = actor order by slug for update;
  -- Pending rows belong to the caller and already contain an explicitly shared
  -- address. They may outlive the last membership, including a pre-existing membership.
  delete from site_sharing.invitations i where i.owner_id = actor and site_sharing.verified_viewer(i.email) = p_viewer;
  delete from public.site_viewers v using public.sites s
    where s.owner_id = actor and s.slug = v.site_slug and v.viewer_id = p_viewer;
end $$;

revoke all on function public.share_site_by_email(text,text,uuid,text), public.claim_site_invitations(),
  public.site_sharing_overview(), public.cancel_site_invitation(uuid), public.revoke_site_recipient(uuid)
  from public, anon, authenticated, service_role;
grant execute on function public.share_site_by_email(text,text,uuid,text), public.claim_site_invitations(),
  public.site_sharing_overview(), public.cancel_site_invitation(uuid), public.revoke_site_recipient(uuid)
  to authenticated;

notify pgrst, 'reload schema';
commit;
