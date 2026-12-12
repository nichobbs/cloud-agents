import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';
import {
  ApiProblem,
  MODEL_KEY_NAMES,
  REFUSAL_CODES,
  describeProblem,
  handoffTokensApi,
  modelKeysApi,
  refusalMessage,
} from './modelKeys';

// The backend's allowlist, read from its source so the two cannot drift apart silently.
const lyric = import.meta.glob('../../../src/org_model_credentials/core.l', {
  query: '?raw',
  import: 'default',
  eager: true,
}) as Record<string, string>;

function reply(status: number, body: unknown): Response {
  return new Response(typeof body === 'string' ? body : JSON.stringify(body), { status });
}

beforeEach(() => {
  localStorage.clear();
});
afterEach(() => {
  vi.unstubAllGlobals();
});

describe('storable names', () => {
  it('match the backend allowlist (src/org_model_credentials/core.l storableNames)', () => {
    const src = Object.values(lyric)[0] ?? '';
    const m = /pub func storableNames\(\): slice\[String\] \{\s*return \[([^\]]*)\]/.exec(src);
    expect(m).not.toBeNull();
    const backend = [...(m?.[1] ?? '').matchAll(/"([A-Z_]+)"/g)].map(x => x[1]);
    expect([...MODEL_KEY_NAMES]).toEqual(backend);
  });
});

describe('describeProblem', () => {
  const p = (status: number, code = '') => new ApiProblem(status, code);

  it('maps each status to fixed, useful text', () => {
    expect(describeProblem(p(403), 'save', 'model keys')).toMatch(/Only owners and admins/);
    expect(describeProblem(p(404), 'load', 'model keys')).toMatch(/not found, or you are no longer a member/);
    expect(describeProblem(p(404), 'revoke', 'model keys')).toMatch(/already gone/);
    expect(describeProblem(p(409), 'save', 'model keys')).toMatch(/most model keys allowed/);
    expect(describeProblem(p(409), 'create', 'hand-off tokens')).toMatch(/most live hand-off tokens/);
    expect(describeProblem(p(429), 'save', 'model keys')).toMatch(/Too many requests/);
    expect(describeProblem(p(400), 'save', 'model keys')).toMatch(/did not accept that key/);
    expect(describeProblem(p(500), 'load', 'model keys')).toMatch(/server had a problem/);
    expect(describeProblem(p(418), 'load', 'model keys')).toMatch(/status 418/);
  });

  it('says a lost connection is a connection problem, and that a save may or may not have gone through', () => {
    expect(describeProblem(new ApiProblem(0), 'load', 'model keys')).toMatch(/Could not reach the server/);
    expect(describeProblem(new ApiProblem(0), 'save', 'model keys')).toMatch(/whether it went through/);
    expect(describeProblem(new TypeError('Failed to fetch'), 'load', 'model keys')).toMatch(/Could not reach the server/);
  });

  it('gives friendly text for each refusal code, and none for an unknown one', () => {
    expect(REFUSAL_CODES).toEqual([
      'no_model_credential',
      'model_proxy_not_configured',
      'model_harness_unsupported',
      'model_harness_gated',
      'throttled',
    ]);
    for (const c of REFUSAL_CODES) {
      expect(refusalMessage(c).length).toBeGreaterThan(20);
      expect(describeProblem(p(409, c), 'load', 'model keys')).toBe(refusalMessage(c));
    }
    expect(refusalMessage('<script>x</script>')).toBe('');
    expect(refusalMessage('constructor')).toBe('');
  });
});

