import { useState } from 'react';
import { Link } from 'react-router-dom';
import type { NeedsYouItem } from '../lib/spaces';
import {
  cardStyle, chipStyle, dangerBtnStyle, headerStyle, inputStyle, linkStyle, mutedStyle, panelStyle, primaryBtnStyle,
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
}

function Row({ item, onDecide, onApprovePlan }: { item: NeedsYouItem } & Pick<Props, 'onDecide' | 'onApprovePlan'>) {
  const [reason, setReason] = useState('');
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
              disabled={!hasReason}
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
        </>
      )}
    </div>
  );
}

/** What is waiting on the viewer in a space. Decision controls appear only on
 *  items the viewer can act on; a decision always carries a reason. */
export function NeedsYouPanel({ items, onDecide, onApprovePlan }: Props) {
  return (
    <section style={panelStyle} aria-label="Needs you">
      <h2 style={{ ...headerStyle, margin: 0, fontWeight: 400 }}>Needs you</h2>
      {items.length === 0 ? (
        <div style={mutedStyle}>Nothing needs you.</div>
      ) : (
        items.map(i => <Row key={`${i.kind}-${i.id}`} item={i} onDecide={onDecide} onApprovePlan={onApprovePlan} />)
      )}
    </section>
  );
}
