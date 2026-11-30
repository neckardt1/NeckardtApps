import { act } from 'react';
import type { Root } from 'react-dom/client';
import type { SupabaseClient } from '@supabase/supabase-js';
import { afterEach, expect, test, vi } from 'vitest';
import type { Round } from '../src/apps/habit-practice/durable-session.ts';

const captured = vi.hoisted(() => ({ clients: [] as SupabaseClient[], roots: [] as Root[] }));
// Capture cleanup handles, but run the actual SDK and actual React entry.
vi.mock('@supabase/supabase-js', async importOriginal => {
  const original = await importOriginal<typeof import('@supabase/supabase-js')>();
  return { ...original, createClient: (...args: Parameters<typeof original.createClient>) => {
    const client = original.createClient(...args); captured.clients.push(client); return client;
  } };
});
vi.mock('react-dom/client', async importOriginal => {
  const original = await importOriginal<typeof import('react-dom/client')>();
  return { ...original, createRoot: (...args: Parameters<typeof original.createRoot>) => {
    const root = original.createRoot(...args); captured.roots.push(root); return root;
  } };
});

Object.assign(globalThis, { IS_REACT_ACT_ENVIRONMENT: true });
let stopAccount = () => {};
const originalUrl = location.href;
afterEach(async () => {
  stopAccount();
  await act(async () => { for (const root of captured.roots.splice(0)) root.unmount(); });
  for (const client of captured.clients.splice(0)) await client.auth.dispose();
  document.body.replaceChildren(); localStorage.clear(); sessionStorage.clear();
  history.replaceState({}, '', originalUrl);
  vi.restoreAllMocks(); vi.unstubAllGlobals(); vi.unstubAllEnvs();
});

const snapshot = (storage: Storage) => Object.fromEntries(
  Array.from({ length: storage.length }, (_, index) => storage.key(index)!).sort().map(key => [key, storage.getItem(key)])
);

