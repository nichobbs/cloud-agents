import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';
import { api, apiFetch, authHeaders } from './api';
import { completeLogin, getCsrfToken, isSignedIn, sessionEnded, takeReturnPath } from './auth';

beforeEach(() => {
  localStorage.clear();
  sessionStorage.clear();
  sessionEnded(); // the CSRF token is module state
});

afterEach(() => {
  vi.unstubAllGlobals();
});

describe('authHeaders', () => {
  it('carries only the CSRF token, never an Authorization bearer', () => {
    completeLogin('octocat', 'csrf-abc');
    const h = authHeaders() as Record<string, string>;
    expect(h['X-CloudAgents-CSRF']).toBe('csrf-abc');
    expect(h['Authorization']).toBeUndefined();
    expect(Object.keys(h)).toEqual(['X-CloudAgents-CSRF']);
  });

  it('is empty when there is no session', () => {
    expect(authHeaders()).toEqual({});
  });
});

describe('apiFetch 401 handling', () => {
  it('ends the sign-in and saves the return path when the session has ended', async () => {
    completeLogin('octocat', 'csrf-abc');
    const fetchMock = vi.fn().mockResolvedValueOnce(new Response('{"error":"your session has ended; sign in again"}', { status: 401 }));
    vi.stubGlobal('fetch', fetchMock);

    const res = await apiFetch('/api/sessions', { headers: authHeaders() });
    expect(res.status).toBe(401);
    // No token refresh and no retry: the server keeps and refreshes the GitHub token.
    expect(fetchMock).toHaveBeenCalledTimes(1);
    expect(isSignedIn()).toBe(false);
    expect(getCsrfToken()).toBe('');
    expect(takeReturnPath()).toBe(window.location.pathname + window.location.search);
  });

  it('does not sign out when a 401 only means the vaulted GitHub connection expired', async () => {
    completeLogin('octocat', 'csrf-abc');

    const fetchMock = vi.fn().mockResolvedValueOnce(
      new Response(JSON.stringify({ message: 'any wording', detail: ['github_reconnect_required'] }), { status: 401 }),
    );
    vi.stubGlobal('fetch', fetchMock);

    const res = await apiFetch('/api/sessions/s1/pr', { headers: authHeaders() });
    expect(res.status).toBe(401);
    expect(fetchMock).toHaveBeenCalledTimes(1);
    expect(isSignedIn()).toBe(true);
    expect(getCsrfToken()).toBe('csrf-abc');
  });

  it('leaves the sign-in alone when an /api/auth/ request answers 401', async () => {
    completeLogin('octocat', 'csrf-abc');
    vi.stubGlobal('fetch', vi.fn().mockResolvedValueOnce(new Response('not signed in', { status: 401 })));
    const res = await apiFetch('/api/auth/session', {});
    expect(res.status).toBe(401);
    expect(isSignedIn()).toBe(true);
  });

  it('summarises a gateway HTML error page instead of surfacing the markup', async () => {
    completeLogin('octocat', 'csrf-abc');
    vi.stubGlobal('fetch', vi.fn().mockResolvedValue(
      new Response('<!DOCTYPE html><html><body>A timeout occurred</body></html>', { status: 524 }),
    ));
    await expect(api.getLedger('s1', '')).rejects.toThrow(/^524 The server did not respond in time/);
  });
});
