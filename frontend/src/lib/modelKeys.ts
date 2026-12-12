import { apiFetch, authHeaders } from './api';
import { HARNESSES } from './harnesses';

const BASE = (import.meta.env['VITE_API_URL'] as string | undefined) ?? '';
const enc = encodeURIComponent;

/**
 * Organisation model keys and the hand-off tokens that may use them
 * (docs/org-model-credentials.md, docs/handoff-token.md).
 *
 * Nothing here ever keeps, logs or returns a key value, and no server-provided text reaches the
 * screen: a failed call becomes an `ApiProblem` carrying only the HTTP status and, for a few known
 * refusals, a machine-readable `code` checked against a fixed list. The words shown come from
 * `describeProblem` and `refusalMessage`, which are ours.
 */

/** The names an organisation may store. Mirrors `storableNames()` in src/org_model_credentials/core.l
 *  (a test reads that file and fails when the two lists drift). */
export const MODEL_KEY_NAMES = ['ANTHROPIC_API_KEY', 'GEMINI_API_KEY'] as const;
export type ModelKeyName = (typeof MODEL_KEY_NAMES)[number];

/** The harness whose runs use each stored name (`harnessForName` in the same file). */
const HARNESS_OF: Record<ModelKeyName, string> = { ANTHROPIC_API_KEY: 'claude', GEMINI_API_KEY: 'antigravity' };

export function harnessLabelFor(name: ModelKeyName): string {
  return HARNESSES[HARNESS_OF[name]]?.label ?? HARNESS_OF[name];
}

/** The longest value the server accepts, after trimming (`maxValueLength` in the same file). */
export const MAX_KEY_LENGTH = 4096;

/** A stored name as listed: the value is never part of it. Times are epoch-millis strings. */
export interface ModelKeyEntry {
  name: string;
  updatedAt: string;
  updatedBy: string;
}

export interface HandoffToken {
  id: string;
  label: string;
  createdBy: string;
  createdAt: string;
  lastUsedAt: string;
  revoked: boolean;
  expiresAt: string;
  expired: boolean;
  /** Fixed when the token was created; never changes. */
  useOrgModelCredentials: boolean;
}

/** A failed call. `status` is 0 when no answer arrived (offline, blocked, aborted). */
export class ApiProblem extends Error {
  readonly status: number;
  readonly code: string;
  constructor(status: number, code = '') {
    super(status === 0 ? 'network' : `http ${status}`);
    this.name = 'ApiProblem';
    this.status = status;
    this.code = code;
  }
}

/** The refusal codes of the hand-off model path (docs/rangefinder-handoff.md). */
const REFUSAL_MESSAGES: Record<string, string> = {
  no_model_credential:
    'No organisation key is stored for this run’s harness. Set one under Organisation model keys, then send again.',
  model_proxy_not_configured:
    'The model proxy is not set up on this deployment, so organisation keys cannot be used yet. Ask the operator.',
  model_harness_unsupported: 'This harness cannot use organisation model keys.',
  model_harness_gated:
    'Organisation keys are switched off for this harness on this deployment (Antigravity is off by default). Ask the operator.',
  throttled: 'A daily limit on runs that use organisation keys has been reached. Try again later.',
};

/** The codes a caller of a hand-off token can see, in the order the help lists them. */
export const REFUSAL_CODES = Object.keys(REFUSAL_MESSAGES);

/** Plain words for a known refusal code, or '' for anything else (an unknown code is never echoed). */
export function refusalMessage(code: string): string {
  return Object.prototype.hasOwnProperty.call(REFUSAL_MESSAGES, code) ? (REFUSAL_MESSAGES[code] ?? '') : '';
}

/** Read only a known `code` from an error body; any other text in it is discarded unread. */
async function problemOf(res: Response): Promise<ApiProblem> {
  let code = '';
  try {
    const parsed = JSON.parse(await res.text()) as { code?: unknown };
    if (typeof parsed.code === 'string' && refusalMessage(parsed.code)) code = parsed.code;
  } catch {
    /* not JSON, or unreadable: the status alone says enough */
  }
  return new ApiProblem(res.status, code);
}

type Action = 'load' | 'save' | 'revoke' | 'create';

/**
 * Words for a failed call. `subject` names what was being managed ("model keys" or "hand-off tokens").
 * Fixed text only: the server's own message is never shown.
 */
