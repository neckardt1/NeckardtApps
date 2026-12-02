export type Stages = { fresh: number; learning: number; longer: number };
export type SavedSet = {
  id: string;
  independent: boolean;
  labels: string[] | null;
  answered: number;
  attempts?: number;
  total: number;
  superseded: number;
};
export type LearningSummary = {
  daily_limit: number; introduced: number; retained: number; tested: number; rewrite: string[]; aside: string[];
};
export type StudyHome = {
  learning?: LearningSummary;
  overall: Stages;
  categories: (Stages & { label: string })[];
  rounds: SavedSet[];
  recalls: number;
  actions: number;
  today_recalls: number;
  today_actions: number;
  guided_finished_at: string | null;
  next_review_at: string | null;
};
export interface StudyApi {
  setNewLimit?(owner: string, limit: number): Promise<void>;
  home(owner: string, labels: string[] | null, signal: AbortSignal): Promise<StudyHome | null>;
  start(owner: string, id: string, labels: string[] | null, size: number, guided: boolean): Promise<string | null>;
  release(owner: string, id: string): Promise<void>;
  categories(owner: string, id: string, labels?: string[], expected?: string[]): Promise<string[]>;
}
const object = (v: unknown): v is Record<string, unknown> => v !== null && typeof v === 'object';
const n = (v: unknown): v is number => typeof v === 'number' && Number.isSafeInteger(v) && v >= 0;
const stages = (v: unknown): v is Stages => object(v) && n(v.fresh) && n(v.learning) && n(v.longer);
export function isStudyHome(v: unknown): v is StudyHome {
  return (
    object(v) &&
    stages(v.overall) &&
    (v.learning === undefined || (object(v.learning) &&
      [v.learning.daily_limit, v.learning.introduced, v.learning.retained, v.learning.tested].every(n) &&
      [v.learning.rewrite, v.learning.aside].every(ids => Array.isArray(ids) && ids.every(id => typeof id === 'string')))) &&
    (v.guided_finished_at === null || (typeof v.guided_finished_at === 'string' && Number.isFinite(Date.parse(v.guided_finished_at)))) &&
    (v.next_review_at === null || (typeof v.next_review_at === 'string' && Number.isFinite(Date.parse(v.next_review_at)))) &&
    [v.recalls, v.actions, v.today_recalls, v.today_actions].every(n) &&
    Array.isArray(v.categories) &&
    v.categories.every((c) => object(c) && typeof c.label === 'string' && stages(c)) &&
    Array.isArray(v.rounds) &&
    v.rounds.every(
      (s) =>
        object(s) &&
        typeof s.id === 'string' &&
        typeof s.independent === 'boolean' &&
        (s.labels === null || (Array.isArray(s.labels) && s.labels.every((l) => typeof l === 'string'))) &&
        n(s.answered) &&
        n(s.total) &&
        n(s.superseded) &&
        s.answered + s.superseded <= s.total
    )
  );
}
