import { apiFetch, authHeaders } from './api';

const BASE = (import.meta.env['VITE_API_URL'] as string | undefined) ?? '';

export type OrgRole = 'owner' | 'admin' | 'member';

export interface Org {
  id: string;
  name: string;
  kind: 'personal' | 'native' | 'github_org';
  role: OrgRole;
  source: 'native' | 'github';
  suspended: boolean;
}

export interface OrgList {
  personal: string;
  orgs: Org[];
}

export interface OrgMember {
  userId: string;
  githubLogin: string;
  role: OrgRole;
  source: 'native' | 'github';
  suspended: boolean;
}

export interface OrgInvitation {
  id: string;
  githubLogin: string;
  role: OrgRole;
  createdAt: string;
  expiresAt: string;
}

export interface FreezeEntry {
  scope: 'global' | 'tenant' | 'user';
  tenantId: string;
  userId: string;
  reason: string;
  frozenBy: string;
  frozenAt: string;
  byOperator: boolean;
}

/** The kill switch as the active organisation sees it (docs/kill-switch.md). */
export interface FreezeStatus {
  frozen: boolean;
  /** Which freeze applies to the caller: global, tenant, user or ''. */
  effectiveScope: string;
  canManage: boolean;
  tenantId: string;
  globalActive: boolean;
  freezes: FreezeEntry[];
}

/** The GitHub App a tenant brought (docs/tenant-github-apps.md). The key is never returned. */
export type GithubAppStatus =
  | { configured: false }
  | {
      configured: true;
      appId: string;
      requireTokens: boolean;
      strictIsolation: boolean;
      updatedAt: string;
      /** Only on the answer to a save: whether GitHub confirmed the id and key. */
      verified?: boolean;
      verifyNote?: string;
    };

/** Where an App lives: an organisation (owner/admin) or the signed-in user's personal tenant. */
export type GithubAppScope = { kind: 'org'; orgId: string } | { kind: 'personal' };

export interface GithubAppInput {
  appId: string;
  privateKey: string;
  requireTokens: boolean;
  strictIsolation: boolean;
}

/** Shown for a GitHub membership the hourly sync suspended. */
export const SUSPENDED_REASON = 'GitHub membership suspended until you sign in again';

/** The server's `{"error": ...}` text, falling back to status + raw body. */
async function failure(res: Response): Promise<Error> {
  const text = await res.text();
  try {
    const parsed = JSON.parse(text) as { error?: unknown };
    if (typeof parsed.error === 'string' && parsed.error) return new Error(parsed.error);
  } catch {
    /* not JSON */
  }
  return new Error(`${res.status} ${text}`);
}

async function call<T>(method: string, path: string, body?: unknown): Promise<T> {
  const res = await apiFetch(`${BASE}${path}`, {
    method,
    headers: body !== undefined ? { 'Content-Type': 'application/json', ...authHeaders() } : authHeaders(),
    ...(body !== undefined ? { body: JSON.stringify(body) } : {}),
  });
  if (!res.ok) throw await failure(res);
  return (await res.json()) as T;
}

const enc = encodeURIComponent;

export const orgsApi = {
  list: () => call<OrgList>('GET', '/api/orgs'),
  create: async (name: string): Promise<Org> => (await call<{ org: Org }>('POST', '/api/orgs', { name })).org,
  connectGithub: async (githubOrg: string): Promise<Org> =>
    (await call<{ org: Org }>('POST', '/api/orgs/github', { githubOrg })).org,
  members: async (orgId: string): Promise<OrgMember[]> =>
    (await call<{ members: OrgMember[] }>('GET', `/api/orgs/${enc(orgId)}/members`)).members,
  setRole: (orgId: string, userId: string, role: OrgRole) =>
    call<{ ok: boolean }>('POST', `/api/orgs/${enc(orgId)}/members/${enc(userId)}`, { role }),
  removeMember: (orgId: string, userId: string) =>
    call<{ ok: boolean }>('DELETE', `/api/orgs/${enc(orgId)}/members/${enc(userId)}`),
  invitations: async (orgId: string): Promise<OrgInvitation[]> =>
    (await call<{ invitations: OrgInvitation[] }>('GET', `/api/orgs/${enc(orgId)}/invitations`)).invitations,
  invite: (orgId: string, githubLogin: string, role: OrgRole) =>
    call<{ invitation: OrgInvitation; token: string }>('POST', `/api/orgs/${enc(orgId)}/invitations`, {
      githubLogin,
      role,
    }),
  revokeInvitation: (orgId: string, invitationId: string) =>
    call<{ ok: boolean }>('DELETE', `/api/orgs/${enc(orgId)}/invitations/${enc(invitationId)}`),
  freezeStatus: () => call<FreezeStatus>('GET', '/api/admin/freeze'),
  /** Freeze the ACTIVE organisation and stop everything running in it. */
  freeze: (reason: string) =>
    call<{ frozen: boolean; sweep: { stopped: number; failed: number; noContainer: number; skipped: number } }>(
      'POST',
      '/api/admin/freeze',
      { scope: 'tenant', tenantId: '', userId: '', reason },
    ),
  unfreeze: () => call<{ unfrozen: boolean }>('POST', '/api/admin/unfreeze', { scope: 'tenant', tenantId: '', userId: '', reason: '' }),
  acceptInvitation: async (token: string): Promise<Org> =>
    (await call<{ org: Org }>('POST', '/api/invitations/accept', { token })).org,
};

function githubAppPath(scope: GithubAppScope): string {
  return scope.kind === 'org' ? `/api/orgs/${enc(scope.orgId)}/github-app` : '/api/me/github-app';
}

export const githubAppApi = {
  get: (scope: GithubAppScope) => call<GithubAppStatus>('GET', githubAppPath(scope)),
  set: (scope: GithubAppScope, input: GithubAppInput) => call<GithubAppStatus>('POST', githubAppPath(scope), input),
  clear: (scope: GithubAppScope) => call<{ ok: boolean }>('DELETE', githubAppPath(scope)),
};

export function inviteLink(token: string): string {
  return `${window.location.origin}/invite/${token}`;
}
