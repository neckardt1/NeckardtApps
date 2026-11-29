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
    when 'create_task' then return jsonb_build_object('id', tasks_private.tasks_create(
      p_actor, (args->>'list_id')::uuid, (args->>'request_id')::uuid, args->'fields'));
    when 'update_task' then perform tasks_private.tasks_update(p_actor, (args->>'task_id')::uuid,
      (args->>'version')::integer, args->'fields');
    when 'complete_task' then perform tasks_private.tasks_complete(p_actor, (args->>'task_id')::uuid,
      (args->>'version')::integer);
    when 'set_task_focus' then perform tasks_private.tasks_focus(p_actor, (args->>'task_id')::uuid, args->>'state');
    else raise exception using errcode = '42501', message = 'Tool unavailable.';
  end case;
  return jsonb_build_object('id', args->>'task_id');
end $$;

-- Only the owner's first-party browser session may inspect or change membership.
create function public.manage_site_viewers(p_slug text, p_action text, p_viewer uuid default null)
returns uuid[] language plpgsql security definer set search_path = '' as $$
declare actor uuid := neckardt_mcp.browser_owner();
begin
  perform 1 from public.sites where slug=p_slug and owner_id=actor for update;
  if not found then
    raise exception using errcode='42501', message='Site unavailable.';
  end if;
  case p_action
    when 'grant' then
      if actor=p_viewer or not exists (select 1 from auth.users where id=p_viewer and is_anonymous is false) then
        raise exception using errcode='22023', message='Choose another signed-in account.';
      end if;
      insert into public.site_viewers(site_slug,viewer_id) values (p_slug,p_viewer) on conflict do nothing;
    when 'revoke' then
      delete from public.site_viewers where site_slug=p_slug and viewer_id=p_viewer;
    when 'list' then null;
    else raise exception using errcode='22023', message='Unknown sharing action.';
  end case;
  return array(select viewer_id from public.site_viewers where site_slug=p_slug order by viewer_id);
end $$;

revoke all on function public.manage_site_viewers(text,text,uuid) from public,anon,authenticated,service_role;
grant execute on function public.manage_site_viewers(text,text,uuid) to authenticated;

notify pgrst, 'reload schema';
commit;
