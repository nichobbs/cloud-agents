import { describe, it, expect, beforeEach, vi } from 'vitest';
import { render, screen, fireEvent, waitFor } from '@testing-library/react';
import { MemoryRouter, Route, Routes } from 'react-router-dom';

vi.mock('../hooks/useSpace', () => ({ useSpace: vi.fn() }));
vi.mock('../lib/api', () => ({
  api: {
    getPlan: vi.fn(),
    getContract: vi.fn(),
    listProposals: vi.fn(),
    decideProposal: vi.fn(),
    approvePlan: vi.fn(),
    pauseSession: vi.fn(),
    redirectSession: vi.fn(),
  },
}));

import { useSpace } from '../hooks/useSpace';
import { api } from '../lib/api';
import { SpaceDetail } from './SpaceDetail';

const refresh = vi.fn();
const base = {
  space: { id: 'sp1', name: 'Shop', ownerUserId: 'u1', sourceRef: 'acme/shop', status: 'active', createdAt: '1', updatedAt: '1', role: 'owner' },
  sessions: [{ sessionId: 's1', area: 'backend', status: 'running', harness: 'claude', lastActivity: '1' }],
  needsYou: [{ kind: 'proposal' as const, id: 'p1', title: 'Use Postgres', sessionId: 's1', actionable: 'true' as const, createdAt: '1' }],
  loaded: true,
  error: '',
  refresh,
};

const proposal = (over: object) => ({
  id: 'p', spaceId: 'sp1', kind: 'plan_change', status: 'open', title: 'T', detail: '', optionsJson: '', recommendation: '',
  proposedBody: '', raisedBySession: 's1', raisedByUser: '', decision: '', decidedBy: '', reason: '', createdAt: '1', decidedAt: '', contentHash: 'hash-' + String((over as { id?: string }).id ?? 'p'),
  ...over,
});

function renderPage() {
  return render(
    <MemoryRouter initialEntries={['/spaces/sp1']}>
      <Routes><Route path="/spaces/:id" element={<SpaceDetail />} /></Routes>
    </MemoryRouter>,
  );
}

describe('SpaceDetail', () => {
  beforeEach(() => {
    refresh.mockReset().mockResolvedValue(undefined);
    vi.mocked(useSpace).mockReturnValue(base as never);
    vi.mocked(api.getPlan).mockReset().mockResolvedValue({ latest: { spaceId: 'sp1', version: '2', body: 'Ship the MVP', status: 'approved', createdBy: '', approvedBy: '', createdAt: '1', approvedAt: '1' }, versions: [] });
    vi.mocked(api.getContract).mockReset().mockResolvedValue({ latest: null, versions: [] });
    vi.mocked(api.listProposals).mockReset().mockResolvedValue([
      proposal({ id: 'old', title: 'Old one', createdAt: '1' }),
      proposal({ id: 'p1', title: 'Use Postgres', detail: 'Joins matter', proposedBody: 'PG body', createdAt: '3' }),
      proposal({ id: 'dec', title: 'Pick queue', status: 'decided', decision: 'approved', decidedBy: 'alice', reason: 'Simplest option', createdAt: '2' }),
    ] as never);
    vi.mocked(api.decideProposal).mockReset().mockResolvedValue({} as never);
  });

  it('renders Needs you before the agents', async () => {
    renderPage();
    const needs = await screen.findByRole('heading', { name: 'Needs you' });
    const agents = screen.getByRole('heading', { name: 'Agents' });
    expect(needs.compareDocumentPosition(agents) & Node.DOCUMENT_POSITION_FOLLOWING).toBeTruthy();
    expect(screen.getByText('active')).toBeInTheDocument();
  });

  it('renders the needs-you queue in the order the backend sent it', async () => {
    vi.mocked(useSpace).mockReturnValue({
      ...base,
      needsYou: [
        { kind: 'proposal' as const, id: 'p1', title: 'Backend first proposal', sessionId: 's1', actionable: 'true' as const, createdAt: '5' },
        { kind: 'ledger_entry' as const, id: 'l1', title: 'Backend second review', sessionId: 's1', actionable: 'false' as const, createdAt: '1' },
      ],
    } as never);
    renderPage();
    const first = await screen.findByText('Backend first proposal');
    const second = screen.getByText('Backend second review');
    expect(first.compareDocumentPosition(second) & Node.DOCUMENT_POSITION_FOLLOWING).toBeTruthy();
  });

  it('decides a proposal and refreshes', async () => {
    renderPage();
    fireEvent.change(await screen.findByLabelText('Reason'), { target: { value: 'Because' } });
    const approve = screen.getByRole('button', { name: 'Approve' });
    expect(approve).toBeDisabled();
    fireEvent.click(await screen.findByRole('button', { name: 'Show details' }));
    expect(screen.getByText('PG body')).toBeInTheDocument();
    fireEvent.click(approve);
    await waitFor(() => expect(api.decideProposal).toHaveBeenCalledWith('sp1', 'p1', 'approved', 'Because', 'hash-p1'));
    await waitFor(() => expect(refresh).toHaveBeenCalled());
  });

  it('shows the plan, and decided proposals with their reason', async () => {
    renderPage();
    expect(await screen.findByText('Ship the MVP')).toBeInTheDocument();
    fireEvent.click(screen.getByRole('tab', { name: 'Contract' }));
    expect(await screen.findByText('No contract yet.')).toBeInTheDocument();
    fireEvent.click(screen.getByRole('tab', { name: 'Decisions' }));
    expect(await screen.findByText('Simplest option')).toBeInTheDocument();
    expect(screen.getByText('Pick queue')).toBeInTheDocument();
    expect(screen.queryByText('Old one')).toBeNull();
    fireEvent.click(screen.getByRole('tab', { name: 'Activity' }));
    expect(await screen.findByText('Old one')).toBeInTheDocument();
  });

  describe('Decisions tab load states', () => {
    const openDecisions = () => fireEvent.click(screen.getByRole('tab', { name: 'Decisions' }));

    it('shows loading, not the empty message, while proposals load', async () => {
      vi.mocked(api.listProposals).mockReturnValue(new Promise(() => {}) as never);
      renderPage();
      openDecisions();
      expect(await screen.findByText('Loading...', { selector: '[role="tabpanel"] *' })).toBeInTheDocument();
      expect(screen.queryByText('No decisions yet.')).toBeNull();
    });

    it('shows the error with retry, not the empty message, after a failed load', async () => {
      vi.mocked(api.listProposals).mockRejectedValueOnce(new Error('boom'));
      renderPage();
      openDecisions();
      expect(await screen.findByText('boom')).toBeInTheDocument();
      expect(screen.queryByText('No decisions yet.')).toBeNull();
      fireEvent.click(screen.getByRole('button', { name: 'Retry' }));
      expect(await screen.findByText('Simplest option')).toBeInTheDocument();
      expect(screen.queryByText('boom')).toBeNull();
    });

    it('shows the empty message after a successful load with no decided proposals', async () => {
      vi.mocked(api.listProposals).mockResolvedValue([proposal({ id: 'o', title: 'Open one' })] as never);
      renderPage();
      openDecisions();
      expect(await screen.findByText('No decisions yet.')).toBeInTheDocument();
    });

    it('lists decided proposals with their recorded reason', async () => {
      renderPage();
      openDecisions();
      expect(await screen.findByText('Simplest option')).toBeInTheDocument();
      expect(screen.getByText('Pick queue')).toBeInTheDocument();
      expect(screen.queryByText('No decisions yet.')).toBeNull();
    });
  });
});
