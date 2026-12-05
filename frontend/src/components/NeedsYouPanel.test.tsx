import { describe, it, expect, vi } from 'vitest';
import { render, screen, fireEvent } from '@testing-library/react';
import { MemoryRouter } from 'react-router-dom';
import { NeedsYouPanel } from './NeedsYouPanel';
import type { NeedsYouItem, Proposal } from '../lib/spaces';

const item = (over: Partial<NeedsYouItem>): NeedsYouItem => ({
  kind: 'proposal',
  id: 'p1',
  title: 'Use Postgres',
  sessionId: 's1',
  actionable: 'true',
  createdAt: '1',
  ...over,
});

const prop = (over: Partial<Proposal>): Proposal => ({
  id: 'p1', spaceId: 'sp', kind: 'plan_change', status: 'open', title: 'Use Postgres', detail: 'Because of joins',
  optionsJson: '', recommendation: 'Go with Postgres', proposedBody: 'NEW BODY TEXT', raisedBySession: 's1', raisedByUser: '',
  decision: '', decidedBy: '', reason: '', createdAt: '1', decidedAt: '', contentHash: 'hash-' + (over.id ?? 'p1'), ...over,
});

function renderPanel(
  items: NeedsYouItem[], onDecide = vi.fn(), onApprovePlan = vi.fn(),
  proposals: Proposal[] = [prop({}), prop({ id: 'a' }), prop({ id: 'b' })],
  proposalsStatus: 'loading' | 'ready' | 'failed' = 'ready',
) {
  render(
    <MemoryRouter>
      <NeedsYouPanel items={items} onDecide={onDecide} onApprovePlan={onApprovePlan} proposals={proposals} proposalsStatus={proposalsStatus} />
    </MemoryRouter>,
  );
  return { onDecide, onApprovePlan };
}

describe('NeedsYouPanel', () => {
  it('shows decision buttons only for actionable items', () => {
    renderPanel([item({ id: 'a' }), item({ id: 'b', title: 'Not yours', actionable: 'false' })]);
    expect(screen.getAllByRole('button', { name: 'Approve' })).toHaveLength(1);
    expect(screen.getAllByRole('button', { name: 'Reject' })).toHaveLength(1);
    expect(screen.getAllByLabelText('Reason')).toHaveLength(1);
    expect(screen.getByText('Not yours')).toBeInTheDocument();
  });

  it('disables Approve until a reason is entered', () => {
    const { onDecide } = renderPanel([item({})]);
    const approve = screen.getByRole('button', { name: 'Approve' });
    const reject = screen.getByRole('button', { name: 'Reject' });
    expect(approve).toBeDisabled();
    expect(reject).toBeDisabled();
    fireEvent.click(screen.getByRole('button', { name: 'Show details' }));
    fireEvent.change(screen.getByLabelText('Reason'), { target: { value: '  ' } });
    expect(approve).toBeDisabled();
    fireEvent.change(screen.getByLabelText('Reason'), { target: { value: 'Fits our stack' } });
    expect(approve).toBeEnabled();
    fireEvent.click(approve);
    expect(onDecide).toHaveBeenCalledWith('p1', 'approved', 'Fits our stack');
  });

  it('blocks Approve until the proposal detail is expanded, but not Reject', () => {
    const { onDecide } = renderPanel([item({})]);
    fireEvent.change(screen.getByLabelText('Reason'), { target: { value: 'ok' } });
    expect(screen.getByRole('button', { name: 'Approve' })).toBeDisabled();
    expect(screen.getByRole('button', { name: 'Reject' })).toBeEnabled();
    expect(screen.queryByText('NEW BODY TEXT')).toBeNull();
    fireEvent.click(screen.getByRole('button', { name: 'Show details' }));
    expect(screen.getByText('Because of joins')).toBeInTheDocument();
    expect(screen.getByText('Go with Postgres')).toBeInTheDocument();
    expect(screen.getByText('NEW BODY TEXT')).toBeInTheDocument();
    expect(screen.getByRole('button', { name: 'Approve' })).toBeEnabled();
    fireEvent.click(screen.getByRole('button', { name: 'Approve' }));
    expect(onDecide).toHaveBeenCalledWith('p1', 'approved', 'ok');
  });

  it('keeps Approve blocked while details load or when they failed', () => {
    renderPanel([item({})], vi.fn(), vi.fn(), [], 'loading');
    expect(screen.getByText('Loading proposal details...')).toBeInTheDocument();
    expect(screen.getByRole('button', { name: 'Approve' })).toBeDisabled();
  });

  it('shows an error note when proposals failed to load', () => {
    renderPanel([item({})], vi.fn(), vi.fn(), [], 'failed');
    expect(screen.getByText('Proposal details could not be loaded.')).toBeInTheDocument();
    expect(screen.getByRole('button', { name: 'Approve' })).toBeDisabled();
  });

  it('approves a plan draft with a single action and links ledger entries to their session', () => {
    const { onApprovePlan } = renderPanel([
      item({ kind: 'plan_draft', id: '3', title: 'Plan v3' }),
      item({ kind: 'ledger_entry', id: 'l1', title: 'Blocked', sessionId: 's9' }),
    ]);
    fireEvent.click(screen.getByRole('button', { name: 'Approve plan' }));
    expect(onApprovePlan).toHaveBeenCalledWith('3');
    expect(screen.queryByRole('button', { name: 'Approve' })).toBeNull();
    expect(screen.getByRole('link', { name: 'Open session' })).toHaveAttribute('href', '/sessions/s9');
  });

  it('shows an empty state', () => {
    renderPanel([]);
    expect(screen.getByText('Nothing needs you.')).toBeInTheDocument();
  });
});
