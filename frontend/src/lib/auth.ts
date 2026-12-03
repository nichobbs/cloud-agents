/// GitHub OAuth login state on this device (docs/browser-sessions.md).
///
/// The browser holds NO GitHub token and no bearer. Signing in leaves an HttpOnly
/// session cookie the page cannot read, which the browser sends on its own; the page
/// keeps only the login name (display, and the "I think I am signed in" hint) and the
/// session's CSRF token, which it sends as a header on every request so the server can
/// tell the app from a cross-site page. The CSRF token lives in memory and is learned
/// again from the server after a reload (`bootstrapSession`).

import { api } from './api';
import { clearConnection, getConnection } from './connections';
import { clearRepoCache } from './github';

const LEGACY_TOKEN_KEY = 'cloud_agents_token';
const LOGIN_KEY = 'cloud_agents_login';
const STATE_KEY = 'cloud_agents_oauth_state';
const RETURN_TO_KEY = 'cloud_agents_oauth_return_to';

/** Fired after completeLogin()/signOut() change sign-in state, so listeners
 *  that aren't themselves triggering the change (e.g. RequireAuth guarding
 *  a different render than the one showing the sign-out button) notice
 *  immediately rather than waiting for the next route change. */
export const AUTH_CHANGED_EVENT = 'cloud-agents-auth-changed';

function notifyAuthChanged(): void {
  window.dispatchEvent(new Event(AUTH_CHANGED_EVENT));
}

let csrfToken = '';

/** The session's CSRF token ('' until sign-in or `bootstrapSession`). Sent as
 *  `X-CloudAgents-CSRF` by lib/api.authHeaders. Not a credential on its own. */
export function getCsrfToken(): string {
  return csrfToken;
}

export function getLogin(): string {
  return localStorage.getItem(LOGIN_KEY) ?? '';
}

/** Whether this device believes it is signed in: a hint from the stored login. The
 *  server decides; a 401 clears the hint (lib/api.apiFetch). */
export function isSignedIn(): boolean {
  return getLogin().length > 0;
}

/** Delete what earlier versions of the app kept: the GitHub OAuth token used as the
 *  API bearer, and the copy of it in the GitHub connection. Safe to call any number
 *  of times; the GitHub connection is cleared only when it IS that token (a personal
 *  access token the user pasted themselves is theirs and stays). */
export function purgeLegacyToken(): void {
  try {
    const legacy = localStorage.getItem(LEGACY_TOKEN_KEY) ?? '';
    if (legacy && getConnection('github') === legacy) {
      clearConnection('github');
      clearRepoCache();
    }
    localStorage.removeItem(LEGACY_TOKEN_KEY);
  } catch {
    /* storage unavailable: nothing was kept */
  }
}

/** Random URL-safe state for the OAuth round trip (CSRF binding). */
export function newOAuthState(): string {
  const bytes = new Uint8Array(16);
  crypto.getRandomValues(bytes);
  return Array.from(bytes, b => b.toString(16).padStart(2, '0')).join('');
}

/** The GitHub authorize URL for this app. `repo` scope lets the token clone
 *  private repos and drive the PR/CI panels; `read:user` identifies the user;
 *  `read:org` lets the server sync GitHub organisation memberships. */
export function authorizeUrl(clientId: string, state: string): string {
  const params = new URLSearchParams({
    client_id: clientId,
    redirect_uri: `${window.location.origin}/auth/callback`,
    scope: 'repo read:user read:org',
    state,
  });
  return `https://github.com/login/oauth/authorize?${params.toString()}`;
}

/** Kick off the login round trip: remember the state, go to GitHub. */
export function beginLogin(clientId: string): void {
  const state = newOAuthState();
  sessionStorage.setItem(STATE_KEY, state);
  window.location.assign(authorizeUrl(clientId, state));
}

/** The state stored when login began ('' if none), cleared on read. */
export function takeStoredState(): string {
  const s = sessionStorage.getItem(STATE_KEY) ?? '';
  sessionStorage.removeItem(STATE_KEY);
  return s;
}

/** Remember the page RequireAuth redirected from, so AuthCallback can send
 *  the user back there instead of always landing on /repos. */
export function setReturnPath(path: string): void {
  sessionStorage.setItem(RETURN_TO_KEY, path);
}

/** The path stored before login began ('' if none — e.g. sign-in was
 *  triggered from the nav bar rather than a RequireAuth redirect), cleared
 *  on read. */
export function takeReturnPath(): string {
  const p = sessionStorage.getItem(RETURN_TO_KEY) ?? '';
  sessionStorage.removeItem(RETURN_TO_KEY);
  return p;
}

/** Persist a successful exchange: the display login and the session's CSRF token. The
 *  GitHub token never reaches the page, so there is no GitHub connection to set up:
 *  the repo, PR and CI panels go through the server (lib/github). */
export function completeLogin(login: string, csrf: string): void {
  purgeLegacyToken();
  localStorage.setItem(LOGIN_KEY, login);
  csrfToken = csrf;
  clearRepoCache();
  notifyAuthChanged();
}

function forgetLocally(): void {
  localStorage.removeItem(LOGIN_KEY);
  csrfToken = '';
  clearRepoCache();
  notifyAuthChanged();
}

/** Sign out: ask the server to end the session (clearing the cookie), and forget the
 *  login here either way. The server call fires FIRST so it still carries the CSRF
 *  token, but the local forget is synchronous and unconditional: a failed or slow
 *  round trip never blocks signing out on this device. */
export function signOut(): void {
  void api.logout().catch(() => {
    /* best-effort — the device forgets the login regardless */
  });
  forgetLocally();
}

/** The server ended the session (401): forget the login here without calling logout. */
export function sessionEnded(): void {
  forgetLocally();
}

/** After a page load: if this device believes it is signed in, ask the server who the
 *  cookie says it is, and learn the CSRF token. Returns whether the session is live. A
 *  401 clears the hint; a network failure leaves it (the next request decides). */
export async function bootstrapSession(): Promise<boolean> {
  purgeLegacyToken();
  if (!isSignedIn()) return false;
  try {
    const me = await api.getSession();
    csrfToken = me.csrfToken;
    if (me.login && me.login !== getLogin()) localStorage.setItem(LOGIN_KEY, me.login);
    return true;
  } catch (err) {
    if (err instanceof Error && /^401\b/.test(err.message)) forgetLocally();
    return false;
  }
}
