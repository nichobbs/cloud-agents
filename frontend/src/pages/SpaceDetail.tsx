import { useCallback, useEffect, useState } from 'react';
import { useParams } from 'react-router-dom';
import { NeedsYouPanel } from '../components/NeedsYouPanel';
import { SpaceAgentsPanel } from '../components/SpaceAgentsPanel';
import { bodyTextStyle, cardStyle, chipStyle, errorStyle, headerStyle, mutedStyle, panelStyle, smallBtnStyle } from '../components/ledgerStyles';
import { useSpace } from '../hooks/useSpace';
import { api } from '../lib/api';
import type { ContractHistory, PlanHistory, Proposal } from '../lib/spaces';

type Tab = 'Plan' | 'Contract' | 'Decisions' | 'Activity';
const TABS: Tab[] = ['Plan', 'Contract', 'Decisions', 'Activity'];

const asNumber = (s: string) => {
  const n = Number(s);
  return Number.isFinite(n) ? n : 0;
};

function ProposalCard({ p, showReason }: { p: Proposal; showReason: boolean }) {
  return (
    <div style={cardStyle} data-testid={`proposal-${p.id}`}>
      <div style={{ display: 'flex', gap: '8px', alignItems: 'center', flexWrap: 'wrap' }}>
        <span style={{ fontSize: '13px', color: '#c9d1d9', wordBreak: 'break-word' }}>{p.title}</span>
        <span style={{ ...chipStyle, color: '#8b949e', borderColor: '#30363d' }}>{p.status}</span>
        {p.decision && <span style={{ ...chipStyle, color: p.decision === 'approved' ? '#56d364' : '#f85149', borderColor: 'currentColor' }}>{p.decision}</span>}
      </div>
      {p.decidedBy && <div style={mutedStyle}>Decided by {p.decidedBy}</div>}
      {showReason && p.reason && (
        <div style={{ ...bodyTextStyle, borderLeft: '3px solid #58a6ff', paddingLeft: '8px' }}>{p.reason}</div>
      )}
    </div>
  );
}

/** One feature slice (a space): header, what needs the viewer, the tasks, then the
 *  plan / contract / decision / activity tabs. Single column. */
