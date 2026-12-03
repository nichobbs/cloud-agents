import { useState } from 'react';
import { Link } from 'react-router-dom';
import type { NeedsYouItem, Proposal } from '../lib/spaces';
import {
  cardStyle, chipStyle, dangerBtnStyle, headerStyle, inputStyle, linkStyle, mutedStyle, panelStyle, primaryBtnStyle, smallBtnStyle,
} from './ledgerStyles';

const KIND_LABEL: Record<NeedsYouItem['kind'], string> = {
  plan_draft: 'Plan draft',
  proposal: 'Proposal',
  ledger_entry: 'Ledger entry',
};

interface Props {
  items: NeedsYouItem[];
  onDecide: (proposalId: string, decision: 'approved' | 'rejected', reason: string) => void | Promise<void>;
  /** Receives the plan draft's version (the item id). */
  onApprovePlan: (version: string) => void | Promise<void>;
  /** The space's proposals (joined to needs-you items by id) so the owner can
   *  read the detail, recommendation and proposed body before deciding. */
  proposals?: Proposal[];
  proposalsStatus?: 'loading' | 'ready' | 'failed';
}

const detailBox: React.CSSProperties = {
  display: 'flex', flexDirection: 'column', gap: '6px', borderLeft: '3px solid #30363d', paddingLeft: '8px',
  fontSize: '13px', color: '#c9d1d9', wordBreak: 'break-word',
};
const pre: React.CSSProperties = { whiteSpace: 'pre-wrap', margin: 0, fontFamily: 'inherit' };

function ProposalDetail({ p }: { p: Proposal }) {
  return (
    <div style={detailBox} data-testid={`proposal-detail-${p.id}`}>
      <div style={mutedStyle}>{p.kind.replace('_', ' ')}</div>
      {p.detail && <pre style={pre}>{p.detail}</pre>}
      {p.recommendation && (
        <div><strong>Recommendation:</strong> <span style={{ whiteSpace: 'pre-wrap' }}>{p.recommendation}</span></div>
      )}
      {p.proposedBody && (
        <div>
          <strong>Proposed body:</strong>
          <pre style={pre}>{p.proposedBody}</pre>
        </div>
      )}
      {!p.detail && !p.recommendation && !p.proposedBody && <div style={mutedStyle}>No further detail.</div>}
    </div>
  );
}

function Row({ item, onDecide, onApprovePlan, proposals, proposalsStatus }: { item: NeedsYouItem } & Pick<Props, 'onDecide' | 'onApprovePlan' | 'proposals' | 'proposalsStatus'>) {
  const [reason, setReason] = useState('');
  const [expanded, setExpanded] = useState(false);
  const proposal = item.kind === 'proposal' ? proposals?.find(p => p.id === item.id) : undefined;
  // Approve needs the owner to have actually opened the proposal's detail.
  const viewed = expanded && proposal !== undefined;
  const actionable = item.actionable === 'true';
  const hasReason = reason.trim() !== '';
  const fieldId = `reason-${item.kind}-${item.id}`;
  return (
    <div style={cardStyle} data-testid={`needs-you-${item.id}`}>
      <div style={{ display: 'flex', gap: '8px', alignItems: 'center', flexWrap: 'wrap' }}>
        <span style={{ ...chipStyle, color: '#8b949e', borderColor: '#30363d' }}>{KIND_LABEL[item.kind]}</span>
        <span style={{ fontSize: '13px', color: '#c9d1d9', wordBreak: 'break-word' }}>{item.title}</span>
      </div>
      {item.kind === 'ledger_entry' && (
        <Link to={`/sessions/${item.sessionId}`} style={{ ...linkStyle, fontSize: '12px' }}>
          Open session
        </Link>
      )}
      {actionable && item.kind === 'plan_draft' && (
        <div>
          <button type="button" style={primaryBtnStyle} onClick={() => void onApprovePlan(item.id)}>
            Approve plan
          </button>
        </div>
      )}
      {item.kind === 'proposal' && (
        <>
          {proposal ? (
            <>
              <div>
                <button type="button" style={smallBtnStyle} aria-expanded={expanded} onClick={() => setExpanded(v => !v)}>
                  {expanded ? 'Hide details' : 'Show details'}
                </button>
              </div>
              {expanded && <ProposalDetail p={proposal} />}
            </>
          ) : proposalsStatus === 'failed' ? (
            <div style={mutedStyle}>Proposal details could not be loaded.</div>
          ) : (
            <div style={mutedStyle}>Loading proposal details...</div>
          )}
        </>
      )}
      {actionable && item.kind === 'proposal' && (
        <>
          <label htmlFor={fieldId} style={mutedStyle}>Reason</label>
          <input
            id={fieldId}
            aria-label="Reason"
            style={inputStyle}
            placeholder="Why? (required)"
            value={reason}
            onChange={e => setReason(e.target.value)}
          />
          <div style={{ display: 'flex', gap: '8px' }}>
            <button
              type="button"
              style={primaryBtnStyle}
              disabled={!hasReason || !viewed}
              title={viewed ? undefined : 'Show the proposal details before approving'}
              onClick={() => void onDecide(item.id, 'approved', reason.trim())}
            >
              Approve
            </button>
            <button
              type="button"
              style={dangerBtnStyle}
              disabled={!hasReason}
              onClick={() => void onDecide(item.id, 'rejected', reason.trim())}
            >
              Reject
            </button>
          </div>
          {!viewed && <div style={mutedStyle}>Show the details to enable Approve.</div>}
        </>
      )}
    </div>
  );
}

/** What is waiting on the viewer in a space. Decision controls appear only on
 *  items the viewer can act on; a decision always carries a reason. */
export function NeedsYouPanel({ items, onDecide, onApprovePlan, proposals, proposalsStatus }: Props) {
  return (
    <section style={panelStyle} aria-label="Needs you">
      <h2 style={{ ...headerStyle, margin: 0, fontWeight: 400 }}>Needs you</h2>
      {items.length === 0 ? (
        <div style={mutedStyle}>Nothing needs you.</div>
      ) : (
        items.map(i => <Row key={`${i.kind}-${i.id}`} item={i} onDecide={onDecide} onApprovePlan={onApprovePlan} proposals={proposals} proposalsStatus={proposalsStatus} />)
      )}
    </section>
  );
}
