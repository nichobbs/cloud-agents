import { useCallback, useEffect, useRef, useState } from 'react';

import {
  ApiProblem,
  MAX_KEY_LENGTH,
  MODEL_KEY_NAMES,
  describeProblem,
  harnessLabelFor,
  modelKeysApi,
  type ModelKeyEntry,
  type ModelKeyName,
} from '../lib/modelKeys';
import type { OrgRole } from '../lib/orgs';
import {
  badgeStyle,
  bodyTextStyle,
  boxStyle,
  dangerBtnStyle,
  errStyle,
  formatTime,
  ghostBtnStyle,
  inputStyle,
  metaStyle,
  okStyle,
  primaryBtnStyle,
  rowStyle,
  subheadStyle,
} from './settingsStyles';

/**
 * Organisation model keys (docs/org-model-credentials.md): the API keys an organisation stores so that runs
 * started by an opted-in hand-off token can reach their model through the proxy. Owners and admins only.
 *
 * A key is write-only. It lives in this component's `draft` state only while it is being typed, is cleared
 * the moment it is submitted, is never put in a URL, a log, a toast, a cache or browser storage, and is never
 * shown again: the server returns names, times and who, never a value.
 */
export function OrgModelKeysPanel({
  orgId,
  kind,
  role,
  loginOf,
}: {
  orgId: string;
  kind: 'personal' | 'native' | 'github_org';
  role: OrgRole;
  /** Maps a user id to a GitHub login for "updated by", when known. */
  loginOf?: (userId: string) => string;
}) {
  const heading = <h4 style={subheadStyle} id={`model-keys-${orgId}`}>Organisation model keys</h4>;

  if (kind === 'personal') {
    return (
      <section aria-labelledby={`model-keys-${orgId}`} style={{ display: 'contents' }}>
        {heading}
        <div style={boxStyle}>
          <p style={bodyTextStyle}>
            Model keys belong to an organisation, not to your personal organisation. Create or switch to an
            organisation and an owner or admin can store its keys there.
          </p>
        </div>
      </section>
    );
  }
  if (role !== 'owner' && role !== 'admin') {
    return (
      <section aria-labelledby={`model-keys-${orgId}`} style={{ display: 'contents' }}>
        {heading}
        <div style={boxStyle}>
          <p style={bodyTextStyle}>
            Only owners and admins can see or change this organisation&apos;s model keys. Ask one of them if a
            hand-off run needs a key.
          </p>
        </div>
      </section>
    );
  }
  return <ManagerView orgId={orgId} heading={heading} {...(loginOf ? { loginOf } : {})} />;
}