test.each([
  { kind: 'canary', scope: 'openid' },
  { kind: 'suite', scope: 'openid', subscriptions: false },
  { kind: 'suite', scope: 'openid', decision: 'deny' },
  { kind: 'suite', scope: 'openid email offline_access', subscriptions: true },
  { kind: 'suite', scope: 'openid', data_tools: ['get_cards', 'complete_task'] }
])('the $kind entry explains and approves $scope while preserving Account identity', async ({ kind, scope, subscriptions = false, data_tools = [], decision = 'approve' }) => {
  const name = data_tools.length ? 'Data fixture' : subscriptions ? 'ChatGPT' : 'Muse';
  vi.resetModules();
  const { getSiteClient } = await import('../src/shell/site-client');
  const { makeSiteSessionApi } = await import('../src/shell/session');
  const config = { url: 'https://abcdefghijklmnopqrst.supabase.co', publishableKey: 'sb_publishable_entry_fixture' };
  const account = { id: '44444444-4444-4444-8444-444444444444', email: 'owner@example.invalid' };
  const member = kind === 'suite'
    ? { id: '33333333-3333-4333-8333-333333333333', email: 'member@example.invalid' }
    : { id: '11111111-1111-4111-8111-111111111111', email: 'canary@example.invalid' };
  const canaryClientId = '22222222-2222-4222-8222-222222222222';
  const suiteClientId = '55555555-5555-4555-8555-555555555555';
  const clientId = kind === 'suite' ? suiteClientId : canaryClientId;
  const authorizationId = 'unfpzwemgihdvyhaj5kl3xqfysfnmsyg';
  const canaryCallback = 'https://chat.example.invalid/canary';
  const suiteCallback = 'https://chat.example.invalid/suite';
  const callback = kind === 'suite' ? suiteCallback : canaryCallback;
  const offeredApps = kind === 'suite' && !data_tools.length ? ['habit_cards','sites','tasks'] : [];
  const destination = callback + (decision === 'approve' ? '?code=synthetic-code&state=synthetic-state' : '?error=access_denied&state=synthetic-state');
  const authKey = 'sb-abcdefghijklmnopqrst-auth-token';
  const roundKey = `recall.round.v2.${config.url}.${account.id}`;
  const pending: Round = {
    version: 2, id: 'synthetic-round', cards: [{ card_id: 'synthetic-card', front: 'Synthetic question', back: 'Synthetic answer', revision: 0 }],
    opportunities: [], cardIndex: 1, opportunityIndex: 0, revealed: false, started: true, finished: false,
    saves: [{ kind: 'review', status: 'pending', event: {
      review_id: 'synthetic-review', card_id: 'synthetic-card', revision: 0, grade: 'medium', reviewed_at: '2026-01-01T00:00:00Z'
    } }]
  };
  localStorage.clear(); sessionStorage.clear();
  localStorage.setItem(authKey, JSON.stringify({ access_token: 'synthetic-account-access', refresh_token: 'synthetic-account-refresh',
    token_type: 'bearer', expires_at: Math.floor(Date.now() / 1000) + 3600, user: account }));
  localStorage.setItem(roundKey, JSON.stringify(pending));
  sessionStorage.setItem('unrelated-browser-state', 'preserved');
  vi.stubGlobal('__SITE_PUBLIC_CONFIG__', config);
  vi.stubEnv('VITE_CANARY_USER_DIGEST', '30ffc7cc343265aa0f8bf7c138b8d3d8752630a527e66c95eafbe261f1c48d06');
  vi.stubEnv('VITE_CANARY_CLIENT_ID', canaryClientId);
  vi.stubEnv('VITE_CANARY_CALLBACK_URL', canaryCallback);
  history.replaceState({}, '', `/oauth/consent/?authorization_id=${authorizationId}`);
  const redirect = vi.spyOn(window.location, 'replace').mockImplementation(() => {});
  const calls: { path: string; body: unknown; bearer: string | null }[] = [];
  // Every SDK request is served locally; unknown destinations fail closed.
  const network = vi.spyOn(globalThis, 'fetch').mockImplementation(async (input, init) => {
    const url = new URL(String(input));
    expect(url.origin).toBe(config.url);
    const body = typeof init?.body === 'string' ? JSON.parse(init.body) : null;
    const bearer = new Headers(init?.headers).get('authorization');
    calls.push({ path: url.pathname + url.search, body, bearer });
    if (url.pathname === '/auth/v1/token' && url.search === '?grant_type=password') {
      expect(body).toMatchObject({ email: member.email, password: 'synthetic-consent-password' });
      return Response.json({ access_token: 'synthetic-consent-access', refresh_token: 'synthetic-consent-refresh',
        token_type: 'bearer', expires_in: 3600, user: member });
    }
    expect(bearer).toBe('Bearer synthetic-consent-access');
    if (url.pathname === '/rest/v1/rpc/neckardt_mcp_client') {
      expect(body).toEqual({ requested_client: clientId, requested_user: member.id, requested_scope: scope });
      return Response.json([{ display_name: name, callback_url: suiteCallback, subscriptions, data_tools }]);
    }
    if (url.pathname.endsWith('/rpc/neckardt_mcp_request_apps')) {
      expect(body).toEqual({ p_request: authorizationId, p_client: clientId, p_callback: callback,
        ...(body.p_allow ? { p_allow: offeredApps } : {}) });
      return Response.json(offeredApps);
    }
    if (url.pathname === `/auth/v1/oauth/authorizations/${authorizationId}` && init?.method === 'GET') {
      return Response.json({ authorization_id: authorizationId, user: member, client: { id: clientId, name: kind === 'suite' ? 'Neckardt Apps MCP' : 'Synthetic canary' },
        scope, redirect_uri: callback });
    }
    if (url.pathname === `/auth/v1/oauth/authorizations/${authorizationId}/consent` && init?.method === 'POST') {
      expect(body).toEqual({ action: decision });
      return Response.json({ redirect_url: destination });
    }
    throw Error('Unexpected network request in synthetic OAuth entry test');
  });
  const normalClient = getSiteClient(config);
  expect((await normalClient.auth.getSession()).data.session?.user.id).toBe(account.id);
  const observed = vi.fn(); stopAccount = makeSiteSessionApi(config)!.observe(observed);
  await vi.waitFor(() => expect(observed).toHaveBeenCalledWith(account));
  expect(network).not.toHaveBeenCalled();
  const localBefore = snapshot(localStorage), sessionBefore = snapshot(sessionStorage);
  const writes = vi.spyOn(Storage.prototype, 'setItem');
  const host = document.createElement('main'); host.id = 'root'; document.body.append(host);
  await act(async () => { await import('../src/oauth/main'); });
  expect(host.textContent).toContain('Connect to Neckardt Apps');
  expect(host.textContent).toContain('Sign in with your Neckardt Apps account');
  const form = host.querySelector('form')!;
  form.querySelector<HTMLInputElement>('[name="email"]')!.value = member.email;
  form.querySelector<HTMLInputElement>('[name="password"]')!.value = 'synthetic-consent-password';
  await act(async () => {
    form.dispatchEvent(new Event('submit', { bubbles: true, cancelable: true }));
    await vi.waitFor(() => expect(calls).toHaveLength(kind === 'suite' ? 4 : 2));
  });
  expect(host.textContent).toContain('Allow access?');
  expect(host.textContent).toContain(member.email);
  if (kind === 'suite') expect(host.textContent).toContain('get the link to Habit Practice');
  expect(host.textContent?.includes('email address and its verification status')).toBe(scope.includes('email'));
  expect(host.textContent?.includes('refresh this connection')).toBe(kind === 'suite');
  expect(host.textContent?.includes('Supabase account profile')).toBe(kind === 'suite');
  expect(host.textContent?.includes('card names, prompts')).toBe(subscriptions);
  if (kind === 'suite') expect(host.querySelector('strong')?.textContent).toBe(name);
  expect(host.textContent?.includes('Read your Habit Practice prompts')).toBe(data_tools.includes('get_cards'));
  expect(host.textContent?.includes('Complete tasks in your Private')).toBe(data_tools.includes('complete_task'));
  expect(host.textContent?.includes('Household changes are shared')).toBe(offeredApps.length > 0);
  expect(host.textContent?.includes('approve their exact wording')).toBe(offeredApps.length > 0);
  expect(host.textContent?.includes('Upload new private HTML sites to your account.')).toBe(offeredApps.includes('sites'));
  expect(calls.map(call => call.path)).toEqual([
    '/auth/v1/token?grant_type=password', `/auth/v1/oauth/authorizations/${authorizationId}`,
    ...(kind === 'suite' ? ['/rest/v1/rpc/neckardt_mcp_client','/rest/v1/rpc/neckardt_mcp_request_apps'] : [])
  ]);
  expect(redirect).not.toHaveBeenCalled();
  expect(snapshot(localStorage)).toEqual(localBefore);
  expect(snapshot(sessionStorage)).toEqual(sessionBefore);
  const allow = [...host.querySelectorAll('button')].find(button => button.textContent === (decision === 'approve' ? 'Allow' : 'Deny'))!;
  await act(async () => {
    allow.click();
    await vi.waitFor(() => expect(redirect).toHaveBeenCalledExactlyOnceWith(destination));
  });
  const saved = calls.filter(call => call.path.endsWith('/rpc/neckardt_mcp_request_apps') && Object.hasOwn(call.body as object, 'p_allow'));
  expect(saved).toHaveLength(offeredApps.length && decision === 'approve' ? 1 : 0);
  if (saved.length) expect(saved[0]).toBe(calls.at(-1));
  expect((await normalClient.auth.getSession()).data.session?.user.id).toBe(account.id);
  expect(observed.mock.calls.every(([user]) => user?.id === account.id)).toBe(true);
  const consentClient = captured.clients.find(client => client !== normalClient)!;
  expect((await consentClient.auth.getSession()).data.session?.user.id).toBe(member.id);
  expect(snapshot(localStorage)).toEqual(localBefore);
  expect(snapshot(sessionStorage)).toEqual(sessionBefore);
  expect(JSON.parse(localStorage.getItem(roundKey)!)).toEqual(pending);
  expect(writes.mock.calls.some(([key, value]) => key === 'neckardt-apps-oauth-consent'
    || /synthetic-consent-(?:access|refresh|password)/.test(value) || value.includes(member.email))).toBe(false);
});

