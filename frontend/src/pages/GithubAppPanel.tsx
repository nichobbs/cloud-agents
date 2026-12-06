import { useCallback, useEffect, useState } from 'react';

import { githubAppApi, type GithubAppScope, type GithubAppStatus } from '../lib/orgs';

/**
 * Settings for the GitHub App a tenant brings (docs/tenant-github-apps.md): an organisation's
 * (owner/admin) or the signed-in user's own. The private key is write-only: it is sent once,
 * cleared from the form at once, and never shown again.
 */
export function GithubAppPanel({ scope, onError }: { scope: GithubAppScope; onError: (m: string) => void }) {
  const [status, setStatus] = useState<GithubAppStatus | null>(null);
  const [appId, setAppId] = useState('');
  const [privateKey, setPrivateKey] = useState('');
  const [requireTokens, setRequireTokens] = useState(false);
  const [strictIsolation, setStrictIsolation] = useState(false);
  const [busy, setBusy] = useState(false);
  const [note, setNote] = useState('');

  const orgId = scope.kind === 'org' ? scope.orgId : '';
  const load = useCallback(async () => {
    try {
      const s = await githubAppApi.get(orgId ? { kind: 'org', orgId } : { kind: 'personal' });
      setStatus(s);
      if (s.configured) {
        setAppId(s.appId);
        setRequireTokens(s.requireTokens);
        setStrictIsolation(s.strictIsolation);
      }
    } catch (err) {
      onError(err instanceof Error ? err.message : 'Failed to load the GitHub App');
    }
  }, [orgId, onError]);

  useEffect(() => {
    void load();
  }, [load]);

  const save = async () => {
    if (!appId.trim() || !privateKey.trim() || busy) return;
    setBusy(true);
    setNote('');
    try {
      const saved = await githubAppApi.set(scope, { appId: appId.trim(), privateKey, requireTokens, strictIsolation });
      setPrivateKey('');
      setStatus(saved);
      if (saved.configured) {
        setNote(
          saved.verified
            ? 'Saved. GitHub confirmed the App id and key.'
            : `Saved, but GitHub could not confirm it${saved.verifyNote ? ` (${saved.verifyNote})` : ''}. Runs will check it when they mint.`,
        );
      }
    } catch (err) {
      onError(err instanceof Error ? err.message : 'Failed to save the GitHub App');
    } finally {
      setBusy(false);
    }
  };

  const remove = async () => {
    if (busy) return;
    setBusy(true);
    setNote('');
    try {
      await githubAppApi.clear(scope);
      setStatus({ configured: false });
      setAppId('');
      setPrivateKey('');
      setRequireTokens(false);
      setStrictIsolation(false);
      setNote('Removed. Runs use the platform App or the vault token.');
    } catch (err) {
      onError(err instanceof Error ? err.message : 'Failed to remove the GitHub App');
    } finally {
      setBusy(false);
    }
  };

  const what = scope.kind === 'org' ? 'this organisation' : 'you';
  return (
    <>
      <h4 style={subheadStyle}>GitHub App</h4>
      <div style={formStyle} aria-label="GitHub App settings">
        <div style={{ ...metaStyle, flexBasis: '100%' }}>
          {status?.configured
            ? `Using your own App (id ${status.appId}). Its key is stored encrypted and is never shown again.`
            : `No App of its own: runs for ${what} use the platform App, then the vault token.`}
        </div>
        <input
          style={inputStyle}
          placeholder="App id or client id"
          aria-label="GitHub App id"
          value={appId}
          maxLength={40}
          onChange={e => setAppId(e.target.value)}
        />
        <textarea
          style={{ ...inputStyle, minHeight: '90px', fontFamily: 'monospace', flexBasis: '100%' }}
          placeholder="-----BEGIN RSA PRIVATE KEY----- (write-only)"
          aria-label="GitHub App private key"
          value={privateKey}
          autoComplete="off"
          spellCheck={false}
          onChange={e => setPrivateKey(e.target.value)}
        />
        <label style={checkStyle}>
          <input type="checkbox" checked={requireTokens} onChange={e => setRequireTokens(e.target.checked)} />
          Never fall back to a GitHub token from the vault
        </label>
        <label style={checkStyle}>
          <input type="checkbox" checked={strictIsolation} onChange={e => setStrictIsolation(e.target.checked)} />
          Never use the platform&apos;s App for these runs
        </label>
        <button
          style={{ ...primaryBtnStyle, opacity: appId.trim() && privateKey.trim() && !busy ? 1 : 0.5 }}
          disabled={!appId.trim() || !privateKey.trim() || busy}
          onClick={() => { void save(); }}
        >
          {status?.configured ? 'Replace App' : 'Save App'}
        </button>
        {status?.configured && (
          <button style={dangerBtnStyle} disabled={busy} onClick={() => { void remove(); }}>
            Remove App
          </button>
        )}
        {note && <div style={{ ...metaStyle, flexBasis: '100%' }} role="status">{note}</div>}
        <div style={{ ...metaStyle, flexBasis: '100%' }}>
          The key must be re-entered to change the flags: it is never read back.
        </div>
      </div>
    </>
  );
}

const subheadStyle: React.CSSProperties = { fontSize: '13px', color: '#8b949e', margin: '8px 0 0', textTransform: 'uppercase', letterSpacing: '0.04em' };
const formStyle: React.CSSProperties = { display: 'flex', gap: '8px', flexWrap: 'wrap', background: '#161b22', border: '1px solid #21262d', borderRadius: '8px', padding: '14px' };
const inputStyle: React.CSSProperties = { flex: 1, minWidth: '200px', padding: '8px 10px', background: '#0d1117', border: '1px solid #30363d', borderRadius: '6px', color: '#c9d1d9', fontSize: '13px', outline: 'none' };
const primaryBtnStyle: React.CSSProperties = { padding: '8px 16px', background: '#1f6feb', color: '#fff', border: 'none', borderRadius: '6px', fontSize: '13px', cursor: 'pointer' };
const dangerBtnStyle: React.CSSProperties = { padding: '8px 16px', background: 'transparent', color: '#f85149', border: '1px solid #f85149', borderRadius: '6px', fontSize: '13px', cursor: 'pointer' };
const metaStyle: React.CSSProperties = { fontSize: '11px', color: '#6e7681' };
const checkStyle: React.CSSProperties = { display: 'flex', gap: '6px', alignItems: 'center', fontSize: '13px', color: '#c9d1d9', flexBasis: '100%' };