function ManagerView({ orgId, heading, loginOf }: { orgId: string; heading: React.ReactNode; loginOf?: (id: string) => string }) {
  const [entries, setEntries] = useState<ModelKeyEntry[] | null>(null);
  const [loadError, setLoadError] = useState('');
  const [error, setError] = useState('');
  const [status, setStatus] = useState('');
  const [editing, setEditing] = useState<ModelKeyName | null>(null);
  const [draft, setDraft] = useState('');
  const [busy, setBusy] = useState(false);
  const inputRef = useRef<HTMLInputElement>(null);

  const load = useCallback(async () => {
    setLoadError('');
    try {
      setEntries(await modelKeysApi.list(orgId));
    } catch (err) {
      setLoadError(describeProblem(err, 'load', 'model keys'));
    }
  }, [orgId]);

  useEffect(() => {
    void load();
  }, [load]);

  // Move focus into the field when an editor opens, and back to the row's button when it closes.
  useEffect(() => {
    if (editing) inputRef.current?.focus();
  }, [editing]);
  const refocus = (name: string) => {
    setTimeout(() => document.getElementById(`mk-btn-${name}`)?.focus(), 0);
  };

  const entryFor = (name: string) => entries?.find(e => e.name === name);

  const open = (name: ModelKeyName) => {
    setError('');
    setStatus('');
    setDraft('');
    setEditing(name);
  };
  const cancel = () => {
    const name = editing;
    setDraft('');
    setEditing(null);
    if (name) refocus(name);
  };

  const submit = async (name: ModelKeyName) => {
    if (busy) return;
    const value = draft;
    if (!value.trim()) return;
    // Cleared before the request goes out, so the key is in no state while the call is in flight.
    setDraft('');
    setBusy(true);
    setError('');
    setStatus('');
    try {
      await modelKeysApi.put(orgId, name, value);
      setEditing(null);
      setStatus(`Saved. The key for ${name} is stored encrypted on the server and will not be shown again.`);
      await load();
      refocus(name);
    } catch (err) {
      // The field stays empty: the key must be typed again, which keeps it out of any retry state.
      setError(`${describeProblem(err, 'save', 'model keys')} Enter the key again to retry.`);
    } finally {
      setBusy(false);
    }
  };

  const revoke = async (name: ModelKeyName) => {
    if (busy) return;
    if (
      !confirm(
        `Revoke the organisation's ${name}? Hand-off runs that use organisation keys for ${harnessLabelFor(name)} will be refused until a new key is set.`,
      )
    ) {
      return;
    }
    setBusy(true);
    setError('');
    setStatus('');
    try {
      await modelKeysApi.revoke(orgId, name);
      setStatus(`Revoked. ${name} is no longer stored.`);
      await load();
    } catch (err) {
      setError(describeProblem(err, 'revoke', 'model keys'));
      if (err instanceof ApiProblem && err.status === 404) await load();
    } finally {
      setBusy(false);
      refocus(name);
    }
  };

  const who = (id: string) => (id ? (loginOf?.(id) ?? id) : '');

  return (
    <section aria-labelledby={`model-keys-${orgId}`} style={{ display: 'contents' }}>
      {heading}
      <div style={boxStyle}>
        <p style={bodyTextStyle}>
          Store this organisation&apos;s API key for a model provider so that runs started by a hand-off token can
          use it. The key stays on the server: a proxy adds it to each model request, so the agent never holds it
          and cannot print or leak it. Subscription logins (a personal Claude login, for example) are refused,
          because they belong to one person. A run only uses these keys when its hand-off token was created with
          &ldquo;Use the organisation&apos;s model keys&rdquo; ticked; no other run can reach them.
        </p>
        {loadError && (
          <div style={errStyle} role="alert">
            {loadError}{' '}
            <button style={ghostBtnStyle} onClick={() => { void load(); }}>Try again</button>
          </div>
        )}
        {!entries && !loadError && <div style={metaStyle}>Loading&hellip;</div>}
        {entries && (
          <ul style={{ listStyle: 'none', margin: 0, padding: 0, display: 'flex', flexDirection: 'column', gap: '8px' }}>
            {MODEL_KEY_NAMES.map(name => {
              const entry = entryFor(name);
              const isEditing = editing === name;
              return (
                <li key={name} style={{ display: 'flex', flexDirection: 'column', gap: '8px' }}>
                  <div style={rowStyle}>
                    <span style={{ display: 'flex', flexDirection: 'column', gap: '2px', minWidth: 0 }}>
                      <span style={{ color: '#c9d1d9', fontSize: '13px', overflowWrap: 'anywhere' }}>
                        <code>{name}</code> <span style={metaStyle}>for {harnessLabelFor(name)}</span>
                      </span>
                      <span style={metaStyle}>
                        {entry
                          ? `Set. Updated ${formatTime(entry.updatedAt)}${entry.updatedBy ? ` by ${who(entry.updatedBy)}` : ''}.`
                          : 'Not set.'}
                      </span>
                    </span>
                    <span style={{ display: 'flex', gap: '8px', alignItems: 'center' }}>
                      <span style={badgeStyle}>{entry ? 'Set' : 'Not set'}</span>
                      {!isEditing && (
                        <button
                          id={`mk-btn-${name}`}
                          style={ghostBtnStyle}
                          disabled={busy}
                          aria-label={`${entry ? 'Replace' : 'Set'} ${name}`}
                          onClick={() => open(name)}
                        >
                          {entry ? 'Replace' : 'Set key'}
                        </button>
                      )}
                      {entry && !isEditing && (
                        <button
                          style={dangerBtnStyle}
                          disabled={busy}
                          aria-label={`Revoke ${name}`}
                          onClick={() => { void revoke(name); }}
                        >
                          Revoke
                        </button>
                      )}
                    </span>
                  </div>
                  {isEditing && (
                    <form
                      method="post"
                      style={{ display: 'flex', flexDirection: 'column', gap: '8px' }}
                      onSubmit={e => {
                        e.preventDefault();
                        void submit(name);
                      }}
                    >
                      <label htmlFor={`mk-input-${name}`} style={{ fontSize: '13px', color: '#c9d1d9' }}>
                        New value for {name}
                      </label>
                      <input
                        id={`mk-input-${name}`}
                        ref={inputRef}
                        style={inputStyle}
                        type="password"
                        autoComplete="off"
                        autoCapitalize="off"
                        autoCorrect="off"
                        spellCheck={false}
                        data-1p-ignore="true"
                        data-lpignore="true"
                        placeholder="Paste the key (write-only)"
                        aria-describedby={`mk-hint-${name}`}
                        value={draft}
                        onChange={e => setDraft(e.target.value)}
                      />
                      <span id={`mk-hint-${name}`} style={metaStyle}>
                        Up to {MAX_KEY_LENGTH} characters. It is sent once over your signed-in session and is never
                        shown again{entry ? '; saving replaces the stored key' : ''}.
                      </span>
                      <span style={{ display: 'flex', gap: '8px', flexWrap: 'wrap' }}>
                        <button
                          type="submit"
                          style={{ ...primaryBtnStyle, opacity: draft.trim() && !busy ? 1 : 0.5 }}
                          disabled={!draft.trim() || busy}
                        >
                          {busy ? 'Saving…' : entry ? 'Replace key' : 'Save key'}
                        </button>
                        <button type="button" style={ghostBtnStyle} disabled={busy} onClick={cancel}>
                          Cancel
                        </button>
                      </span>
                    </form>
                  )}
                </li>
              );
            })}
          </ul>
        )}
        <div aria-live="polite" aria-atomic="true" style={status ? okStyle : undefined}>{status}</div>
        {error && <div style={errStyle} role="alert">{error}</div>}
      </div>
    </section>
  );
}