test('Manage connections allows scopes only on click and disconnects only the selected grant', async () => {
  vi.resetModules();
  const config = { url: 'https://abcdefghijklmnopqrst.supabase.co', publishableKey: 'sb_publishable_test' };
  vi.stubGlobal('__SITE_PUBLIC_CONFIG__', config);
  history.replaceState({}, '', '/oauth/consent/?manage');
  const user = { id: crypto.randomUUID(), email: 'owner@example.invalid' };
  const muse = crypto.randomUUID(), chat = crypto.randomUUID(), revoked: string[] = [];
  const option = { client_id:muse, callback_url:'https://muse.example.invalid/cb', session_id:crypto.randomUUID(),
    connected_at:'2026-01-01T00:00:00Z', consent_id:crypto.randomUUID(), granted_at:'2026-01-01T00:00:00Z',
    apps:['habit_cards','sites','tasks'], approved:false };
  let approvals = 0;
  const apps = [{ id: muse, name: 'Muse' }, { id: chat, name: 'Neckardt Apps MCP' }];
  vi.spyOn(globalThis, 'fetch').mockImplementation(async (input, init) => {
    const url = new URL(String(input));
    expect(url.origin).toBe(config.url);
    if (url.pathname === '/auth/v1/token') return Response.json({
      access_token:'synthetic-access', refresh_token:'synthetic-refresh', expires_in:3600, token_type:'bearer', user
    });
    expect(new Headers(init?.headers).get('authorization')).toBe('Bearer synthetic-access');
    if (url.pathname === '/rest/v1/rpc/neckardt_mcp_client') {
      const id = JSON.parse(String(init?.body)).requested_client;
      return Response.json([{ display_name:id === muse ? 'Muse' : 'ChatGPT' }]);
    }
    if (url.pathname.endsWith('/rpc/neckardt_mcp_connection_options')) return Response.json([option]);
    if (url.pathname.endsWith('/rpc/neckardt_mcp_allow_apps')) {
      expect(JSON.parse(String(init?.body))).toEqual({p_client:muse,p_session:option.session_id,p_consent:option.consent_id,
        p_granted_at:option.granted_at,p_callback:option.callback_url,p_apps:option.apps});
      approvals++;
      return new Response(null,{status:204});
    }
    expect(url.pathname).toBe('/auth/v1/user/oauth/grants');
    if (init?.method === 'DELETE') {
      revoked.push(url.searchParams.get('client_id')!);
      return new Response(null, {status:204});
    }
    return Response.json(apps.map(client => ({ client, granted_at:'2026-01-01T00:00:00Z', scopes:['openid'] })));
  });
  const host = document.createElement('main'); host.id = 'root'; document.body.append(host);
  await act(async () => { await import('../src/oauth/main'); });
  const form = host.querySelector('form')!;
  form.querySelector<HTMLInputElement>('[name="email"]')!.value = user.email;
  form.querySelector<HTMLInputElement>('[name="password"]')!.value = 'synthetic-password';
  await act(async () => { form.dispatchEvent(new Event('submit', { bubbles:true, cancelable:true })); });
  const button = (name: string) => [...host.querySelectorAll('button')].find(item => item.textContent === 'Disconnect ' + name);
  const allow = [...host.querySelectorAll('button')].find(item => item.textContent === 'Allow app access for Muse');
  expect(host.textContent).toContain('Household changes are shared');
  expect(host.textContent).toContain('approve their exact wording');
  expect(host.textContent).toContain('Upload new private HTML sites to your account.');
  expect(approvals).toBe(0);
  await act(async () => { allow!.click(); });
  expect(approvals).toBe(1);
  expect(host.textContent).toContain('App access allowed.');
  expect(revoked).toEqual([]);
  expect(button('ChatGPT')).toBeDefined();
  await act(async () => { button('Muse')!.click(); });
  expect(revoked).toEqual([muse]);
  expect(button('Muse')).toBeUndefined();
  expect(button('ChatGPT')).toBeDefined();
});
