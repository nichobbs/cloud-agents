import { useState } from 'react';
import { Link } from 'react-router-dom';
import type { SpaceSessionSummary } from '../lib/spaces';
import { cardStyle, chipStyle, headerStyle, inputStyle, linkStyle, mutedStyle, panelStyle, smallBtnStyle } from './ledgerStyles';

interface Props {
  spaceId: string;
  sessions: SpaceSessionSummary[];
  isOwner: boolean;
  onPause: (sessionId: string) => void | Promise<void>;
  onRedirect: (sessionId: string, body: string) => void | Promise<void>;
}

function Row({ spaceId, s, isOwner, onPause, onRedirect }: { s: SpaceSessionSummary } & Omit<Props, 'sessions'>) {
  const [text, setText] = useState('');
  return (
    <div style={cardStyle}>
      <div style={{ display: 'flex', gap: '8px', alignItems: 'center', flexWrap: 'wrap' }}>
        <Link to={`/spaces/${spaceId}/sessions/${s.sessionId}`} style={{ ...linkStyle, fontSize: '13px' }}>
          {s.area || s.sessionId}
        </Link>
        <span style={{ ...chipStyle, color: '#8b949e', borderColor: '#30363d' }}>{s.status}</span>
        <span style={mutedStyle}>{s.harness}</span>
        {isOwner && (
          <Link to={`/sessions/${s.sessionId}`} style={{ ...linkStyle, fontSize: '12px' }}>
            Full session
          </Link>
        )}
      </div>
      {isOwner && (
        <>
          <div>
            <button type="button" style={smallBtnStyle} onClick={() => void onPause(s.sessionId)}>
              Pause
            </button>
          </div>
          <div style={{ display: 'flex', gap: '8px' }}>
            <input
              aria-label="Redirect"
              style={inputStyle}
              placeholder="Redirect this task"
              value={text}
              onChange={e => setText(e.target.value)}
            />
            <button
              type="button"
              style={smallBtnStyle}
              disabled={text.trim() === ''}
              onClick={async () => {
                await onRedirect(s.sessionId, text.trim());
                setText('');
              }}
            >
              Send
            </button>
          </div>
        </>
      )}
    </div>
  );
}

/** The tasks of a slice (one session per area). Pause and redirect are owner-only. */
export function SpaceAgentsPanel({ spaceId, sessions, isOwner, onPause, onRedirect }: Props) {
  return (
    <section style={panelStyle} aria-label="Tasks">
      <h2 style={{ ...headerStyle, margin: 0, fontWeight: 400 }}>Tasks</h2>
      {sessions.length === 0 ? (
        <div style={mutedStyle}>No tasks yet.</div>
      ) : (
        sessions.map(s => <Row key={s.sessionId} spaceId={spaceId} s={s} isOwner={isOwner} onPause={onPause} onRedirect={onRedirect} />)
      )}
    </section>
  );
}
