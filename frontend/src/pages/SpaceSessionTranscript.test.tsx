import { describe, it, expect, beforeEach, vi } from 'vitest';
import { render, screen } from '@testing-library/react';
import { MemoryRouter, Route, Routes } from 'react-router-dom';

vi.mock('../lib/api', () => ({ api: { getSpaceSessionMessages: vi.fn() } }));

import { api } from '../lib/api';
import { SpaceSessionTranscript } from './SpaceSessionTranscript';

function renderPage() {
  render(
    <MemoryRouter initialEntries={['/spaces/sp1/sessions/s1']}>
      <Routes><Route path="/spaces/:id/sessions/:sid" element={<SpaceSessionTranscript />} /></Routes>
    </MemoryRouter>,
  );
}

describe('SpaceSessionTranscript', () => {
  beforeEach(() => {
    vi.mocked(api.getSpaceSessionMessages).mockReset();
  });

  it('renders messages read-only and fetches by space and session id', async () => {
    vi.mocked(api.getSpaceSessionMessages).mockResolvedValue([
      { id: 'm1', sessionId: 's1', role: 'user', content: 'Do the thing', seq: '1', createdAt: '1' },
      { id: 'm2', sessionId: 's1', role: 'agent', content: 'Done it', seq: '2', createdAt: '2' },
    ]);
    renderPage();
    expect(screen.getByText('Loading...')).toBeInTheDocument();
    expect(await screen.findByText('Do the thing')).toBeInTheDocument();
    expect(screen.getByText('Done it')).toBeInTheDocument();
    expect(api.getSpaceSessionMessages).toHaveBeenCalledWith('sp1', 's1');
    expect(screen.queryByRole('textbox')).toBeNull();
    expect(screen.getByRole('link', { name: 'Back to slice' })).toHaveAttribute('href', '/spaces/sp1');
  });

  it('shows an empty state', async () => {
    vi.mocked(api.getSpaceSessionMessages).mockResolvedValue([]);
    renderPage();
    expect(await screen.findByText('No messages yet.')).toBeInTheDocument();
  });

  it('shows an error', async () => {
    vi.mocked(api.getSpaceSessionMessages).mockRejectedValue(new Error('Session not found'));
    renderPage();
    expect(await screen.findByText('Session not found')).toBeInTheDocument();
  });
});