export function SpaceDetail() {
  const { id = '' } = useParams();
  const { space, sessions, needsYou, loaded, error, refresh } = useSpace(id);
  const [tab, setTab] = useState<Tab>('Plan');
  const [plan, setPlan] = useState<PlanHistory | null>(null);
  const [contract, setContract] = useState<ContractHistory | null>(null);
  const [proposals, setProposals] = useState<Proposal[]>([]);
  const [actionError, setActionError] = useState('');
  // Load state of the tab data (plan, contract, proposals): empty states only
  // show after a successful load. A reload keeps the data already shown.
  const [tabsStatus, setTabsStatus] = useState<'loading' | 'ready' | 'failed'>('loading');
  const [tabsError, setTabsError] = useState('');

  const loadTabs = useCallback(async () => {
    try {
      const [pl, co, pr] = await Promise.all([api.getPlan(id), api.getContract(id), api.listProposals(id, '')]);
      setPlan(pl);
      setContract(co);
      setProposals([...pr].sort((a, b) => asNumber(b.createdAt) - asNumber(a.createdAt)));
      setTabsStatus('ready');
      setTabsError('');
    } catch (e) {
      setTabsStatus('failed');
      setTabsError(e instanceof Error ? e.message : String(e));
    }
  }, [id]);

  useEffect(() => {
    setTabsStatus('loading');
    setPlan(null);
    setContract(null);
    setProposals([]);
    void loadTabs();
  }, [loadTabs]);

  const act = async (fn: () => Promise<unknown>) => {
    try {
      await fn();
      setActionError('');
    } catch (e) {
      setActionError(e instanceof Error ? e.message : String(e));
    }
    await refresh();
    await loadTabs();
  };

  if (!loaded || !space) {
    return (
      <div style={pageStyle}>
        {error ? <div style={errorStyle}>{error}</div> : <div style={mutedStyle}>Loading...</div>}
      </div>
    );
  }
  const isOwner = space.role === 'owner';
  const decided = proposals.filter(p => p.status === 'decided');

  return (
    <div style={pageStyle}>
      <header style={{ display: 'flex', gap: '8px', alignItems: 'center', flexWrap: 'wrap' }}>
        <h1 style={{ fontSize: '18px', margin: 0, color: '#c9d1d9', wordBreak: 'break-word' }}>{space.name}</h1>
        <span style={{ ...chipStyle, color: '#8b949e', borderColor: '#30363d' }}>{space.status}</span>
        <span style={mutedStyle}>{space.sourceRef}</span>
      </header>
      {(error || actionError) && <div style={errorStyle}>{actionError || error}</div>}
      <NeedsYouPanel
        items={needsYou /* the backend's order: blocking ledger entries first, then oldest first */}
        onDecide={(pid, decision, reason) => act(() => api.decideProposal(id, pid, decision, reason, proposals.find(p => p.id === pid)?.contentHash ?? ''))}
        onApprovePlan={version => act(() => api.approvePlan(id, version))}
        proposals={proposals}
        proposalsStatus={tabsStatus}
      />
      <SpaceAgentsPanel
        spaceId={id}
        sessions={sessions}
        isOwner={isOwner}
        onPause={sid => act(() => api.pauseSession(id, sid))}
        onRedirect={(sid, body) => act(() => api.redirectSession(id, sid, body))}
      />
      <section style={panelStyle}>
        <div role="tablist" style={{ display: 'flex', gap: '6px', flexWrap: 'wrap' }}>
          {TABS.map(t => (
            <button
              key={t}
              type="button"
              role="tab"
              aria-selected={tab === t}
              style={{ ...smallBtnStyle, background: tab === t ? '#1f6feb' : '#21262d' }}
              onClick={() => setTab(t)}
            >
              {t}
            </button>
          ))}
        </div>
        <div role="tabpanel" style={{ display: 'flex', flexDirection: 'column', gap: '8px' }}>
          {tabsStatus === 'loading' && <div style={mutedStyle}>Loading...</div>}
          {tabsStatus === 'failed' && (
            <>
              <div style={errorStyle}>{tabsError}</div>
              <button type="button" style={smallBtnStyle} onClick={() => void loadTabs()}>Retry</button>
            </>
          )}
          {tabsStatus === 'ready' && tab === 'Plan' &&
            (plan?.latest ? (
              <>
                <div style={headerStyle}>Version {plan.latest.version} · {plan.latest.status}</div>
                <div style={bodyTextStyle}>{plan.latest.body}</div>
              </>
            ) : (
              <div style={mutedStyle}>No plan yet.</div>
            ))}
          {tabsStatus === 'ready' && tab === 'Contract' &&
            (contract?.latest ? (
              <>
                <div style={headerStyle}>Version {contract.latest.version}</div>
                <div style={bodyTextStyle}>{contract.latest.body}</div>
              </>
            ) : (
              <div style={mutedStyle}>No contract yet.</div>
            ))}
          {tabsStatus === 'ready' && tab === 'Decisions' &&
            (decided.length === 0 ? (
              <div style={mutedStyle}>No decisions yet.</div>
            ) : (
              decided.map(p => <ProposalCard key={p.id} p={p} showReason />)
            ))}
          {tabsStatus === 'ready' && tab === 'Activity' &&
            (proposals.length === 0 ? (
              <div style={mutedStyle}>No activity yet.</div>
            ) : (
              proposals.map(p => <ProposalCard key={p.id} p={p} showReason={false} />)
            ))}
        </div>
      </section>
    </div>
  );
}

const pageStyle: React.CSSProperties = {
  maxWidth: '720px',
  margin: '0 auto',
  padding: '16px',
  display: 'flex',
  flexDirection: 'column',
  gap: '12px',
  boxSizing: 'border-box',
};
