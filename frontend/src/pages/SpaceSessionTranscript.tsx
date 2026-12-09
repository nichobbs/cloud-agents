import { useEffect, useState } from 'react';
import { Link, useParams } from 'react-router-dom';
import { bodyTextStyle, cardStyle, chipStyle, errorStyle, linkStyle, mutedStyle } from '../components/ledgerStyles';
import { api } from '../lib/api';
import type { Message } from '../types';

/** Read-only transcript of one task of a slice, for any member of its space (the
 *  owner-only /sessions/:id page is a dead end for non-owner members). */
export function SpaceSessionTranscript() {
  const { id = '', sid = '' } = useParams();
  const [messages, setMessages] = useState<Message[]>([]);
  const [status, setStatus] = useState<'loading' | 'ready' | 'failed'>('loading');
  const [error, setError] = useState('');

  useEffect(() => {
    let cancelled = false;
    setStatus('loading');
    void (async () => {
      try {
        const m = await api.getSpaceSessionMessages(id, sid);
        if (cancelled) return;
        setMessages(m);
        setStatus('ready');
      } catch (e) {
        if (cancelled) return;
        setError(e instanceof Error ? e.message : String(e));
        setStatus('failed');
      }
    })();
    return () => {
      cancelled = true;
    };
  }, [id, sid]);

  return (
    <div style={{ maxWidth: '720px', margin: '0 auto', padding: '16px', display: 'flex', flexDirection: 'column', gap: '12px', boxSizing: 'border-box' }}>
      <Link to={`/spaces/${id}`} style={{ ...linkStyle, fontSize: '13px' }}>Back to slice</Link>
      <h1 style={{ fontSize: '18px', margin: 0, color: '#c9d1d9' }}>Task transcript (read-only)</h1>
      {status === 'loading' && <div style={mutedStyle}>Loading...</div>}
      {status === 'failed' && <div style={errorStyle}>{error}</div>}
      {status === 'ready' && messages.length === 0 && <div style={mutedStyle}>No messages yet.</div>}
      {status === 'ready' &&
        messages.map(m => (
          <div key={m.id} style={cardStyle} data-testid={`message-${m.id}`}>
            <span style={{ ...chipStyle, color: '#8b949e', borderColor: '#30363d', alignSelf: 'flex-start' }}>{m.role}</span>
            <div style={{ ...bodyTextStyle, whiteSpace: 'pre-wrap', wordBreak: 'break-word' }}>{m.content}</div>
          </div>
        ))}
    </div>
  );
}
