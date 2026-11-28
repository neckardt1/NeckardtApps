import { useEffect, useMemo, useRef, useState, type ReactNode } from 'react';
import { useAppHomeBusy, useAppView } from '../../shell/app-navigation';
import { useSiteSession } from '../../shell/session';
import { App } from './App';
import { CardBrowser } from './CardBrowser';
import { allAnswered, makeDurableSession, readStoredRound, unfinished, verified } from './durable-session';
import { defaultReviewLimit, type RecallApi } from './recall-api';
import type { SavedSet, Stages, StudyHome } from './study-data';
import './study-desk.css';

const count = (n: number, name: string) => `${n} ${name}${n === 1 ? '' : 's'}`;
const setName = (r: SavedSet) => (r.independent ? r.labels?.join(' + ') || 'My study set' : 'Guided set');
export type DailyExits = { suite(): void; skip(): void };

function Bar({ stages }: { stages: Stages }) {
  return (
    <span className="study-bar" aria-hidden="true">
      {(['fresh', 'learning', 'longer'] as const).map(
        (stage) =>
          stages[stage] > 0 && <i key={stage} className={stage} style={{ flexGrow: stages[stage] }} />
      )}
    </span>
  );
}
function stageText(s: Stages) {
  return `${s.fresh} new, ${s.learning} learning, ${s.longer} long interval`;
}

// Keep offline events reachable after another device finishes the same manifest.
type DeviceSet = SavedSet & { key: string; sync: boolean; drain: boolean };
function deviceSets(scope: string): DeviceSet[] {
  const sets: DeviceSet[] = [];
  const primary = 'recall.round.v3.' + scope,
    prefix = 'recall.study.v1.' + scope + '.';
  for (const key of Object.keys(localStorage)) {
    if (key !== primary && (!key.startsWith(prefix) || key.endsWith('.dismissed'))) continue;
    const local = readStoredRound(localStorage, key);
    if (!local?.server || !unfinished(local)) continue;
    sets.push({
      key,
      id: local.id,
      independent: key !== primary,
      labels: null,
      answered: local.cardIndex + local.opportunityIndex - (local.summary?.superseded ?? 0) - (local.summary?.released ?? 0),
      drain: local.saves.some((save) => save.status === 'pending') || (allAnswered(local) && verified(local)),
      total: local.cards.length + local.opportunities.length,
      superseded: local.summary?.superseded ?? 0,
      sync: !verified(local)
    });
  }
  return sets;
}

