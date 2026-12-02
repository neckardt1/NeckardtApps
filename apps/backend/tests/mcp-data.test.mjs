import assert from "node:assert/strict";
import { randomUUID } from "node:crypto";
import { readFile, readdir } from "node:fs/promises";
import test from "node:test";
import { PGlite } from "@electric-sql/pglite";
import { createLocalJWKSet, decodeJwt, exportJWK, generateKeyPair, SignJWT } from "jose";
import { createHandler } from "../supabase/functions/neckardt-apps-mcp/server.ts";

test("signed suite MCP requests use the registered tools and isolated app data", async t => {
  const db = new PGlite();
  t.after(() => db.close());
  await db.exec(`
    create role anon; create role authenticated; create role supabase_auth_admin; create role service_role;
    create schema auth;
    create table auth.oauth_authorizations(id uuid primary key, authorization_id text unique, status text,
      client_id uuid, user_id uuid, redirect_uri text, scope text default 'openid', expires_at timestamptz default now()+interval '3 minutes');
    create table auth.users(id uuid primary key, is_anonymous boolean not null default false,
      email text, email_confirmed_at timestamptz, deleted_at timestamptz);
    create table auth.identities(user_id uuid, provider text, email text);
    create function auth.uid() returns uuid stable language sql as $$
      select (nullif(current_setting('request.jwt.claims',true),'')::jsonb->>'sub')::uuid
    $$;
    create table auth.oauth_clients(id uuid primary key, redirect_uris text, registration_type text default 'manual',
      client_type text default 'public', token_endpoint_auth_method text default 'none', deleted_at timestamptz);
    create table auth.sessions(id uuid primary key, user_id uuid, oauth_client_id uuid,
      created_at timestamptz default now(), not_after timestamptz);
    create table auth.oauth_consents(id uuid primary key, client_id uuid, user_id uuid,
      granted_at timestamptz default date_trunc('milliseconds',now()), revoked_at timestamptz);
    grant usage on schema auth to authenticated, supabase_auth_admin;
    grant select on auth.oauth_clients to supabase_auth_admin;
    grant delete on auth.oauth_authorizations to supabase_auth_admin;
    grant select (id) on auth.oauth_authorizations to supabase_auth_admin;
  `);
  const migrations = new URL("../supabase/migrations/", import.meta.url);
  const files = (await readdir(migrations)).filter(file => file.endsWith(".sql")).sort();
  const rollout = files.findIndex(file => file.endsWith("_signed_in_app_access.sql"));
  assert.ok(rollout > 0);
  for (const file of files.slice(0,rollout)) await db.exec(await readFile(new URL(file,migrations),"utf8"));

  const a = randomUUID(), b = randomUUID(), pilot = randomUUID(), writer = randomUUID(), reader = randomUUID();
  const [suite] = (await db.query("select client_id from neckardt_mcp.clients")).rows;
  const muse = "2b48e1b6-1f01-44ca-9d86-7feeb15ccd10", callback = "https://agent.meta.ai/api/hatch/oauth/callback";
  const all = ["get_cards","create_cards","list_tasks","create_task","update_task","complete_task","set_task_focus"];
  const fields = {title:"Fixture", plannedDate:null, plannedTime:null, deadlineDate:null, deadlineTime:null,
    showAfterDate:null, showAfterTime:null};
  await db.query("insert into auth.users(id) values ($1),($2)", [a,b]);
  await db.query("insert into flashcards_private.app_owner(owner_id) values ($1),($2)", [a,b]);
  await db.query("insert into tasks_private.lists(slot,owner_id) values (1,$1),(2,$2)", [a,b]);
  for (const [client,owner,tools] of [[pilot,null,[]],[writer,a,all],[reader,b,["get_cards","list_tasks"]]]) {
    await db.query(`insert into neckardt_mcp.clients(client_id,display_name,callback_url,owner_id,data_tools)
      values ($1,'Fixture','https://fixture.example.invalid/callback',$2,$3)`, [client,owner,tools]);
  }
  await db.query("insert into neckardt_mcp.clients(client_id,display_name,callback_url,owner_id) values ($1,'Muse',$2,$3)", [muse,callback,a]);
  await db.exec("insert into auth.oauth_clients(id,redirect_uris) select client_id,callback_url from neckardt_mcp.clients");
  const existingSession = randomUUID(), existingGrant = randomUUID(), existingReceipt = randomUUID();
  await db.query("insert into auth.sessions(id,user_id,oauth_client_id) values ($1,$2,$3)",[existingSession,a,muse]);
  await db.query("insert into auth.oauth_consents(id,user_id,client_id) values ($1,$2,$3)",[existingGrant,a,muse]);
  await db.query("insert into neckardt_mcp.account_apps values ($1,$2,'habit_cards')",[a,muse]);
  await db.query(`insert into neckardt_mcp.session_apps
    select $1,$2,'habit_cards',$3,id,granted_at,$4,$5 from auth.oauth_consents where id=$6`,
    [a,muse,existingSession,callback,existingReceipt,existingGrant]);
  for (const file of files.slice(rollout)) await db.exec(await readFile(new URL(file,migrations),"utf8"));
  const { publicKey, privateKey } = await generateKeyPair("ES256");
  const keys = createLocalJWKSet({ keys: [{ ...await exportJWK(publicKey), kid: "fixture" }] });
  // Use the hook's configured issuer to mint local fixture tokens. All transport and SQL run in process.
  const origin = "https://jjgepkhpvslqwzkquqaf.supabase.co";
  async function token(client, sub, session = randomUUID(), issuedAt = Math.floor(Date.now()/1000), method = "oauth_provider/authorization_code", consume) {
    const claims = { sub, client_id:client, iss:origin+"/auth/v1", aud:"authenticated", role:"authenticated",
      is_anonymous:false, scope:"openid", session_id:session };
    const issued = await db.transaction(async tx => {
      await tx.exec("set local role supabase_auth_admin");
      const result = await tx.query("select public.recall_canary_access_token_hook($1) as grant",
        [JSON.stringify({user_id:sub, authentication_method:method, claims})]);
      if (consume) await tx.query("delete from auth.oauth_authorizations where id=$1",[consume]);
      return result.rows[0].grant;
    });
    assert.ok(issued.claims, JSON.stringify(issued.error));
    return new SignJWT(issued.claims).setProtectedHeader({alg:"ES256",kid:"fixture"})
      .setIssuedAt(issuedAt).setExpirationTime("5m").sign(privateKey);
  }
  const dataRpc = (client, actor, operation, args, session = null, receipts = null) => db.transaction(async tx => {
    await tx.exec("set local role service_role");
    return (await tx.query("select public.neckardt_mcp_data($1,$2,$3,$4,$5,$6) as data",
      [client,actor,operation,JSON.stringify(args),session,receipts])).rows[0].data;
  });
  const learningTools = ["get_habit_learning","set_habit_new_limit","review_habit_set"];
  const suiteTools = [...all.slice(0,2),...learningTools,...all.slice(2),"upload_private_site"];
  const handler = createHandler(origin, keys, undefined, dataRpc);
  async function rpc(bearer, method, params) {
    const res = await handler(new Request(origin+"/functions/v1/neckardt-apps-mcp", {method:"POST",
      headers:{Accept:"application/json, text/event-stream", "Content-Type":"application/json",
        ...(bearer ? {Authorization:"Bearer "+bearer} : {})},
      body:JSON.stringify({jsonrpc:"2.0",id:1,method,params})}));
    return res.json();
  }
  const list = async bearer => (await rpc(bearer,"tools/list",{})).result.tools.map(t=>t.name);
  const call = (bearer,name,args={}) => rpc(bearer,"tools/call",{name,arguments:args});
  const ok = async (bearer,name,args) => {
    const {error,result} = await call(bearer,name,args);
    assert.ok(!error && !result.isError, JSON.stringify(error ?? result));
    return result.structuredContent;
  };
  const wa = await token(writer,a), rb = await token(reader,b);
  const schemaDenied = async (name,args) => assert.equal((await call(wa,name,args)).error.code,-32602);
  const denied = async (bearer,name,args) => assert.equal((await call(bearer,name,args)).result.isError,true);

  await t.test("discovery, direct calls, and consent respect per-client privileges", async () => {
    for (const bearer of [null,await token(suite.client_id,a),await token(pilot,a)]) {
      assert.deepEqual(await list(bearer),["get_habit_practice_link"]);
      await denied(bearer,"get_cards",{});
      await denied(bearer,"list_tasks",{});
    }
    assert.deepEqual(await list(wa),["get_habit_practice_link",...all]);
    assert.deepEqual(await list(rb),["get_habit_practice_link","get_cards","list_tasks"]);
    await assert.rejects(dataRpc(writer,b,"list_tasks",{}),{code:"42501"});
    await assert.rejects(db.query("update neckardt_mcp.clients set data_tools=$1 where client_id=$2",[all,pilot]));
    await assert.rejects(db.query("update neckardt_mcp.clients set owner_id=$1 where client_id=$2",[b,writer]));
    for (const role of ["anon","authenticated"])
      await assert.rejects(db.transaction(async tx => {
        await tx.exec("set local role "+role);
        await tx.query("select public.neckardt_mcp_data($1,$2,'list_tasks','{}')", [writer,a]);
      }),{code:"42501"});
    const consent = await db.transaction(async tx => {
      await tx.exec("set local role authenticated");
      await tx.query("select set_config('request.jwt.claims',$1,true)", [JSON.stringify({sub:a,is_anonymous:false})]);
      return tx.query("select data_tools from public.neckardt_mcp_client($1,$2,'openid')", [writer,a]);
    });
    assert.deepEqual(consent.rows[0].data_tools,all);
  });

  await t.test("an existing OAuth session gains only the app scopes its owner accepts on a fresh token", async () => {
    const client = pilot, session = randomUUID(), anotherSession = randomUUID(), grant = randomUUID();
    const insertSession = (id,owner) => db.query("insert into auth.sessions(id,user_id,oauth_client_id) values($1,$2,$3)",[id,owner,client]);
    await insertSession(session,a); await insertSession(anotherSession,a);
    await db.query("insert into auth.oauth_consents(id,user_id,client_id) values($1,$2,$3)",[grant,a,client]);
    await db.query("insert into neckardt_mcp.account_apps values($1,$2,'habit_cards')",[a,client]);
    const browserSession = randomUUID(), revokedBrowser = randomUUID();
    await db.query("insert into auth.sessions(id,user_id) values($1,$2)",[browserSession,a]);
    const manage = (owner, statement, params=[], extra={}) => db.transaction(async tx => {
      await tx.exec("set local role authenticated");
      await tx.query("select set_config('request.jwt.claims',$1,true)",[JSON.stringify({
        sub:owner,aud:"authenticated",role:"authenticated",is_anonymous:false,session_id:browserSession,...extra})]);
      return (await tx.query(statement,params)).rows;
    });
    const options = "select * from public.neckardt_mcp_connection_options()";
    const allow = "select public.neckardt_mcp_allow_apps($1,$2,$3,$4,$5,$6)";
    const [choice] = (await manage(a,options)).filter(o=>o.session_id===session);
    const params = [client,session,grant,choice.granted_at,choice.callback_url,choice.apps];
    assert.deepEqual(choice.apps,["habit_cards"]); assert.equal(choice.approved,false);
    const link = ["get_habit_practice_link"];
    assert.deepEqual(await list(await token(client,a,session)),link);
    const browserB = randomUUID();
    await db.query("insert into auth.sessions(id,user_id) values($1,$2)",[browserB,b]);
    assert.deepEqual(await manage(b,options,[],{session_id:browserB}),[]);
    await assert.rejects(manage(b,allow,params,{session_id:browserB}),{code:"PT409"});
    await assert.rejects(manage(a,allow,params,{client_id:client}),{code:"42501"});
    await assert.rejects(manage(a,allow,params,{amr:[{method:"oauth_provider/authorization_code"}]}),{code:"42501"});
    // A change in the displayed scopes or recipient invalidates the decision.
    await assert.rejects(manage(a,allow,[...params.slice(0,5),["habit_cards","tasks"]]),{code:"PT409"});
    await assert.rejects(manage(a,allow,[...params.slice(0,4),"https://other.invalid",choice.apps]),{code:"PT409"});
    for (const invalid of [revokedBrowser, null, session, browserB])
      await assert.rejects(manage(a,allow,params,{session_id:invalid}),{code:"42501"});
    const oldToken = await token(client,a,session,Math.floor(Date.now()/1000)+10);
    await manage(a,allow,params);
    assert.deepEqual(await list(oldToken),link);
    await denied(oldToken,"get_cards",{});
    assert.deepEqual(await list(await token(client,a,anotherSession)),link);
    assert.deepEqual(await list(await token(client,b,session)),link);
    const fresh = await token(client,a,session,undefined,"token_refresh");
    assert.deepEqual(await list(fresh),[...link,"get_cards","create_cards"]);
    assert.deepEqual((await ok(fresh,"get_cards",{})).cards,[]);
    await denied(fresh,"list_tasks",{});
    await db.query("insert into neckardt_mcp.account_apps values($1,$2,'tasks')",[a,client]);
    await assert.rejects(manage(a,allow,params),{code:"PT409"});
    assert.deepEqual(await list(fresh),[...link,"get_cards","create_cards"]);
    await manage(a,allow,[...params.slice(0,5),["habit_cards","tasks"]]);
    assert.deepEqual(await list(fresh),[...link,"get_cards","create_cards"]);
    const allFresh = await token(client,a,session,undefined,"token_refresh");
    assert.deepEqual(await list(allFresh),[...link,...all]);
    await db.query("delete from neckardt_mcp.account_apps where owner_id=$1 and client_id=$2 and app='tasks'",[a,client]);
    await denied(allFresh,"list_tasks",{});
    await db.query("update auth.oauth_consents set revoked_at=now() where id=$1",[grant]);
    assert.deepEqual(await list(allFresh),link);
    await denied(allFresh,"get_cards",{});
    assert.deepEqual((await manage(a,options)).filter(o=>o.client_id===client),[]);
    await db.query("update auth.oauth_consents set revoked_at=null, granted_at=granted_at+interval '1 second' where id=$1",[grant]);
    await denied(allFresh,"get_cards",{});
    const updated = (await manage(a,options)).find(row=>row.session_id===session);
    assert.equal(updated.approved,false);
    await manage(a,allow,[client,session,grant,updated.granted_at,updated.callback_url,updated.apps]);
    await denied(allFresh,"get_cards",{});
    assert.deepEqual(await list(await token(client,a,session,undefined,"token_refresh")),[...link,"get_cards","create_cards"]);
  });

  await t.test("Connect approves only the displayed apps for the exchanged code and isolates both accounts", async () => {
    const users = [randomUUID(),randomUUID()];
    await db.query("insert into auth.users(id) values ($1),($2)",users);
    assert.deepEqual(await list(await token(muse,a,existingSession)),["get_habit_practice_link","get_cards","create_cards",...learningTools]);
    const receipts = (await db.query("select receipt from neckardt_mcp.session_apps where session_id=$1",[existingSession])).rows;
    assert.equal(receipts[0].receipt,existingReceipt);
    const accounts = [];
    for (const [i,user] of users.entries()) {
      const client = [muse,suite.client_id][i], session = randomUUID(), browser = randomUUID(), grant = randomUUID();
      await db.query("insert into auth.sessions(id,user_id,oauth_client_id) values ($1,$2,$3),($4,$2,null)",[session,user,client,browser]);
      await db.query("insert into auth.oauth_consents(id,user_id,client_id) values ($1,$2,$3)",[grant,user,client]);
      const manage = (sql,args=[]) => db.transaction(async tx => {
        await tx.exec("set local role authenticated");
        await tx.query("select set_config('request.jwt.claims',$1,true)",[JSON.stringify({
          sub:user,aud:"authenticated",role:"authenticated",is_anonymous:false,session_id:browser})]);
        return (await tx.query(sql,args)).rows;
      });
      const request = randomUUID(), otherRequest = randomUUID();
      const [{callback_url}] = (await db.query("select callback_url from neckardt_mcp.clients where client_id=$1",[client])).rows;
      const input = [request,client,callback_url];
      const apps = ["habit_cards","sites","tasks"];
      const review = "select public.neckardt_mcp_request_apps($1,$2,$3) as apps";
      const allow = "select public.neckardt_mcp_request_apps($1,$2,$3,$4)";
      await db.query(`insert into auth.oauth_authorizations(id,authorization_id,status,client_id,user_id,redirect_uri)
        values ($1::uuid,$1::uuid::text,'pending',$3,$4,$5),($2::uuid,$2::uuid::text,'pending',$3,$4,$5)`,[request,otherRequest,client,user,callback_url]);
      assert.deepEqual((await manage(review,input))[0].apps,apps);
      await assert.rejects(manage(allow,[...input,apps]),{code:"PT409"});
      await assert.rejects(manage(review,[request,client,callback_url+"other"]),{code:"PT409"});
      await db.transaction(async tx => {
        await tx.query("update auth.oauth_authorizations set status='approved' where id=$1",[request]);
        await tx.query("update auth.oauth_consents set granted_at=now() where id=$1",[grant]);
      });
      await assert.rejects(manage(allow,[...input,["tasks"]]),{code:"PT409"});
      await manage(allow,[...input,apps]);
      // A simultaneous exchange by this same recipient cannot inherit the click.
      const otherSession = randomUUID();
      await db.query("insert into auth.sessions(id,user_id,oauth_client_id) values($1,$2,$3)",[otherSession,user,client]);
      const narrow = await token(client,user,otherSession,undefined,undefined,otherRequest);
      assert.deepEqual(await list(narrow),["get_habit_practice_link"]);
      const bearer = await token(client,user,session,undefined,undefined,request);
      assert.deepEqual(await list(await token(client,user,session,undefined,"token_refresh")),["get_habit_practice_link",...suiteTools]);
      assert.deepEqual(await list(narrow),["get_habit_practice_link"]);
      assert.deepEqual(await list(bearer),["get_habit_practice_link",...suiteTools]);
      const {lists} = await ok(bearer,"list_tasks");
      assert.deepEqual(lists.map(l=>l.kind),["private"]);
      const created = await ok(bearer,"create_task",{list_id:lists[0].id,request_id:randomUUID(),fields});
      const attribution = await db.query("select actor_id,oauth_client_id from tasks_private.activity where task_id=$1",[created.id]);
      assert.deepEqual(attribution.rows,[{actor_id:user,oauth_client_id:client}]);
      const card = {id:randomUUID(),front:"Private fixture?",back:"Private answer"};
      await ok(bearer,"create_cards",{approved_exact_wording:true,items:[{kind:"fact",card}]});
      accounts.push({bearer,card,list:lists[0].id,manage});
    }
    const [first,second] = accounts;
    const [owner,viewer] = users;
    const baseline = await ok(first.bearer,"get_habit_learning",{});
    assert.deepEqual(baseline.learning.rewrite,[]);
    assert.deepEqual(baseline.learning.aside,[]);
    assert.deepEqual(await ok(first.bearer,"set_habit_new_limit",{limit:2}),{daily_limit:2});
    assert.equal((await ok(second.bearer,"get_habit_learning",{})).learning.daily_limit,5);
    const roundId=randomUUID();
    await first.manage("select public.recall_start_study_set($1,$2,1,false)",[owner,roundId]);
    const actionSet=randomUUID();
    await db.query("insert into flashcards_private.practice_rounds(owner_id,round_id,independent) values($1,$2,true)",[owner,actionSet]);
    for (const [id,position] of [[roundId,1],[actionSet,0]]) {
      await db.query(`insert into flashcards_private.round_items(owner_id,round_id,"position",item_kind,card_id,revision,front,opportunity_id,paired_action)
        values($1,$2,$3,'action',$4,0,'Private check-in',$5,false)`,[owner,id,position,randomUUID(),randomUUID()]);
    }
    const summary=await ok(first.bearer,"get_habit_learning",{});
    assert.deepEqual(summary.rounds.map(r=>[r.id,r.total]),[[roundId,1]]);
    await denied(first.bearer,"review_habit_set",{round_id:actionSet,operation:"next"});
    const inspect={round_id:roundId,operation:"next"};
    const memory=await ok(first.bearer,"review_habit_set",inspect);
    assert.deepEqual(memory.items.map(item=>item.card_id),[first.card.id]);
    assert.ok(memory.items.every(item=>!('position' in item)));
    const aside={...inspect,operation:"aside",event_id:memory.items[0].event_id};
    await denied(second.bearer,"review_habit_set",aside);
    await ok(first.bearer,"review_habit_set",aside);
    assert.deepEqual((await ok(first.bearer,"get_habit_learning",{})).learning.aside,[first.card.id]);
    assert.deepEqual((await ok(second.bearer,"get_habit_learning",{})).learning.aside,[]);
    await ok(first.bearer,"review_habit_set",{...inspect,operation:"finish"});
    await denied(wa,"set_habit_new_limit",{limit:0});
    await denied(rb,"get_habit_learning",{});
    const upload = {slug:"garden",title:"Garden",html:"Private home",
      pages:[{path:"beds/herbs",title:"Herbs",html:"Private herbs"}]};
    const claims = decodeJwt(first.bearer);
    const uploadSite = (site, receipts) => dataRpc(muse,owner,"upload_private_site",site,claims.session_id,receipts);
    await assert.rejects(uploadSite(upload,[]),{code:"42501"});
    await assert.rejects(uploadSite(upload,[existingReceipt]),{code:"42501"});
    await schemaDenied("upload_private_site",{...upload,owner_id:viewer});
    await schemaDenied("upload_private_site",{...upload,viewers:[viewer]});
    await denied(wa,"upload_private_site",upload);
    assert.deepEqual(await ok(first.bearer,"upload_private_site",upload),{url:"https://apps.neckardt.com/sites/garden"});
    await denied(second.bearer,"upload_private_site",{...upload,html:"Collision"});
    await denied(first.bearer,"upload_private_site",{...upload,slug:"duplicate-path",pages:[...upload.pages,...upload.pages]});
    assert.deepEqual(await first.manage("select slug from public.sites where slug='duplicate-path'"),[]);
    const pages = "select path from public.site_pages where site_slug=$1 order by path";
    assert.deepEqual(await first.manage(pages,["garden"]),[{path:""},{path:"beds/herbs"}]);
    assert.deepEqual(await second.manage(pages,["garden"]),[]);
    const share = "select public.share_site_by_email($1,$2) as result";
    const revoke = "select public.revoke_site_viewer($1,$2)";
    const address = "viewer@example.test";
    await assert.rejects(second.manage(share,["garden",address]),{code:"42501"});
    await assert.rejects(second.manage(revoke,["garden",owner]),{code:"42501"});
    await assert.rejects(second.manage("select * from site_sharing.invitations"),{code:"42501"});
    assert.deepEqual(await first.manage(share,["garden",address]),[{result:"pending"}]);
    await db.query("update auth.users set email=$2 where id=$1",[viewer,address]);
    await db.query("insert into auth.identities values ($1,'email',$2)",[viewer,address]);
    await second.manage("select public.claim_site_invitations()");
    assert.deepEqual(await second.manage(pages,["garden"]),[]);
    await db.query("update auth.users set email_confirmed_at=now() where id=$1",[viewer]);
    assert.deepEqual(await first.manage(share,["garden",address]),[{result:"pending"}]);
    assert.deepEqual(await second.manage(pages,["garden"]),[]);
    await second.manage("select public.claim_site_invitations()");
    assert.deepEqual(await second.manage(pages,["garden"]),[{path:""},{path:"beds/herbs"}]);
    await assert.rejects(second.manage("update public.site_pages set html='Changed' where site_slug=$1",["garden"]),{code:"42501"});
    await first.manage(revoke,["garden",viewer]);
    assert.deepEqual(await second.manage(pages,["garden"]),[]);
    assert.deepEqual(await first.manage(share,["garden",address]),[{result:"granted"}]);
    await first.manage("select public.revoke_site_recipient($1)",[viewer]);
    assert.deepEqual(await second.manage(pages,["garden"]),[]);
    await db.query("delete from neckardt_mcp.account_apps where owner_id is null and client_id=$1 and app='sites'",[muse]);
    await assert.rejects(uploadSite({...upload,slug:"after-revoke"},claims.neckardt_mcp.app_receipts),{code:"42501"});
    await denied(first.bearer,"upload_private_site",{...upload,slug:"after-revoke"});
    assert.deepEqual(await ok(second.bearer,"upload_private_site",{slug:"second",title:"Second",html:"Home"}),
      {url:"https://apps.neckardt.com/sites/second"});
    assert.deepEqual(await first.manage(pages,["second"]),[]);

    assert.notEqual(first.list,second.list);
    assert.deepEqual((await ok(second.bearer,"get_cards",{ids:[first.card.id]})).cards,[]);
    await denied(second.bearer,"create_task",{list_id:first.list,request_id:randomUUID(),
      fields:{title:"Foreign",plannedDate:null,plannedTime:null,deadlineDate:null,deadlineTime:null,showAfterDate:null,showAfterTime:null}});
    await db.query("delete from neckardt_mcp.account_apps where owner_id is null and client_id=$1 and app='tasks'",[muse]);
    await denied(first.bearer,"list_tasks",{});
    assert.equal((await ok(second.bearer,"list_tasks")).lists[0].id,second.list);
    // A live token loses these operations as soon as its app grant is withdrawn.
    await db.query("delete from neckardt_mcp.session_apps where owner_id=$1 and client_id=$2 and app='habit_cards'",[owner,muse]);
    await denied(first.bearer,"get_habit_learning",{});
    await denied(first.bearer,"set_habit_new_limit",{limit:9});
    await denied(first.bearer,"review_habit_set",inspect);
    assert.equal((await ok(second.bearer,"get_habit_learning",{})).learning.daily_limit,5);
  });

  await t.test("approved batches are atomic, exact, retryable and visible only to their owner", async () => {
    const card = front => ({id:randomUUID(),front,back:"  **Fixture**\n\nSecond paragraph.  "});
    const fact = card("Fixture fact?"), cue = card("Fixture cue?"), action = card("Fixture action?");
    const batch = {approved_exact_wording:true,items:[{kind:"fact",card:fact},{kind:"habit",cue,action}]};
    await schemaDenied("create_cards",{items:batch.items});
    await schemaDenied("create_cards",{...batch,owner_id:b});
    await schemaDenied("create_cards",{...batch,items:[{kind:"habit",cue}]});
    await denied(rb,"create_cards",batch);
    const {cards} = await ok(wa,"create_cards",batch);
    assert.equal(cards.length,3);
    for (const c of [fact,cue,action]) {
      const saved = cards.find(row=>row.id===c.id);
      assert.equal(saved.front,c.front); assert.equal(saved.back,c.back);
      assert.ok(saved.active && Date.parse(saved.due_at)<=Date.now()+1000);
    }
    assert.equal(cards.find(c=>c.id===action.id).cue_card_id,cue.id);
    const later = "2040-01-01T00:00:00+00:00";
    await db.query("update flashcards_private.cards set due_at=$1, revision=1 where id=$2",[later,fact.id]);
    const replay = await ok(wa,"create_cards",batch);
    assert.equal(Date.parse(replay.cards.find(c=>c.id===fact.id).due_at),Date.parse(later));
    const extra = card("Rollback?");
    await denied(wa,"create_cards",{...batch,items:[{kind:"fact",card:extra},{kind:"fact",card:{...fact,front:"Changed"}}]});
    assert.deepEqual((await ok(wa,"get_cards",{ids:[extra.id]})).cards,[]);
    assert.deepEqual((await ok(rb,"get_cards",{ids:[fact.id]})).cards,[]);
    const page = await ok(wa,"get_cards",{limit:2});
    const last = await ok(wa,"get_cards",{limit:2,after:page.next_after});
    assert.equal(last.next_after,null);
    assert.deepEqual([...page.cards,...last.cards],replay.cards);
    await schemaDenied("get_cards",{owner_id:b});
  });

  await t.test("task tools share web revisions, list membership, create receipts and personal Focus", async () => {
    const lists = (await ok(wa,"list_tasks")).lists;
    assert.deepEqual(lists.map(l=>l.kind),["private"]);
    const [other] = (await ok(rb,"list_tasks")).lists;
    const create = {list_id:lists[0].id, request_id:randomUUID(), fields};
    await schemaDenied("create_task",{...create,client_id:reader});
    const task = await ok(wa,"create_task",create);
    assert.deepEqual(await ok(wa,"create_task",create),task);
    await db.transaction(async tx => {
      await tx.exec("set local role service_role");
      const setting = async () => (await tx.query(
        "select current_setting('tasks_private.oauth_client_id',true) as client")).rows[0].client;
      const createAsWriter = args => tx.query(
        "select public.neckardt_mcp_data($1,$2,'create_task',$3) as task", [writer,a,JSON.stringify(args)]);
      await tx.query("select set_config('tasks_private.oauth_client_id',$1,true)", [reader]);
      assert.deepEqual((await createAsWriter(create)).rows[0].task,task);
      assert.equal(await setting(),reader);
      await tx.exec("savepoint denied_task");
      await assert.rejects(createAsWriter({...create,list_id:other.id,request_id:randomUUID()}),{code:"42501"});
      await tx.exec("rollback to savepoint denied_task");
      assert.equal(await setting(),reader);
      assert.deepEqual((await createAsWriter(create)).rows[0].task,task);
      assert.equal(await setting(),reader);
    });
    await denied(wa,"create_task",{...create,list_id:other.id});
    await denied(rb,"complete_task",{task_id:task.id,version:1});
    await schemaDenied("list_tasks",{p_actor:b});
    await db.exec("insert into tasks_private.lists(slot) values(0)");
    const household = (await ok(wa,"list_tasks")).lists.find(l=>l.kind==="household");
    const shared = await ok(wa,"create_task",{...create,list_id:household.id,request_id:randomUUID()});
    await ok(wa,"set_task_focus",{task_id:shared.id,state:"promoted"});
    assert.deepEqual((await ok(wa,"list_tasks")).focus,[{taskId:shared.id,state:"promoted"}]);
    const peer = await ok(rb,"list_tasks");
    assert.deepEqual(peer.tasks.map(t=>t.id),[shared.id]); assert.deepEqual(peer.focus,[]);
    await ok(wa,"update_task",{task_id:shared.id,version:1,fields:{plannedDate:"2040-03-01",plannedTime:"09:00"}});
    await denied(wa,"complete_task",{task_id:shared.id,version:1});
    await ok(wa,"complete_task",{task_id:shared.id,version:2});
    assert.deepEqual((await ok(rb,"list_tasks")).tasks,[]);
    await db.transaction(async tx => {
      await tx.exec("set local role authenticated");
      await tx.query("select set_config('request.jwt.claims',$1,true)", [JSON.stringify({
        role:"authenticated", sub:a, aud:"authenticated", is_anonymous:false})]);
      const read = await tx.query("select public.tasks_read($1) as data", [a]);
      assert.deepEqual(read.rows[0].data.tasks.map(item=>item.id), [task.id]);
      const history = await tx.query("select action, by_you from public.tasks_history($1,$2)", [a,shared.id]);
      assert.deepEqual(history.rows.map(row=>row.action), ["completed","rescheduled","promoted","created"]);
      assert(history.rows.every(row=>row.by_you));
      // Browser attribution stays empty even if the session has a lookalike setting.
      await tx.query("select set_config('tasks_private.oauth_client_id',$1,true)", [reader]);
      await tx.query("select public.tasks_complete($1,$2,1)", [a,task.id]);
    });
    const audit = id => db.query("select action,oauth_client_id from tasks_private.activity where task_id=$1 order by ordinal",[id]);
    assert.deepEqual((await audit(shared.id)).rows,
      ["created","promoted","rescheduled","completed"].map(action=>({action,oauth_client_id:writer})));
    assert.deepEqual((await audit(task.id)).rows,[
      {action:"created",oauth_client_id:writer},{action:"completed",oauth_client_id:null}
    ]);
    assert.deepEqual((await ok(wa,"list_tasks")).tasks,[]);
    // The public web endpoint retains its first-party session check after the implementation moves.
    await assert.rejects(db.transaction(async tx => {
      await tx.exec("set local role authenticated");
      await tx.query("select set_config('request.jwt.claims',$1,true)", [JSON.stringify({
        role:"authenticated",sub:a,aud:"authenticated",is_anonymous:false,client_id:writer})]);
      await tx.query("select public.tasks_read($1)",[a]);
    }),{code:"42501"});
    await db.query("update neckardt_mcp.clients set data_tools='{}' where client_id=$1",[writer]);
    await denied(wa,"list_tasks",{});
    assert.deepEqual(await list(wa),["get_habit_practice_link"]);
  });
});
