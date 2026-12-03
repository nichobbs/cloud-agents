import { describe, it, expect, vi } from 'vitest';
import { render, screen, fireEvent } from '@testing-library/react';
import { MemoryRouter } from 'react-router-dom';
import { SpaceAgentsPanel } from './SpaceAgentsPanel';

const sessions = [{ sessionId: 's1', area: 'backend', status: 'running', harness: 'claude', lastActivity: '1' }];

function renderPanel(isOwner: boolean, onPause = vi.fn(), onRedirect = vi.fn()) {
  render(
    <MemoryRouter>
      <SpaceAgentsPanel spaceId="sp1" sessions={sessions} isOwner={isOwner} onPause={onPause} onRedirect={onRedirect} />
    </MemoryRouter>,
  );
  return { onPause, onRedirect };
}

describe('SpaceAgentsPanel', () => {
  it('hides pause and redirect for non-owners', () => {
    renderPanel(false);
    expect(screen.getByRole('link', { name: /backend/ })).toHaveAttribute('href', '/spaces/sp1/sessions/s1');
    expect(screen.queryByRole('link', { name: 'Full session' })).toBeNull();
    expect(screen.queryByRole('button', { name: 'Pause' })).toBeNull();
    expect(screen.queryByRole('button', { name: 'Send' })).toBeNull();
    expect(screen.queryByLabelText('Redirect')).toBeNull();
  });

  it('lets an owner pause and redirect', () => {
    const { onPause, onRedirect } = renderPanel(true);
    expect(screen.getByRole('link', { name: /backend/ })).toHaveAttribute('href', '/spaces/sp1/sessions/s1');
    expect(screen.getByRole('link', { name: 'Full session' })).toHaveAttribute('href', '/sessions/s1');
    fireEvent.click(screen.getByRole('button', { name: 'Pause' }));
    expect(onPause).toHaveBeenCalledWith('s1');
    const send = screen.getByRole('button', { name: 'Send' });
    expect(send).toBeDisabled();
    fireEvent.change(screen.getByLabelText('Redirect'), { target: { value: 'Focus on tests' } });
    fireEvent.click(send);
    expect(onRedirect).toHaveBeenCalledWith('s1', 'Focus on tests');
  });

  it('shows an empty state', () => {
    render(
      <MemoryRouter>
        <SpaceAgentsPanel spaceId="sp1" sessions={[]} isOwner={false} onPause={vi.fn()} onRedirect={vi.fn()} />
      </MemoryRouter>,
    );
    expect(screen.getByText('No agents yet.')).toBeInTheDocument();
  });
});
