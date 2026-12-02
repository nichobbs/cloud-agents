import { describe, it, expect, beforeEach, vi } from 'vitest';
import { render, screen, waitFor } from '@testing-library/react';
import { MemoryRouter, Route, Routes } from 'react-router-dom';

// signOut fires a best-effort server-side logout through lib/api; mock it so
// these tests never touch the network.
const mockGetSession = vi.fn();
vi.mock('../lib/api', () => ({
  api: {
    logout: vi.fn().mockResolvedValue(undefined),
    getSession: () => mockGetSession(),
  },
}));

const mockUseAuthConfig = vi.fn();
vi.mock('../context/AuthConfigContext', () => ({
  useAuthConfig: () => mockUseAuthConfig(),
}));

import { completeLogin, signOut } from '../lib/auth';
import { RequireAuth } from './RequireAuth';

function renderGuarded() {
  return render(
    <MemoryRouter initialEntries={['/sessions']}>
      <Routes>
        <Route
          path="/sessions"
          element={
            <RequireAuth>
              <div data-testid="protected-page">secret</div>
            </RequireAuth>
          }
        />
        <Route path="/login" element={<div data-testid="login-page">login</div>} />
      </Routes>
    </MemoryRouter>,
  );
}

beforeEach(() => {
  localStorage.clear();
  sessionStorage.clear();
  mockUseAuthConfig.mockReset();
  mockGetSession.mockReset();
  mockGetSession.mockResolvedValue({ login: 'octocat', userId: 'gh-1', csrfToken: 'csrf-after-reload' });
});

describe('RequireAuth', () => {
  it('shows the standard Loading… placeholder while auth config is still loading', () => {
    mockUseAuthConfig.mockReturnValue({ configured: null, clientId: '' });
    renderGuarded();
    expect(screen.getByText('Loading…')).toBeInTheDocument();
    expect(screen.queryByTestId('protected-page')).not.toBeInTheDocument();
    expect(screen.queryByTestId('login-page')).not.toBeInTheDocument();
  });

  it('renders children when sign-in is not configured on this deployment', () => {
    mockUseAuthConfig.mockReturnValue({ configured: false, clientId: '' });
    renderGuarded();
    expect(screen.getByTestId('protected-page')).toBeInTheDocument();
  });

  it('redirects to /login when configured and not signed in', () => {
    mockUseAuthConfig.mockReturnValue({ configured: true, clientId: 'cid' });
    renderGuarded();
    expect(screen.getByTestId('login-page')).toBeInTheDocument();
    expect(screen.queryByTestId('protected-page')).not.toBeInTheDocument();
  });

  it('checks the session with the server, then renders children when configured and signed in', async () => {
    completeLogin('octocat', 'csrf-1');
    mockUseAuthConfig.mockReturnValue({ configured: true, clientId: 'cid' });
    renderGuarded();
    expect(screen.getByText('Loading…')).toBeInTheDocument();
    expect(await screen.findByTestId('protected-page')).toBeInTheDocument();
    expect(mockGetSession).toHaveBeenCalledTimes(1);
  });

  it('does not wait on the auth config when already signed in', async () => {
    completeLogin('octocat', 'csrf-1');
    mockUseAuthConfig.mockReturnValue({ configured: null, clientId: '' });
    renderGuarded();
    expect(await screen.findByTestId('protected-page')).toBeInTheDocument();
  });

  it('redirects to /login when the server says the session is gone', async () => {
    completeLogin('octocat', 'csrf-1');
    mockGetSession.mockRejectedValue(new Error('401 not signed in'));
    mockUseAuthConfig.mockReturnValue({ configured: true, clientId: 'cid' });
    renderGuarded();
    await waitFor(() => expect(screen.getByTestId('login-page')).toBeInTheDocument());
    expect(screen.queryByTestId('protected-page')).not.toBeInTheDocument();
  });

  it('redirects immediately on sign-out, without waiting for a route change', async () => {
    completeLogin('octocat', 'csrf-1');
    mockUseAuthConfig.mockReturnValue({ configured: true, clientId: 'cid' });
    renderGuarded();
    expect(await screen.findByTestId('protected-page')).toBeInTheDocument();

    signOut();

    await waitFor(() => expect(screen.getByTestId('login-page')).toBeInTheDocument());
  });
});
