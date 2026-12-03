import { useState } from 'react';
import { Link } from 'react-router-dom';
import type { SpaceSessionSummary } from '../lib/spaces';
import { cardStyle, chipStyle, headerStyle, inputStyle, linkStyle, mutedStyle, panelStyle, smallBtnStyle } from './ledgerStyles';

interface Props {
  sessions: SpaceSessionSummary[];
  isOwner: boolean;
  onPause: (sessionId: string) => void | Promise<void>;
  onRedirect: (sessionId: string, body: string) => void | Promise<void>;
}

function Row({ s, isOwner, onPause, onRedirect }: { s: SpaceSessionSummary } & Omit<Props, 'sessions'>) {
  const [text, setText] = useState('');
  return (
    <div style={cardStyle}>
      <div style={{ display: 'flex', gap: '8px', alignItems: 'center', flexWrap: 'wrap' }}>
        <Link to={`/sessions/${s.sessionId}`} style={{ ...linkStyle, fontSize: '13px' }}>
          {s.area || s.sessionId}
        </Link>
        <span style={{ ...chipStyle, color: '#8b949e', borderColor: '#30363d' }}>{s.status}</span>
        <span style={mutedStyle}>{s.harness}</span>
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
              placeholder="Redirect this agent"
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

/** The agents working in a space. Pause and redirect are owner-only. */
export function SpaceAgentsPanel({ sessions, isOwner, onPause, onRedirect }: Props) {
  return (
    <section style={panelStyle} aria-label="Agents">
      <h2 style={{ ...headerStyle, margin: 0, fontWeight: 400 }}>Agents</h2>
      {sessions.length === 0 ? (
        <div style={mutedStyle}>No agents yet.</div>
      ) : (
        sessions.map(s => <Row key={s.sessionId} s={s} isOwner={isOwner} onPause={onPause} onRedirect={onRedirect} />)
      )}
    </section>
  );
}