export function StudyDesk({
  api,
  owner,
  legacy,
  daily,
  guide
}: {
  api: RecallApi;
  owner: string;
  legacy: ReactNode;
  daily: DailyExits;
  guide?: {home(): void};
}) {
  const { isCurrent } = useSiteSession();
  const [view, choose] = useAppView('home');
  const [labels, setLabels] = useState<string[] | null>(null);
  const scope = `${api.origin}.${owner}`;
  const preference = 'recall.study-size.v1.' + scope;
  const [size, setSize] = useState(() => {
    try {
      const n = Number(localStorage.getItem(preference));
      if (Number.isInteger(n) && n >= 1 && n <= 100) return n;
    } catch {
      /* Use the default if storage is unavailable. */
    }
    return defaultReviewLimit;
  });
  function changeSize(value: number) {
    setSize(value);
    try {
      localStorage.setItem(preference, String(value));
    } catch {
      /* The current set still uses the chosen size. */
    }
  }
  const [sizing, setSizing] = useState(false);
  const [filtering, setFiltering] = useState(false);
  const [refresh, setRefresh] = useState(0);
  const [result, setResult] = useState<{ data: StudyHome | null; labels: typeof labels; refresh: number }>();
  const [error, setError] = useState('');
  const [busy, setBusy] = useState(false);
  const pending = useRef<{ id: string; labels: typeof labels; size: number } | null>(null);
  const active = useRef(true);
  useEffect(() => {
    active.current = true;
    return () => {
      active.current = false;
    };
  }, []);
  const device = useMemo(() => {
    try {
      return deviceSets(scope);
    } catch {
      return [];
    }
  }, [scope, refresh, view, result]);
  const target = /^(guided|study)\/([0-9a-f-]{36})$/i.exec(view);
  const home = () => {
    setFiltering(false);
    setSizing(false);
    setLabels(null);
    setRefresh((n) => n + 1);
    choose('home');
  };
  useAppHomeBusy(busy);
  useEffect(() => {
    if (!api.study || view !== 'home') return;
    const controller = new AbortController();
    setError('');
    void api.study
      .home(owner, labels, controller.signal)
      .then((data) => {
        if (isCurrent() && !controller.signal.aborted) setResult({ data, labels, refresh });
      })
      .catch(() => {
        if (isCurrent() && !controller.signal.aborted) setError('Could not refresh Habits home.');
      });
    return () => controller.abort();
  }, [api, owner, labels, view, isCurrent, refresh]);
  useEffect(() => {
    if (view !== 'home') return;
    const reload = () => setRefresh((n) => n + 1);
    const visible = () => {
      if (!document.hidden) reload();
    };
    const stored = (e: StorageEvent) => {
      if (!e.key || e.key.includes(scope)) reload();
    };
    const timer = window.setInterval(visible, 60_000);
    window.addEventListener('focus', reload);
    window.addEventListener('online', reload);
    window.addEventListener('storage', stored);
    return () => {
      clearInterval(timer);
      window.removeEventListener('focus', reload);
      window.removeEventListener('online', reload);
      window.removeEventListener('storage', stored);
    };
  }, [scope, view]);

  useEffect(() => {
    if (view !== 'home' || !api.study) return;
    let mounted = true;
    const current = () => mounted && isCurrent();
    async function drain() {
      let saved: DeviceSet[];
      try {
        saved = deviceSets(scope).filter((set) => set.drain);
      } catch {
        return;
      }
      for (const set of saved) {
        if (!current()) return;
        const store = makeDurableSession({
          storage: localStorage,
          key: set.key,
          api,
          manifestId: set.id, manifestOwner: owner,
          releaseFinished: set.independent,
          active: current
        });
        try {
          await store.flush();
        } catch {
          /* Resume still owns the original outbox and retry control. */
        }
      }
      if (saved.length && current()) setRefresh((n) => n + 1);
    }
    void drain();
    window.addEventListener('online', drain);
    return () => {
      mounted = false;
      window.removeEventListener('online', drain);
    };
  }, [api, scope, owner, view, isCurrent]);

  async function release(id: string, independent: boolean, exit: () => void) {
    if (!api.study || !isCurrent() || !active.current) return;
    const key = independent ? 'recall.study.v1.' + scope + '.' + id : 'recall.round.v3.' + scope;
    const current = () => isCurrent() && active.current;
    const store = makeDurableSession({storage:localStorage,key,api,manifestId:id,manifestOwner:owner,releaseFinished:independent,active:current});
    let local = store.read();
    if (local?.id === id && !verified(local)) {
      await store.retry();
      local=store.read();
      if (local?.id === id && !verified(local)) throw new Error('Some answers still need to sync.');
    }
    if (!current()) return;
    await api.study.release(owner,id);
    if (!current()) return;
    await store.clearFinished(id,id);
    if (current()) exit();
  }
  if (!api.study || result?.data === null || view === 'review') return <>{legacy}</>;
  if (view === 'browse') return <CardBrowser api={api} editCategories />;
  if (target)
    return (
      <App
        key={target[2]}
        api={api}
        studySet={{ id: target[2], independent: target[1] === 'study' }}
        onPreviewNext={guide?.home ?? home}
        onHabitsHome={guide?.home ?? home}
        onGuideExit={target[1] === 'guided' ? daily.suite : undefined}
        onSkipToday={target[1] === 'guided' ? () => release(target[2], false, daily.skip) : undefined}
        onEndSet={target[1] === 'study' ? () => release(target[2], true, home) : undefined}
      />
    );

  // Older clients may still own answers that are not part of any server manifest.
  // Resume that outbox first so another set can't reserve its prompts.
  let recovery = false;
  try {
    const old = readStoredRound(localStorage, 'recall.round.v2.' + scope);
    recovery =
      unfinished(old) ||
      Object.keys(localStorage).some((key) => key.startsWith('recall.live.v1.' + scope + '.'));
  } catch {
    recovery = true;
  }
  if (recovery) return <>{legacy}</>;

  const data = result?.data;
  const current = !!data && result?.labels === labels && result.refresh === refresh && !error;
  const ready = (data?.actions ?? 0) + (data?.recalls ?? 0);
  const length = Math.min(guide ? defaultReviewLimit : size, ready, 100);
  const actions = Math.min(data?.actions ?? 0, length);
  const mix = [actions && count(actions, 'check-in'), length - actions && count(length - actions, 'recall')]
    .filter(Boolean)
    .join(' · ');
  const open = (id: string, independent: boolean) => choose((independent ? 'study/' : 'guided/') + id);
  async function start() {
    if (!api.study || !current || busy || !length || !isCurrent()) return;
    setBusy(true);
    setError('');
    const request =
      pending.current?.labels === labels && pending.current.size === length
        ? pending.current
        : { id: crypto.randomUUID(), labels, size: length };
    pending.current = request;
    try {
      const id = await api.study.start(owner, request.id, labels, length, !!guide);
      if (!isCurrent() || !active.current) return;
      pending.current = null;
      if (id) {
        setLabels(null);
        setFiltering(false);
        setSizing(false);
        open(id, !guide);
      } else setRefresh((n) => n + 1);
    } catch {
      if (isCurrent() && active.current)
        setError('Could not confirm the set. Refresh to check your saved sets.');
    } finally {
      if (isCurrent() && active.current) setBusy(false);
    }
  }
  const retry = error && (
    <p role="alert">
      {error}{' '}
      <button className="text-button" onClick={() => setRefresh((n) => n + 1)}>
        Refresh
      </button>
    </p>
  );
  if (!data)
    return (
      <section className="habit-practice study-desk">
        {retry || <p role="status">Loading practice…</p>}
        {error &&
          device.map((r) => (
            <button key={r.id} className="text-button" onClick={() => open(r.id, r.independent)}>
              Resume saved set · {r.answered} of {r.total} answered
            </button>
          ))}
        {guide && (
          <button className="text-button" onClick={guide.home}>
            Habits home
          </button>
        )}
      </section>
    );

  const rounds = [...data.rounds];
  for (const r of device) if (r.sync && !rounds.some((s) => s.id === r.id)) rounds.unshift(r);
  const primary = rounds.find((r) => !r.independent);
  if (guide)
    return (
      <section className="habit-practice study-desk study-prep">
        <p className="status">Daily guide</p>
        <h1>Today’s guided set</h1>
        {primary ? (
          <p>
            Saved · {primary.answered} of {count(primary.total, 'prompt')} answered
          </p>
        ) : (
          <p>
            {length ? (
              <>
                {count(length, 'prompt')} · {mix}
              </>
            ) : (
              'No prompts ready for a new guided set.'
            )}
          </p>
        )}
        {retry}
        {(primary || length > 0) && (
          <button
            className="primary"
            disabled={!current || busy}
            onClick={primary ? () => open(primary.id, false) : start}
          >
            {primary ? 'Resume guided set' : 'Begin'}
          </button>
        )}
        <div className="study-exits">
          <button className="text-button" onClick={guide.home} disabled={busy}>
            Habits home
          </button>
          <button className="text-button" onClick={async () => {
            if (!isCurrent()) return;
            setBusy(true);
            try { if (primary) await release(primary.id,false,daily.skip); else daily.skip(); }
            catch { if (isCurrent() && active.current) setError('Could not end the guided set. Your answers are kept. Retry when connected.'); }
            finally { if (isCurrent() && active.current) setBusy(false); }
          }} disabled={busy || !current}>
            Skip for today
          </button>
        </div>
      </section>
    );

  const s = data.overall,
    total = s.fresh + s.learning + s.longer;
  const bookmark = (r: SavedSet) => {
    const local = device.find((d) => d.id === r.id && d.sync);
    return (
      <article className="study-bookmark" key={r.id}>
        <div>
          <h3>{setName(r)}</h3>
          <small>
            {!local && 'Saved · '}
            {Math.max(r.answered, local?.answered ?? 0)} of {r.total} answered{local && ' · Answers to sync'}
            {r.superseded > 0 && ` · ${r.superseded} superseded`}
          </small>
        </div>
        <button className="secondary" onClick={() => open(r.id, r.independent)}>
          Resume
        </button>
      </article>
    );
  };
  const all = data.categories.map((c) => c.label);
  function toggle(label: string) {
    const selected = labels ?? all;
    const next = all.filter((l) => (l === label ? !selected.includes(l) : selected.includes(l)));
    setLabels(next.length === all.length ? null : next);
  }
  return (
    <section className="habit-practice study-desk" aria-label="Habits home">
      <h1>Overall progress</h1>
      <p className="study-muted">{count(total, 'recall card')} across all categories</p>
      <Bar stages={s} />
      <ul className="study-legend">
        <li>
          <i className="fresh" />
          {s.fresh} new
        </li>
        <li>
          <i className="learning" />
          {s.learning} learning
        </li>
        <li>
          <i className="longer" />
          {s.longer} long interval
        </li>
      </ul>
      <details className="study-day">
        <summary>{count(data.today_recalls + data.today_actions, 'answer')} today</summary>
        <p>
          {count(data.today_recalls, 'recall')} · {count(data.today_actions, 'check-in')}. Long-interval
          recalls are scheduled at least 21 days apart.
        </p>
      </details>
      {rounds[0] && (
        <section aria-label="Saved sets">
          {bookmark(rounds[0])}
          {rounds.length > 1 && (
            <details className="study-other">
              <summary>{count(rounds.length - 1, 'other saved set')}</summary>
              {rounds.slice(1).map(bookmark)}
            </details>
          )}
        </section>
      )}
      <section className="study-builder">
        <header>
          <h2>My study set</h2>
          <button
            className="text-button"
            aria-expanded={sizing}
            disabled={busy || !ready}
            onClick={() => setSizing(!sizing)}
          >
            Set size
          </button>
        </header>
        <p>
          {labels === null ? 'All categories' : labels.join(' + ') || 'No categories selected'} ·{' '}
          {current ? count(ready, 'prompt') + ' available' : 'Checking…'}
        </p>
        {sizing && ready > 0 && (
          <label className="study-size">
            Prompts in this set <output>{length}</output>
            <input
              type="range"
              min="1"
              max={Math.min(100, ready)}
              value={length}
              onChange={(e) => changeSize(Number(e.target.value))}
            />
          </label>
        )}
        <button className="primary" disabled={busy || !current || !length} onClick={start}>
          {length ? `Start ${length}-prompt set` : 'No prompts available'}
        </button>
        {current && mix && <small>{mix}</small>}
        {current && !ready && data.next_review_at && <small>Next recall <time dateTime={data.next_review_at}>{new Date(data.next_review_at).toLocaleString(undefined,{dateStyle:'medium',timeStyle:'short'})}</time></small>}
      </section>
      {retry}
      {all.length > 0 && (
        <section className="study-categories">
          <header>
            <h2>Categories</h2>
            <button
              className="text-button"
              aria-expanded={filtering}
              onClick={() => setFiltering(!filtering)}
            >
              {filtering ? 'Done' : 'Filter study set'}
            </button>
          </header>
          {filtering && (
            <div className="study-filter-note">
              <small>Cards in any selected category count once.</small>
              {labels !== null && (
                <button className="text-button" onClick={() => setLabels(null)}>
                  Select all
                </button>
              )}
            </div>
          )}
          <ul>
            {data.categories.map((c) => (
              <li key={c.label}>
                <label>
                  {filtering && (
                    <input
                      type="checkbox"
                      disabled={busy}
                      checked={labels === null || labels.includes(c.label)}
                      onChange={() => toggle(c.label)}
                    />
                  )}
                  <span>{c.label}</span>
                  <span title={stageText(c)}>
                    <span className="visually-hidden">{stageText(c)}</span>
                    <Bar stages={c} />
                  </span>
                </label>
              </li>
            ))}
          </ul>
        </section>
      )}
      <button className="text-button study-browse" onClick={() => choose('browse')}>
        Browse all cards
      </button>
    </section>
  );
}