export function describeProblem(err: unknown, action: Action, subject: 'model keys' | 'hand-off tokens'): string {
  const status = err instanceof ApiProblem ? err.status : 0;
  if (err instanceof ApiProblem && err.code) {
    const known = refusalMessage(err.code);
    if (known) return known;
  }
  if (status === 0) {
    return action === 'save' || action === 'create'
      ? 'Could not reach the server. Check your connection, then look at the list to see whether it went through before you try again.'
      : 'Could not reach the server. Check your connection and try again.';
  }
  if (status === 401) return 'Your sign-in has ended. Sign in again.';
  if (status === 403) return `Only owners and admins of this organisation can manage its ${subject}. Your role may have changed.`;
  if (status === 404) {
    if (action === 'revoke') return 'That key or token is already gone. The list has been refreshed.';
    return `This organisation was not found, or you are no longer a member of it, so its ${subject} cannot be managed here.`;
  }
  if (status === 400) {
    return subject === 'model keys'
      ? `The server did not accept that key. Paste the whole key with no line breaks, no more than ${MAX_KEY_LENGTH} characters. Subscription logins are refused.`
      : 'The server did not accept that label or lifetime. Use a label of 1 to 100 characters and a lifetime of 1 to 90 days.';
  }
  if (status === 409) {
    return subject === 'model keys'
      ? 'This organisation already stores the most model keys allowed. Revoke one first.'
      : 'This organisation already has the most live hand-off tokens allowed. Revoke one first.';
  }
  if (status === 429) return 'Too many requests. Wait a minute, then try again.';
  if (status >= 500) return 'The server had a problem. Try again shortly.';
  return `Something went wrong (status ${status}).`;
}

function authed(body?: unknown): RequestInit['headers'] {
  return body !== undefined ? { 'Content-Type': 'application/json', ...authHeaders() } : authHeaders();
}

/** Never throws anything but `ApiProblem`. The request body (which may hold a key) is not retained. */
async function send(method: string, path: string, body?: unknown): Promise<Response> {
  let res: Response;
  try {
    res = await apiFetch(`${BASE}${path}`, {
      method,
      headers: authed(body),
      cache: 'no-store',
      ...(body !== undefined ? { body: JSON.stringify(body) } : {}),
    });
  } catch {
    throw new ApiProblem(0);
  }
  if (!res.ok) throw await problemOf(res);
  return res;
}

async function readJson(res: Response): Promise<Record<string, unknown>> {
  try {
    const v: unknown = await res.json();
    return v !== null && typeof v === 'object' ? (v as Record<string, unknown>) : {};
  } catch {
    return {};
  }
}

const text = (v: unknown): string => (typeof v === 'string' ? v : '');

export const modelKeysApi = {
  /** The stored names. Only name, updatedAt and updatedBy are read; anything else in the answer is dropped. */
  list: async (orgId: string): Promise<ModelKeyEntry[]> => {
    const body = await readJson(await send('GET', `/api/orgs/${enc(orgId)}/model-credentials`));
    const rows = Array.isArray(body['credentials']) ? (body['credentials'] as unknown[]) : [];
    const entries: ModelKeyEntry[] = [];
    for (const r of rows) {
      if (r === null || typeof r !== 'object') continue;
      const o = r as Record<string, unknown>;
      entries.push({ name: text(o['name']), updatedAt: text(o['updatedAt']), updatedBy: text(o['updatedBy']) });
    }
    return entries;
  },
  /** Store or replace. The answer is not read: the caller reloads the list. */
  put: async (orgId: string, name: ModelKeyName, value: string): Promise<void> => {
    await send('PUT', `/api/orgs/${enc(orgId)}/model-credentials/${enc(name)}`, { value });
  },
  revoke: async (orgId: string, name: ModelKeyName): Promise<void> => {
    await send('DELETE', `/api/orgs/${enc(orgId)}/model-credentials/${enc(name)}`);
  },
};

function tokenOf(v: unknown): HandoffToken {
  const o = v !== null && typeof v === 'object' ? (v as Record<string, unknown>) : {};
  return {
    id: text(o['id']),
    label: text(o['label']),
    createdBy: text(o['createdBy']),
    createdAt: text(o['createdAt']),
    lastUsedAt: text(o['lastUsedAt']),
    revoked: o['revoked'] === true,
    expiresAt: text(o['expiresAt']),
    expired: o['expired'] === true,
    // An older server leaves the field out: that means off.
    useOrgModelCredentials: o['useOrgModelCredentials'] === true,
  };
}

export interface CreateHandoffTokenInput {
  label: string;
  ttlDays: number;
  /** Default false. Fixed at creation. */
  useOrgModelCredentials: boolean;
}

export const handoffTokensApi = {
  list: async (orgId: string): Promise<HandoffToken[]> => {
    const body = await readJson(await send('GET', `/api/orgs/${enc(orgId)}/handoff-tokens`));
    return Array.isArray(body['tokens']) ? (body['tokens'] as unknown[]).map(tokenOf) : [];
  },
  /** `secret` is shown once and never again. */
  create: async (orgId: string, input: CreateHandoffTokenInput): Promise<{ token: HandoffToken; secret: string }> => {
    const body = await readJson(await send('POST', `/api/orgs/${enc(orgId)}/handoff-tokens`, input));
    return { token: tokenOf(body['token']), secret: text(body['secret']) };
  },
  revoke: async (orgId: string, tokenId: string): Promise<void> => {
    await send('DELETE', `/api/orgs/${enc(orgId)}/handoff-tokens/${enc(tokenId)}`);
  },
};
