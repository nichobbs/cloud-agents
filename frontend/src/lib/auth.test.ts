import { describe, it, expect, beforeEach, vi } from 'vitest';

// signOut fires a best-effort server-side logout through lib/api; mock it so
// these tests never touch the network.
vi.mock('./api', () => ({
  api: {
    logout: vi.fn().mockResolvedValue(undefined),
    getSession: vi.fn(),
  },
}));

import { api } from './api';
import {
  AUTH_CHANGED_EVENT,
  authorizeUrl,
  completeLogin,
  bootstrapSession,
  getCsrfToken,
  purgeLegacyToken,
  sessionEnded,
  getLogin,
  isSignedIn,
  newOAuthState,
  setReturnPath,
  signOut,
  takeReturnPath,
  takeStoredState,
} from './auth';
import { getConnection } from './connections';

beforeEach(() => {
  localStorage.clear();
  sessionStorage.clear();
  vi.mocked(api.logout).mockClear();
  vi.mocked(api.logout).mockResolvedValue(undefined);
  vi.mocked(api.getSession).mockReset();
});

describe('newOAuthState', () => {
  it('produces 32 hex chars, different every time', () => {
    const a = newOAuthState();
    const b = newOAuthState();
    expect(a).toMatch(/^[0-9a-f]{32}$/);
    expect(b).toMatch(/^[0-9a-f]{32}$/);
    expect(a).not.toBe(b);
  });
});

describe('authorizeUrl', () => {
  it('carries client id, callback redirect, scopes, and state', () => {
    const url = new URL(authorizeUrl('cid123', 'state456'));
    expect(url.origin + url.pathname).toBe('https://github.com/login/oauth/authorize');
    expect(url.searchParams.get('client_id')).toBe('cid123');
    expect(url.searchParams.get('redirect_uri')).toBe(`${window.location.origin}/auth/callback`);
    expect(url.searchParams.get('scope')).toBe('repo read:user read:org');
    expect(url.searchParams.get('state')).toBe('state456');
  });
});

describe('takeStoredState', () => {
  it('returns the stored state exactly once', () => {
    sessionStorage.setItem('cloud_agents_oauth_state', 'once');
    expect(takeStoredState()).toBe('once');
    expect(takeStoredState()).toBe('');
  });
});

describe('setReturnPath / takeReturnPath', () => {
  it('returns the stored path exactly once', () => {
    setReturnPath('/prompts');
    expect(takeReturnPath()).toBe('/prompts');
    expect(takeReturnPath()).toBe('');
  });

  it('is empty when nothing was stored', () => {
    expect(takeReturnPath()).toBe('');
  });
});

describe('completeLogin / signOut', () => {
  it('completeLogin stores the login and the CSRF token, and no GitHub token anywhere', () => {
    completeLogin('octocat', 'csrf-1');
    expect(getLogin()).toBe('octocat');
    expect(getCsrfToken()).toBe('csrf-1');
    expect(isSignedIn()).toBe(true);
    expect(getConnection('github')).toBe('');
    expect(localStorage.getItem('cloud_agents_token')).toBeNull();
    expect(JSON.stringify({ ...localStorage })).not.toMatch(/gho_|ghp_/);
  });

  it('completeLogin fires AUTH_CHANGED_EVENT so RequireAuth notices without a route change', () => {
    const handler = vi.fn();
    window.addEventListener(AUTH_CHANGED_EVENT, handler);
    completeLogin('octocat', 'csrf-1');
    window.removeEventListener(AUTH_CHANGED_EVENT, handler);
    expect(handler).toHaveBeenCalledTimes(1);
  });

  it('signOut forgets the login and the CSRF token, and calls the server-side logout', () => {
    completeLogin('octocat', 'csrf-1');
    signOut();
    expect(api.logout).toHaveBeenCalledTimes(1);
    expect(getLogin()).toBe('');
    expect(getCsrfToken()).toBe('');
    expect(isSignedIn()).toBe(false);
  });

  it('signOut fires AUTH_CHANGED_EVENT so RequireAuth notices without a route change', () => {
    completeLogin('octocat', 'csrf-1');
    const handler = vi.fn();
    window.addEventListener(AUTH_CHANGED_EVENT, handler);
    signOut();
    window.removeEventListener(AUTH_CHANGED_EVENT, handler);
    expect(handler).toHaveBeenCalledTimes(1);
  });

  it('signOut still clears local state when the server-side logout rejects', async () => {
    completeLogin('octocat', 'csrf-1');
    vi.mocked(api.logout).mockRejectedValueOnce(new Error('server unreachable'));
    signOut();
    expect(api.logout).toHaveBeenCalledTimes(1);
    expect(getLogin()).toBe('');
    expect(isSignedIn()).toBe(false);
    await Promise.resolve();
  });

  it('sessionEnded forgets locally without calling the server', () => {
    completeLogin('octocat', 'csrf-1');
    sessionEnded();
    expect(api.logout).not.toHaveBeenCalled();
    expect(isSignedIn()).toBe(false);
  });
});

describe('purgeLegacyToken', () => {
  it('deletes the old bearer and the GitHub connection that is that same token', () => {
    localStorage.setItem('cloud_agents_token', 'gho_legacy');
    localStorage.setItem('cloud_agents_login', 'octocat');
    localStorage.setItem('cloud_agents_connections', JSON.stringify({ github: 'gho_legacy', anthropic: 'sk-ant-keep' }));
    purgeLegacyToken();
    expect(localStorage.getItem('cloud_agents_token')).toBeNull();
    expect(getConnection('github')).toBe('');
    expect(getConnection('anthropic')).toBe('sk-ant-keep');
  });

  it('keeps a personal access token the user pasted themselves', () => {
    localStorage.setItem('cloud_agents_token', 'gho_legacy');
    localStorage.setItem('cloud_agents_connections', JSON.stringify({ github: 'github_pat_mine' }));
    purgeLegacyToken();
    expect(localStorage.getItem('cloud_agents_token')).toBeNull();
    expect(getConnection('github')).toBe('github_pat_mine');
  });

  it('is a no-op on a clean browser, and safe to repeat', () => {
    purgeLegacyToken();
    purgeLegacyToken();
    expect(localStorage.length).toBe(0);
  });
});

describe('bootstrapSession', () => {
  it('learns the CSRF token from the server for a device that thinks it is signed in', async () => {
    localStorage.setItem('cloud_agents_login', 'octocat');
    vi.mocked(api.getSession).mockResolvedValueOnce({ login: 'octocat', userId: 'gh-1', csrfToken: 'csrf-fresh' });
    expect(await bootstrapSession()).toBe(true);
    expect(getCsrfToken()).toBe('csrf-fresh');
  });

  it('does not call the server when not signed in', async () => {
    expect(await bootstrapSession()).toBe(false);
    expect(api.getSession).not.toHaveBeenCalled();
  });

  it('forgets the login when the server answers 401', async () => {
    localStorage.setItem('cloud_agents_login', 'octocat');
    vi.mocked(api.getSession).mockRejectedValueOnce(new Error('401 not signed in'));
    expect(await bootstrapSession()).toBe(false);
    expect(isSignedIn()).toBe(false);
  });

  it('keeps the login when the server cannot be reached', async () => {
    localStorage.setItem('cloud_agents_login', 'octocat');
    vi.mocked(api.getSession).mockRejectedValueOnce(new Error('network down'));
    expect(await bootstrapSession()).toBe(false);
    expect(isSignedIn()).toBe(true);
  });
});
