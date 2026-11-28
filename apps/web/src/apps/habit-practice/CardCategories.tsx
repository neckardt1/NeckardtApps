import { useState } from 'react';
import { useSiteSession } from '../../shell/session';
import type { StudyApi } from './study-data';

export function CardCategories({ api, id }: { api: StudyApi; id: string }) {
  const { user, isCurrent } = useSiteSession();
  const [value, setValue] = useState<string | null>(null);
  const [original, setOriginal] = useState<string[]>([]);
  const [busy, setBusy] = useState(false);
  const [message, setMessage] = useState('');
  async function edit(save: boolean) {
    if (busy || !user || !isCurrent()) return;
    setBusy(true);
    setMessage('');
    try {
      const labels = await api.categories(
        user.id, id,
        save
          ? (value ?? '')
              .split('\n')
              .map((s) => s.trim())
              .filter(Boolean)
          : undefined,
        save ? original : undefined
      );
      if (isCurrent()) {
        setOriginal(labels);
        setValue(save ? null : labels.join('\n'));
        if (save) setMessage('Categories saved.');
      }
    } catch (error) {
      if (isCurrent()) setMessage(error instanceof Error ? error.message : 'Could not confirm categories.');
    } finally {
      if (isCurrent()) setBusy(false);
    }
  }
  return (
    <div className="card-labels">
      {value === null ? (
        <button className="text-button" disabled={busy} onClick={() => void edit(false)}>
          Edit categories
        </button>
      ) : (
        <>
          <label>
            Categories, one per line
            <textarea value={value} onChange={(e) => setValue(e.target.value)} />
          </label>
          <button className="text-button" disabled={busy} onClick={() => void edit(true)}>
            Save categories
          </button>
          <button className="text-button" disabled={busy} onClick={() => setValue(null)}>
            Cancel
          </button>
        </>
      )}
      {message && <p role="status">{message}</p>}
    </div>
  );
}
