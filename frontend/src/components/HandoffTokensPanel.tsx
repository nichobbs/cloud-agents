import { useCallback, useEffect, useState } from 'react';

import {
  REFUSAL_CODES,
  describeProblem,
  handoffTokensApi,
  refusalMessage,
  type HandoffToken,
} from '../lib/modelKeys';
import {
  badgeStyle,
  bodyTextStyle,
  boxStyle,
  checkStyle,
  dangerBtnStyle,
  errStyle,
  formatTime,
  ghostBtnStyle,
  inputStyle,
  metaStyle,
  noticeStyle,
  okStyle,
  primaryBtnStyle,
  rowStyle,
  subheadStyle,
} from './settingsStyles';

/**
 * Hand-off tokens (docs/handoff-token.md): the `rf_` credentials another product uses to start sessions in
 * this organisation. Owners and admins only (the caller decides). The one setting that matters for model
 * access is "Use the organisation's model keys": off by default and fixed when the token is created.
 */
export function HandoffTokensPanel({ orgId }: { orgId: string }) {
  const [tokens, setTokens] = useState<HandoffToken[] | null>(null);
  const [loadError, setLoadError] = useState('');
  const [error, setError] = useState('');
  const [status, setStatus] = useState('');
  const [label, setLabel] = useState('');
  const [ttlDays, setTtlDays] = useState('30');
  const [useKeys, setUseKeys] = useState(false);
  const [busy, setBusy] = useState(false);
  const [secret, setSecret] = useState('');
  const [copied, setCopied] = useState(false);

  const load = useCallback(async () => {
    setLoadError('');
    try {
      setTokens(await handoffTokensApi.list(orgId));
    } catch (err) {
      setLoadError(describeProblem(err, 'load', 'hand-off tokens'));
    }
  }, [orgId]);

  useEffect(() => {
    void load();
  }, [load]);

  const days = Number(ttlDays);
  const daysOk = Number.isInteger(days) && days >= 1 && days <= 90;
  const canCreate = label.trim().length > 0 && daysOk && !busy;

  const create = async () => {
    if (!canCreate) return;
    setBusy(true);
    setError('');
    setStatus('');
    try {
      const made = await handoffTokensApi.create(orgId, {
        label: label.trim(),
        ttlDays: days,
        useOrgModelCredentials: useKeys,
      });
      setSecret(made.secret);
      setCopied(false);
      setLabel('');
      setUseKeys(false);
      setStatus(
        made.token.useOrgModelCredentials
          ? 'Token created. Its runs may use the organisation’s model keys.'
          : 'Token created. Its runs do not use the organisation’s model keys.',
      );
      await load();
    } catch (err) {
      setError(describeProblem(err, 'create', 'hand-off tokens'));
    } finally {
      setBusy(false);
    }
  };

  const revoke = async (t: HandoffToken) => {
    if (busy) return;
    if (!confirm(`Revoke hand-off token "${t.label}"? Whatever uses it stops working${t.useOrgModelCredentials ? ', and a run already going loses its model access at its next request' : ''}.`)) return;
    setBusy(true);
    setError('');
    setStatus('');
    try {
      await handoffTokensApi.revoke(orgId, t.id);
      setStatus(`Revoked "${t.label}".`);
      await load();
    } catch (err) {
      setError(describeProblem(err, 'revoke', 'hand-off tokens'));
      await load();
    } finally {
      setBusy(false);
    }
  };

  const copy = async () => {
    try {
      await navigator.clipboard.writeText(secret);
      setCopied(true);
    } catch {
      /* clipboard unavailable: the token stays selectable */
    }
  };

  return (
    <section aria-labelledby={`handoff-${orgId}`} style={{ display: 'contents' }}>
      <h4 style={subheadStyle} id={`handoff-${orgId}`}>Hand-off tokens</h4>
      <div style={boxStyle}>
        <p style={bodyTextStyle}>
          A hand-off token lets another product start and read sessions in this organisation, and nothing else.
          Create one below; it is shown once.
        </p>

        <form
          style={{ display: 'flex', flexDirection: 'column', gap: '10px' }}
          onSubmit={e => {
            e.preventDefault();
            void create();
          }}
        >
          <div style={{ display: 'flex', gap: '8px', flexWrap: 'wrap' }}>
            <div style={{ flex: '2 1 200px', display: 'flex', flexDirection: 'column', gap: '4px' }}>
              <label htmlFor={`ho-label-${orgId}`} style={metaStyle}>Label</label>
              <input
                id={`ho-label-${orgId}`}
                style={inputStyle}
                value={label}
                maxLength={100}
                placeholder="For example, Rangefinder"
                onChange={e => setLabel(e.target.value)}
              />
            </div>
            <div style={{ flex: '1 1 110px', display: 'flex', flexDirection: 'column', gap: '4px' }}>
              <label htmlFor={`ho-days-${orgId}`} style={metaStyle}>Lifetime (days, 1 to 90)</label>
              <input
                id={`ho-days-${orgId}`}
                style={inputStyle}
                type="number"
                inputMode="numeric"
                min={1}
                max={90}
                value={ttlDays}
                aria-invalid={!daysOk}
                onChange={e => setTtlDays(e.target.value)}
              />
            </div>
          </div>

          <label style={checkStyle}>
            <input
              type="checkbox"
              checked={useKeys}
              aria-describedby={`ho-keys-hint-${orgId}`}
              onChange={e => setUseKeys(e.target.checked)}
            />
            <span>Use the organisation&apos;s model keys</span>
          </label>
          <span id={`ho-keys-hint-${orgId}`} style={metaStyle}>
            Off by default. When on, runs this token starts call their model through the proxy with the
            organisation&apos;s stored key (see Organisation model keys); the agent never holds the key. This is
            fixed when the token is created and cannot be changed later: to change it, create a new token and
            revoke this one.
          </span>

          <span>
            <button
              type="submit"
              style={{ ...primaryBtnStyle, opacity: canCreate ? 1 : 0.5 }}
              disabled={!canCreate}
            >
              {busy ? 'Working…' : 'Create token'}
            </button>
          </span>
        </form>

        {secret && (
          <div style={noticeStyle}>
            <div style={bodyTextStyle}>Copy this token now. It is not shown again.</div>
            <div style={{ display: 'flex', gap: '8px', flexWrap: 'wrap' }}>
              <input
                style={inputStyle}
                readOnly
                aria-label="New hand-off token"
                value={secret}
                onFocus={e => e.currentTarget.select()}
              />
              <button type="button" style={ghostBtnStyle} onClick={() => { void copy(); }}>{copied ? 'Copied' : 'Copy'}</button>
              <button type="button" style={ghostBtnStyle} onClick={() => setSecret('')}>Done</button>
            </div>
          </div>
        )}

        <div aria-live="polite" aria-atomic="true" style={status ? okStyle : undefined}>{status}</div>
        {error && <div style={errStyle} role="alert">{error}</div>}
        {loadError && (
          <div style={errStyle} role="alert">
            {loadError}{' '}
            <button style={ghostBtnStyle} onClick={() => { void load(); }}>Try again</button>
          </div>
        )}
        {!tokens && !loadError && <div style={metaStyle}>Loading&hellip;</div>}
        {tokens && tokens.length === 0 && <div style={metaStyle}>No hand-off tokens yet.</div>}
        {tokens && tokens.length > 0 && (
          <ul style={{ listStyle: 'none', margin: 0, padding: 0, display: 'flex', flexDirection: 'column', gap: '8px' }}>
            {tokens.map(t => (
              <li key={t.id} style={rowStyle}>
                <span style={{ display: 'flex', flexDirection: 'column', gap: '4px', minWidth: 0 }}>
                  <span style={{ color: '#c9d1d9', fontSize: '13px', overflowWrap: 'anywhere' }}>
                    {t.label}
                    {t.revoked ? ' (revoked)' : t.expired ? ' (expired)' : ''}
                  </span>
                  <span style={metaStyle}>
                    created {formatTime(t.createdAt)} · last used {t.lastUsedAt ? formatTime(t.lastUsedAt) : 'never'} ·{' '}
                    {t.expired ? 'expired' : 'expires'} {formatTime(t.expiresAt)}
                  </span>
                  <span>
                    <span style={badgeStyle}>
                      {t.useOrgModelCredentials ? 'Uses organisation model keys' : 'No organisation model keys'}
                    </span>
                  </span>
                </span>
                {!t.revoked && !t.expired && (
                  <button
                    style={dangerBtnStyle}
                    disabled={busy}
                    aria-label={`Revoke ${t.label}`}
                    onClick={() => { void revoke(t); }}
                  >
                    Revoke
                  </button>
                )}
              </li>
            ))}
          </ul>
        )}

        <details>
          <summary style={{ ...metaStyle, cursor: 'pointer' }}>If a run that uses organisation keys is refused</summary>
          <dl style={{ margin: '8px 0 0', display: 'flex', flexDirection: 'column', gap: '6px' }}>
            {REFUSAL_CODES.map(code => (
              <div key={code}>
                <dt style={{ ...metaStyle, fontFamily: 'monospace' }}>{code}</dt>
                <dd style={{ ...bodyTextStyle, margin: 0 }}>{refusalMessage(code)}</dd>
              </div>
            ))}
          </dl>
        </details>
      </div>
    </section>
  );
}
