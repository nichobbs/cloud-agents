import { useEffect, useState } from 'react';
import { Link } from 'react-router-dom';
import { cardStyle, chipStyle, errorStyle, headerStyle, mutedStyle } from '../components/ledgerStyles';
import { api } from '../lib/api';
import { needsYouCount } from '../lib/spaces';
import type { Space } from '../lib/spaces';

/** The viewer's feature slices (spaces in the API), one card per slice, single column. */
export function Spaces() {
  const [spaces, setSpaces] = useState<Space[]>([]);
  const [waiting, setWaiting] = useState<Record<string, number>>({});
  const [loaded, setLoaded] = useState(false);
  const [error, setError] = useState('');

  useEffect(() => {
    let cancelled = false;
    (async () => {
      try {
        const list = await api.listSpaces();
        if (cancelled) return;
        setSpaces(list);
        setError('');
        setLoaded(true);
        await Promise.all(
          list.map(async s => {
            try {
              const items = await api.getNeedsYou(s.id);
              if (!cancelled) setWaiting(w => ({ ...w, [s.id]: needsYouCount(items, true) }));
            } catch {
              // Leave this card's count blank rather than failing the list.
            }
          }),
        );
      } catch (e) {
        if (cancelled) return;
        setError(e instanceof Error ? e.message : String(e));
        setLoaded(true);
      }
    })();
    return () => {
      cancelled = true;
    };
  }, []);

  return (
    <div style={{ maxWidth: '720px', margin: '0 auto', padding: '16px', display: 'flex', flexDirection: 'column', gap: '10px', boxSizing: 'border-box' }}>
      <h1 style={{ ...headerStyle, margin: 0, fontWeight: 400 }}>Slices</h1>
      {error && <div style={errorStyle}>{error}</div>}
      {loaded && !error && spaces.length === 0 && <div style={mutedStyle}>No slices yet.</div>}
      {spaces.map(s => {
        const count = waiting[s.id];
        return (
        <Link key={s.id} to={`/spaces/${s.id}`} style={{ ...cardStyle, textDecoration: 'none', color: '#c9d1d9' }}>
          <span style={{ fontSize: '14px', fontWeight: 600, wordBreak: 'break-word' }}>{s.name}</span>
          <span style={{ display: 'flex', gap: '8px', alignItems: 'center', flexWrap: 'wrap' }}>
            <span style={{ ...chipStyle, color: '#8b949e', borderColor: '#30363d' }}>{s.status}</span>
            <span style={mutedStyle}>{s.ownerUserId}</span>
            {count !== undefined && (
              <span style={{ ...chipStyle, color: count > 0 ? '#d29922' : '#6e7681', borderColor: 'currentColor' }}>
                {count} waiting
              </span>
            )}
          </span>
        </Link>
        );
      })}
    </div>
  );
}
