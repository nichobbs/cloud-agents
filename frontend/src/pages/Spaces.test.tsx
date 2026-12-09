import { describe, it, expect, beforeEach, vi } from 'vitest';
import { render, screen, within } from '@testing-library/react';
import { MemoryRouter } from 'react-router-dom';

vi.mock('../lib/api', () => ({
  api: { listSpaces: vi.fn(), getNeedsYou: vi.fn(), createSpace: vi.fn() },
}));

import { api } from '../lib/api';
import { Spaces } from './Spaces';

const space = (id: string, name: string) => ({
  id, name, ownerUserId: `owner-${id}`, sourceRef: 'acme/shop', status: 'planning', createdAt: '1', updatedAt: '1', role: 'member',
});
const ny = (id: string, actionable: 'true' | 'false') => ({
  kind: 'proposal' as const, id, title: id, sessionId: 's', actionable, createdAt: '1',
});

describe('Spaces', () => {
  beforeEach(() => {
    vi.mocked(api.listSpaces).mockReset().mockResolvedValue([space('a', 'Alpha'), space('b', 'Beta')]);
    vi.mocked(api.getNeedsYou).mockReset().mockImplementation(async id =>
      id === 'a' ? [ny('1', 'true'), ny('2', 'true'), ny('3', 'false')] : [],
    );
  });

  it('shows the waiting count on each card', async () => {
    render(<MemoryRouter><Spaces /></MemoryRouter>);
    const alpha = await screen.findByRole('link', { name: /Alpha/ });
    expect(alpha).toHaveAttribute('href', '/spaces/a');
    expect(await within(alpha).findByText('2 waiting')).toBeInTheDocument();
    expect(within(alpha).getByText('owner-a')).toBeInTheDocument();
    expect(within(alpha).getByText('planning')).toBeInTheDocument();
    const beta = screen.getByRole('link', { name: /Beta/ });
    expect(await within(beta).findByText('0 waiting')).toBeInTheDocument();
    expect(api.getNeedsYou).toHaveBeenCalledWith('a');
  });

  it('shows an empty state', async () => {
    vi.mocked(api.listSpaces).mockResolvedValue([]);
    render(<MemoryRouter><Spaces /></MemoryRouter>);
    expect(await screen.findByText('No slices yet.')).toBeInTheDocument();
  });
});
