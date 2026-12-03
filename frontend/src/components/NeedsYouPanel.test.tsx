import { describe, it, expect, vi } from 'vitest';
import { render, screen, fireEvent } from '@testing-library/react';
import { MemoryRouter } from 'react-router-dom';
import { NeedsYouPanel } from './NeedsYouPanel';
import type { NeedsYouItem } from '../lib/spaces';

const item = (over: Partial<NeedsYouItem>): NeedsYouItem => ({
  kind: 'proposal',
  id: 'p1',
  title: 'Use Postgres',
  sessionId: 's1',
  actionable: 'true',
  createdAt: '1',
  ...over,
});

function renderPanel(items: NeedsYouItem[], onDecide = vi.fn(), onApprovePlan = vi.fn()) {
  render(
    <MemoryRouter>
      <NeedsYouPanel items={items} onDecide={onDecide} onApprovePlan={onApprovePlan} />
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
    fireEvent.change(screen.getByLabelText('Reason'), { target: { value: '  ' } });
    expect(approve).toBeDisabled();
    fireEvent.change(screen.getByLabelText('Reason'), { target: { value: 'Fits our stack' } });
    expect(approve).toBeEnabled();
    fireEvent.click(approve);
    expect(onDecide).toHaveBeenCalledWith('p1', 'approved', 'Fits our stack');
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
