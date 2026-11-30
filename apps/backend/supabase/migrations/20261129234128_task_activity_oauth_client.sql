begin;

-- Existing events keep NULL. Only new activity written through the service RPC
-- can carry an OAuth client ID; browser requests cannot set their attribution.
alter table tasks_private.activity add column oauth_client_id uuid;
alter table tasks_private.activity alter column oauth_client_id set default
  case when current_setting('role') = 'service_role'
    then nullif(current_setting('tasks_private.oauth_client_id', true), '')::uuid end;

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

commit;
