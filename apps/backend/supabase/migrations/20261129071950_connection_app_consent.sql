begin;

-- Native OAuth grants cover identity. The only historical evidence of app consent
-- is session_apps, which already powers the token hook and MCP. Existing valid
-- receipts need zero writes; connection_options prompts for every missing scope.
create table neckardt_mcp.request_apps (
  authorization_id uuid not null references auth.oauth_authorizations(id) on delete cascade,
  app text not null, offer_id uuid not null, owner_id uuid not null, client_id uuid not null,
  callback_url text not null, consent_id uuid not null, granted_at timestamptz not null,
  primary key (authorization_id, app)
);
alter table neckardt_mcp.request_apps enable row level security;
revoke all on neckardt_mcp.request_apps from public, anon, authenticated, service_role;

-- Read the offered names while the request is pending. After native Allow,
-- record the exact displayed names before returning the code to its recipient.
create function public.neckardt_mcp_request_apps(p_request text, p_client uuid, p_callback text,
  p_allow text[] default null) returns text[]
language plpgsql security definer set search_path = '' as $$
declare
  actor uuid := neckardt_mcp.browser_owner();
  request record;
  names text[];
  offers uuid[];
begin
  select a.id, a.status, a.xmin as generation into request
  from auth.oauth_authorizations a
  join auth.oauth_clients ac on ac.id=a.client_id and ac.deleted_at is null
    and ac.registration_type='manual' and ac.client_type='public' and ac.token_endpoint_auth_method='none'
    and ac.redirect_uris=a.redirect_uri
  cross join lateral public.neckardt_mcp_client(a.client_id,actor,a.scope) c
  where a.authorization_id=p_request and a.user_id=actor and a.client_id=p_client
    and a.redirect_uri=p_callback and c.callback_url=p_callback and a.expires_at>clock_timestamp()
    and a.status::text=case when p_allow is null then 'pending' else 'approved' end
  for share of a;
  if not found then raise exception using errcode='PT409',message='Connection changed. Review a new request.'; end if;

  select coalesce(array_agg(app order by app),'{}'), array_agg(offer_id order by app)
  into names,offers from (
    select distinct on (o.app) o.app,o.offer_id from neckardt_mcp.account_apps o
    where o.client_id=p_client and (o.owner_id=actor or o.owner_id is null)
    order by o.app,o.owner_id nulls last
  ) offered;
  if p_allow is null then return names; end if;
  if p_allow is distinct from names or cardinality(names)=0 then
    raise exception using errcode='PT409',message='App access changed. Review a new request.';
  end if;
  -- GoTrue approves this request and creates/renews its native grant in one
  -- transaction. A silent redirect, revoke, or later regrant cannot substitute.
  insert into neckardt_mcp.request_apps
    select request.id, choice.app, choice.offer_id,actor,p_client,p_callback,g.id,g.granted_at
    from auth.oauth_consents g cross join unnest(names,offers) choice(app,offer_id)
    where g.user_id=actor and g.client_id=p_client and g.revoked_at is null and g.xmin=request.generation
    on conflict do nothing;
  if not found then raise exception using errcode='PT409',message='Review a new connection request.'; end if;
  return names;
end $$;
revoke all on function public.neckardt_mcp_request_apps(text,uuid,text,text[]) from public,anon,authenticated,service_role;
grant execute on function public.neckardt_mcp_request_apps(text,uuid,text,text[]) to authenticated;

-- GoTrue issues the token and consumes the exact authorization code in one
-- transaction. A transaction-local nonce connects those two events. The nonce
-- has no authority unless the code's own approval becomes a live session receipt.
create or replace function public.recall_canary_access_token_hook(event jsonb) returns jsonb
language plpgsql volatile security invoker set search_path = '' as $$
declare
  result jsonb := neckardt_mcp.recall_canary_access_token_hook(event);
  claims jsonb := result->'claims';
  receipts uuid[];
  nonce uuid;
begin
  if claims->>'role'='neckardt_apps_oauth' and claims->'neckardt_mcp' is not null then
    receipts := neckardt_mcp.token_receipts((claims->>'sub')::uuid,(claims->>'client_id')::uuid,(claims->>'session_id')::uuid);
    if event->>'authentication_method'='oauth_provider/authorization_code' then
      nonce := gen_random_uuid();
      perform set_config('neckardt_mcp.exchange',jsonb_build_object('session',claims->>'session_id',
        'client',claims->>'client_id','owner',claims->>'sub','nonce',nonce)::text,true);
      receipts := array_append(receipts,nonce);
    end if;
    if cardinality(receipts)>0 then
      result := jsonb_set(result,'{claims,neckardt_mcp,app_receipts}',to_jsonb(receipts));
    end if;
  end if;
  return result;
end $$;

create function neckardt_mcp.finish_request_app() returns trigger
language plpgsql security definer set search_path = '' as $$
declare exchange jsonb := nullif(current_setting('neckardt_mcp.exchange',true),'')::jsonb;
begin
  if (exchange->>'owner')::uuid=old.owner_id and (exchange->>'client')::uuid=old.client_id then
    insert into neckardt_mcp.session_apps(owner_id,client_id,app,session_id,consent_id,granted_at,callback_url,receipt,offer_id)
      select old.owner_id,s.client_id,s.app,s.session_id,s.consent_id,s.granted_at,s.callback_url,(exchange->>'nonce')::uuid,s.offer_id
      from neckardt_mcp.app_sessions(old.owner_id,old.client_id) s
      where s.session_id=(exchange->>'session')::uuid and s.consent_id=old.consent_id and s.granted_at=old.granted_at
        and s.callback_url=old.callback_url and s.offer_id=old.offer_id and s.app=old.app
      on conflict do nothing;
  end if;
  return null;
end $$;
revoke all on function neckardt_mcp.finish_request_app() from public,anon,authenticated,service_role;
create trigger finish_request_app after delete on neckardt_mcp.request_apps
  for each row execute function neckardt_mcp.finish_request_app();
notify pgrst, 'reload schema';
commit;