describe('API client', () => {
  it('never shows server-provided text, whatever the error body says', async () => {
    vi.stubGlobal('fetch', vi.fn(async () => reply(403, { error: '<img src=x onerror=alert(1)> sk-ant-LEAK', code: 'sk-ant-LEAK' })));
    const err = await modelKeysApi.put('org-1', 'ANTHROPIC_API_KEY', 'sk-ant-secret').catch((e: unknown) => e);
    expect(err).toBeInstanceOf(ApiProblem);
    expect((err as ApiProblem).status).toBe(403);
    expect((err as ApiProblem).code).toBe('');
    expect((err as ApiProblem).message).not.toMatch(/LEAK|secret|img/);
    expect(describeProblem(err, 'save', 'model keys')).not.toMatch(/LEAK|secret|img/);
  });

  it('keeps a known refusal code from the body and drops unknown text', async () => {
    vi.stubGlobal('fetch', vi.fn(async () => reply(409, { message: 'raw words', code: 'no_model_credential' })));
    const err = await handoffTokensApi.list('org-1').catch((e: unknown) => e);
    expect((err as ApiProblem).code).toBe('no_model_credential');
    expect((err as ApiProblem).message).not.toMatch(/raw words/);
  });

  it('turns a network failure into an ApiProblem with status 0', async () => {
    vi.stubGlobal('fetch', vi.fn(async () => { throw new TypeError('Failed to fetch https://x/?k=secret'); }));
    const err = await modelKeysApi.list('org-1').catch((e: unknown) => e);
    expect(err).toBeInstanceOf(ApiProblem);
    expect((err as ApiProblem).status).toBe(0);
    expect((err as ApiProblem).message).not.toMatch(/secret/);
  });

  it('lists only name, updatedAt and updatedBy, even if the server added a value', async () => {
    vi.stubGlobal('fetch', vi.fn(async () => reply(200, { credentials: [{ name: 'ANTHROPIC_API_KEY', updatedAt: '1700000000000', updatedBy: 'u1', value: 'sk-ant-LEAK' }] })));
    const rows = await modelKeysApi.list('org-1');
    expect(rows).toEqual([{ name: 'ANTHROPIC_API_KEY', updatedAt: '1700000000000', updatedBy: 'u1' }]);
    expect(JSON.stringify(rows)).not.toMatch(/LEAK/);
  });

  it('sends the key in the PUT body only: not in the URL, headers or storage', async () => {
    const fetchMock = vi.fn(async () => reply(200, { name: 'ANTHROPIC_API_KEY', updatedAt: '1', updatedBy: 'u' }));
    vi.stubGlobal('fetch', fetchMock);
    await modelKeysApi.put('org 1', 'ANTHROPIC_API_KEY', 'sk-ant-secret');
    const calls = fetchMock.mock.calls as unknown as [string, RequestInit][];
    const [url, init] = calls[0] ?? ['', {}];
    expect(url).toBe('/api/orgs/org%201/model-credentials/ANTHROPIC_API_KEY');
    expect(init.method).toBe('PUT');
    expect(init.body).toBe(JSON.stringify({ value: 'sk-ant-secret' }));
    expect(url).not.toMatch(/secret/);
    expect(JSON.stringify(init.headers)).not.toMatch(/secret/);
    expect(JSON.stringify({ ...localStorage })).not.toMatch(/secret/);
    expect(init.cache).toBe('no-store');
  });

  it('reads a token without the flag as off, and one with it as on', async () => {
    vi.stubGlobal('fetch', vi.fn(async () => reply(200, { tokens: [
      { id: 'a', label: 'old', revoked: false, expired: false },
      { id: 'b', label: 'new', revoked: false, expired: false, useOrgModelCredentials: true },
    ] })));
    const t = await handoffTokensApi.list('org-1');
    expect(t.map(x => x.useOrgModelCredentials)).toEqual([false, true]);
  });

  it('sends the opt-in as an explicit boolean when creating', async () => {
    const fetchMock = vi.fn(async () => reply(200, { token: { id: 'a', label: 'x' }, secret: 'rf_abc' }));
    vi.stubGlobal('fetch', fetchMock);
    const made = await handoffTokensApi.create('org-1', { label: 'x', ttlDays: 30, useOrgModelCredentials: false });
    expect(made.secret).toBe('rf_abc');
    const calls = fetchMock.mock.calls as unknown as [string, RequestInit][];
    expect(JSON.parse(String(calls[0]?.[1].body))).toEqual({ label: 'x', ttlDays: 30, useOrgModelCredentials: false });
  });
});
