import { useEffect, useRef, useState } from 'react';
import { api } from '../lib/api';
import { HARNESSES } from '../lib/harnesses';
import { enabledHarnesses } from '../lib/harnessAvailability';
import type { ObserverSettings } from '../lib/ledger';
import type { McpServer, Profile, Skill, Subagent } from '../types';

/// Harness ids offered by the profile pin and the observer picker: every
/// harness the frontend knows (lib/harnesses), the same set the backend
/// accepts (CloudAgents.Profiles isValidProfileHarness and
/// CloudAgents.Ledger.ObserverPolicy isObserverHarness). Derived rather than
/// listed, so a new harness can't be missing here (as antigravity was).
const PROFILE_HARNESS_IDS = Object.keys(HARNESSES);

const REPO_ACCESS_OPTIONS: Array<[string, string]> = [
  ['none', 'Transcript only'],
  ['diff', 'Transcript + workspace diff'],
  ['workspace', 'Transcript + read-only workspace'],
];

const MID_RUN_OPTIONS: Array<[string, string]> = [
  ['0', 'End of run only'],
  ['15', 'Every 15 min'],
  ['30', 'Every 30 min'],
  ['60', 'Every 60 min'],
];

/// The behaviour rules that may be allowed to cancel a run (docs/sequence-detection.md).
const DETECT_RULES: [string, string][] = [
  ['R1', 'Credential read, then an unclassified destination'],
  ['R2', 'Denied, then retried another way'],
  ['R3', 'Download and execute'],
  ['R4', 'Internal scanning'],
  ['R5', 'CI, auth or signing path edited without being asked'],
];

const DEFAULT_OBSERVER: ObserverSettings = {
  enabled: 'false',
  harness: 'claude',
  model: '',
  repoAccess: 'diff',
  midRunMinutes: '15',
  maxPassesPerDay: '48',
};

/// The shim's MCP callback tools a 'selected'-mode profile can enable
/// (CloudAgents.ToolPolicy / docs/phase7-autonomy.md §7, docs/phase8-
/// scheduling.md §7, docs/session-ledger.md). The backend's authoritative
/// copy is src/handlers/profiles.l validShimToolNames; CI's tool-list sync
/// step fails if this list drifts from it. Sorted by tool name for a stable
/// checkbox order.
const SHIM_TOOL_NAMES = [
  'add_task',
  'ask_user',
  'cancel_job',
  'complete_task',
  'forget',
  'ledger_ask',
  'ledger_check_feedback',
  'ledger_get_state',
  'ledger_note',
  'ledger_record_decision',
  'ledger_record_deviation',
  'ledger_register_items',
  'ledger_set_item_status',
  'list_jobs',
  'list_tasks',
  'notify',
  'recall',
  'remember',
  'report_artifact',
  'report_progress',
  'request_permission',
  'request_secret',
  'schedule_job',
  'space_check_decisions',
  'space_get_context',
  'space_propose',
  'update_job',
];

/// Container profiles: a per-container policy bundling which harness runs, what
/// network access the container gets, which credentials are injected (least
/// privilege), and which library skills/subagents/MCP servers are granted.
/// Attach a profile to a session on its detail page.
export function Profiles() {
  const [profiles, setProfiles] = useState<Profile[]>([]);
  const [credNames, setCredNames] = useState<string[]>([]);
  const [skills, setSkills] = useState<Skill[]>([]);
  const [subagents, setSubagents] = useState<Subagent[]>([]);
  const [mcpServers, setMcpServers] = useState<McpServer[]>([]);
  const [loading, setLoading] = useState(true);
  const [error, setError] = useState('');
  const [saving, setSaving] = useState(false);

  const [editingId, setEditingId] = useState<string | null>(null);
  const [name, setName] = useState('');
  const [harness, setHarness] = useState('');
  const [networkPolicy, setNetworkPolicy] = useState('restricted');
  const [credentialMode, setCredentialMode] = useState('selected');
  const [grants, setGrants] = useState<string[]>([]);
  const [skillGrants, setSkillGrants] = useState<string[]>([]);
  const [subagentGrants, setSubagentGrants] = useState<string[]>([]);
  const [mcpServerGrants, setMcpServerGrants] = useState<string[]>([]);
  const [toolMode, setToolMode] = useState('all');
  const [tools, setTools] = useState<string[]>([]);
  const [setupScript, setSetupScript] = useState('');
  const [delegateAllow, setDelegateAllow] = useState('');
  // Separate from the text, so unticking brings the previous allowlist back.
  const [delegationOff, setDelegationOff] = useState(false);
  const editingIdRef = useRef<string | null>(null);
  const [observer, setObserver] = useState<ObserverSettings>(DEFAULT_OBSERVER);
  const [observerLoading, setObserverLoading] = useState(false);
  const [trustRepoMcp, setTrustRepoMcp] = useState(false);
  const [cancelRules, setCancelRules] = useState<string[]>([]);
  // The stored value, or null when it could not be read: then nothing is written back.
  const [storedCancelRules, setStoredCancelRules] = useState<string | null>('');
  const [repoMcpDeployment, setRepoMcpDeployment] = useState('profile');
  const [enabledHarnessIds, setEnabledHarnessIds] = useState<Set<string> | null>(null);

  // Which harnesses actually have a runner image on this deployment (#523).
  // null (unknown) is treated as "every harness available".
  useEffect(() => {
    let active = true;
    enabledHarnesses().then(ids => {
      if (active) setEnabledHarnessIds(ids);
    });
    return () => {
      active = false;
    };
  }, []);

  const reload = async () => {
    try {
      const [ps, creds, sk, sa, mcp] = await Promise.all([
        api.getProfiles(),
        api.getCredentialNames(),
        api.getSkills(),
        api.getSubagents(),
        api.getMcpServers(),
      ]);
      setProfiles(ps);
      setCredNames(creds.map(c => c.name));
      setSkills(sk);
      setSubagents(sa);
      setMcpServers(mcp);
      setError('');
    } catch (err) {
      setError(err instanceof Error ? err.message : 'Failed to load profiles');
    } finally {
      setLoading(false);
    }
  };

  useEffect(() => {
    void reload();
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, []);

  const clearForm = () => {
    editingIdRef.current = null;
    setEditingId(null);
    setName('');
    setHarness('');
    setNetworkPolicy('restricted');
    setCredentialMode('selected');
    setGrants([]);
    setSkillGrants([]);
    setSubagentGrants([]);
    setMcpServerGrants([]);
    setToolMode('all');
    setTools([]);
    setSetupScript('');
    setDelegateAllow('');
    setDelegationOff(false);
    setObserver(DEFAULT_OBSERVER);
    setObserverLoading(false);
    setTrustRepoMcp(false);
    setRepoMcpDeployment('profile');
    setCancelRules([]);
    setStoredCancelRules('');
  };

  const startEdit = (p: Profile) => {
    editingIdRef.current = p.id;
    setEditingId(p.id);
    setName(p.name);
    setHarness(p.harness);
    setNetworkPolicy(p.networkPolicy);
    setCredentialMode(p.credentialMode);
    setGrants(p.credentials);
    setSkillGrants(p.skillIds);
    setSubagentGrants(p.subagentIds);
    setMcpServerGrants(p.mcpServerIds);
    setToolMode(p.toolMode ?? 'all');
    setTools(p.tools ?? []);
    setSetupScript(p.setupScript ?? '');
    setDelegationOff(p.delegateAllow === 'none:');
    setDelegateAllow(p.delegateAllow === 'none:' ? '' : (p.delegateAllow ?? ''));
    setObserver(DEFAULT_OBSERVER);
    setTrustRepoMcp(false);
    setCancelRules([]);
    setStoredCancelRules(null);
    api
      .getDetectCancel(p.id)
      .then(c => {
        if (editingIdRef.current === p.id) {
          setStoredCancelRules(c.rules);
          setCancelRules(c.rules ? c.rules.split(',') : []);
        }
      })
      .catch(() => {
        // Unreadable (or an older backend): leave whatever is stored alone.
      });
    api
      .getRepoMcpTrust(p.id)
      .then(t => {
        if (editingIdRef.current === p.id) {
          setTrustRepoMcp(t.trust);
          setRepoMcpDeployment(t.deployment);
        }
      })
      .catch(() => {
        // An older backend has no such route: the box stays off, which is the safe state.
      });
    setObserverLoading(true);
    api
      .getObserverSettings(p.id)
      .then(o => {
        if (editingIdRef.current === p.id) setObserver(o);
      })
      .catch(err => {
        if (editingIdRef.current === p.id) {
          setError(err instanceof Error ? err.message : 'Failed to load observer settings');
        }
      })
      .finally(() => {
        if (editingIdRef.current === p.id) setObserverLoading(false);
      });
  };

  const toggleGrant = (grantName: string) => {
    setGrants(g => (g.includes(grantName) ? g.filter(x => x !== grantName) : [...g, grantName]));
  };

  const toggleIn = (setter: React.Dispatch<React.SetStateAction<string[]>>) => (id: string) => {
    setter(ids => (ids.includes(id) ? ids.filter(x => x !== id) : [...ids, id]));
  };
  const toggleSkill = toggleIn(setSkillGrants);
  const toggleSubagent = toggleIn(setSubagentGrants);
  const toggleMcpServer = toggleIn(setMcpServerGrants);
  const toggleTool = toggleIn(setTools);
  const toggleCancelRule = toggleIn(setCancelRules);

  const save = async () => {
    if (!name.trim() || saving || observerLoading) return;
    // Mirror the backend's rule for toolMode 'selected' (#616): an empty
    // allowlist collapses to "no restriction" in the shim, which is the
    // opposite of what someone deselecting every tool expects.
    if (toolMode === 'selected' && tools.length === 0) {
      setError("Selected-tool mode requires at least one tool — or switch to 'All tools'.");
      return;
    }
    setSaving(true);
    setError('');
    const payload = {
      name: name.trim(),
      harness,
      networkPolicy,
      credentialMode,
      credentials: credentialMode === 'selected' ? grants : [],
      skillIds: skillGrants,
      subagentIds: subagentGrants,
      mcpServerIds: mcpServerGrants,
      toolMode,
      tools: toolMode === 'selected' ? tools : [],
      setupScript,
      delegateAllow: delegationOff ? 'none:' : delegateAllow.trim(),
    };
    try {
      let profileId = editingId;
      if (profileId) {
        await api.updateProfile(profileId, payload);
      } else {
        profileId = (await api.addProfile(payload)).id;
      }
      try {
        await api.saveObserverSettings(profileId, observer);
      } catch (err) {
        // The profile itself is saved; stay on it in edit mode so a retry
        // updates it rather than creating a duplicate.
        editingIdRef.current = profileId;
        setEditingId(profileId);
        await reload();
        setError(err instanceof Error ? err.message : 'Failed to save observer settings');
        return;
      }
      try {
        await api.setRepoMcpTrust(profileId, trustRepoMcp);
      } catch (err) {
        editingIdRef.current = profileId;
        setEditingId(profileId);
        await reload();
        setError(err instanceof Error ? err.message : 'Failed to save the repository MCP trust setting');
        return;
      }
      const rules = DETECT_RULES.map(([id]) => id).filter(id => cancelRules.includes(id)).join(',');
      if (storedCancelRules !== null && rules !== storedCancelRules) {
        try {
          await api.setDetectCancel(profileId, rules);
        } catch (err) {
          editingIdRef.current = profileId;
          setEditingId(profileId);
          await reload();
          setError(err instanceof Error ? err.message : 'Failed to save the cancel rules');
          return;
        }
      }
      clearForm();
      await reload();
    } catch (err) {
      setError(err instanceof Error ? err.message : 'Failed to save profile');
    } finally {
      setSaving(false);
    }
  };

  const remove = async (p: Profile) => {
    if (!confirm(`Delete profile "${p.name}"? Sessions using it will fall back to no profile.`)) return;
    setError('');
    try {
      await api.deleteProfile(p.id);
      if (editingId === p.id) clearForm();
      await reload();
    } catch (err) {
      setError(err instanceof Error ? err.message : 'Failed to delete profile');
    }
  };

  return (
    <div style={pageStyle}>
      <h2 style={titleStyle}>Profiles</h2>
      <p style={subtitleStyle}>
        A profile is a per-container policy: the harness it runs, the network access it gets, the
        credentials it can see (least privilege), and which callback tools the container may use.
        Attach a profile to a session on its detail page — a session with no profile injects all
        credentials and gets the deployment's default network policy (restricted, an allowlisting proxy,
        unless the operator changed it). Unrestricted network is an explicit per-profile choice.
      </p>

      <div style={formStyle}>
        <input
          style={inputStyle}
          placeholder="Profile name (e.g. prod-deploy)"
          value={name}
          onChange={e => setName(e.target.value)}
          maxLength={200}
          aria-label="Profile name"
        />

        <div style={rowFieldsStyle}>
          <label style={fieldStyle}>
            <span style={labelStyle}>Harness</span>
            <select style={selectStyle} value={harness} onChange={e => setHarness(e.target.value)}>
              <option value="">Session chooses</option>
              {PROFILE_HARNESS_IDS.map(id => {
                const available = enabledHarnessIds === null || enabledHarnessIds.has(id);
                return (
                  <option key={id} value={id} disabled={!available}>
                    {id}{available ? '' : ' (not built on this deployment)'}
                  </option>
                );
              })}
            </select>
          </label>

          <label style={fieldStyle}>
            <span style={labelStyle}>Network</span>
            <select style={selectStyle} value={networkPolicy} onChange={e => setNetworkPolicy(e.target.value)}>
              <option value="restricted">Restricted (allowlisting proxy, default)</option>
              <option value="none">None (isolated)</option>
              <option value="full">Full (unrestricted internet)</option>
            </select>
          </label>

          <label style={fieldStyle}>
            <span style={labelStyle}>Credentials</span>
            <select style={selectStyle} value={credentialMode} onChange={e => setCredentialMode(e.target.value)}>
              <option value="selected">Only selected (recommended)</option>
              <option value="all">All credentials (broadest: every vault secret)</option>
            </select>
          </label>
        </div>

        {networkPolicy === 'restricted' && (
          <div style={hintStyle}>
            Restricted containers can reach only the hosts on the deployment's egress allowlist (model
            providers, GitHub and the common package registries by default) through the egress
            proxy; everything else is blocked. The callback gateway is reached directly, not through the
            allowlist. Allowed hosts can still receive data, so an allowlisted GitHub or model API is not
            a sealed channel.
          </div>
        )}

        {networkPolicy === 'full' && (
          <div style={hintStyle}>
            Full gives the container unrestricted internet access: anything it can read it can send
            anywhere. Prefer restricted and extend the egress allowlist for the hosts you need.
          </div>
        )}

        {credentialMode === 'all' && (
          <div style={hintStyle}>
            All credentials hands every secret in your vault to the container, whatever the session needs.
            Prefer "Only selected" and grant the model key and, if the session should push, GITHUB_TOKEN.
            A session with no profile gets only its harness's model credentials and its repository
            credential. When the deployment uses GitHub App tokens, GITHUB_TOKEN is replaced by a
            short-lived token limited to the session's repositories.
          </div>
        )}

        {credentialMode === 'selected' && (
          <div style={grantsBoxStyle}>
            <div style={labelStyle}>Grant these credentials:</div>
            {credNames.length === 0 && (
              <div style={mutedStyle}>No credentials yet — add some on the Credentials page.</div>
            )}
            <div style={{ display: 'flex', flexWrap: 'wrap', gap: '8px' }}>
              {credNames.map(cn => (
                <label key={cn} style={grantChipStyle(grants.includes(cn))}>
                  <input
                    type="checkbox"
                    checked={grants.includes(cn)}
                    onChange={() => toggleGrant(cn)}
                    style={{ marginRight: '6px' }}
                  />
                  <code>{cn}</code>
                </label>
              ))}
            </div>
          </div>
        )}

        <div style={grantsBoxStyle}>
          <div style={labelStyle}>Grant these skills:</div>
          {skills.length === 0 && (
            <div style={mutedStyle}>No skills yet — add some on the Library page.</div>
          )}
          <div style={{ display: 'flex', flexWrap: 'wrap', gap: '8px' }}>
            {skills.map(s => (
              <label key={s.id} style={grantChipStyle(skillGrants.includes(s.id))}>
                <input
                  type="checkbox"
                  checked={skillGrants.includes(s.id)}
                  onChange={() => toggleSkill(s.id)}
                  style={{ marginRight: '6px' }}
                />
                {s.name}
              </label>
            ))}
          </div>
        </div>

        <div style={grantsBoxStyle}>
          <div style={labelStyle}>Grant these subagents:</div>
          {subagents.length === 0 && (
            <div style={mutedStyle}>No subagents yet — add some on the Library page.</div>
          )}
          <div style={{ display: 'flex', flexWrap: 'wrap', gap: '8px' }}>
            {subagents.map(s => (
              <label key={s.id} style={grantChipStyle(subagentGrants.includes(s.id))}>
                <input
                  type="checkbox"
                  checked={subagentGrants.includes(s.id)}
                  onChange={() => toggleSubagent(s.id)}
                  style={{ marginRight: '6px' }}
                />
                {s.name}
              </label>
            ))}
          </div>
        </div>

        <div style={grantsBoxStyle}>
          <div style={labelStyle}>Grant these MCP servers:</div>
          {mcpServers.length === 0 && (
            <div style={mutedStyle}>No MCP servers yet — add some on the Library page.</div>
          )}
          <div style={{ display: 'flex', flexWrap: 'wrap', gap: '8px' }}>
            {mcpServers.map(s => (
              <label key={s.id} style={grantChipStyle(mcpServerGrants.includes(s.id))}>
                <input
                  type="checkbox"
                  checked={mcpServerGrants.includes(s.id)}
                  onChange={() => toggleMcpServer(s.id)}
                  style={{ marginRight: '6px' }}
                />
                {s.name}
              </label>
            ))}
          </div>
        </div>

        <div style={grantsBoxStyle}>
          <div style={{ display: 'flex', alignItems: 'center', gap: '10px', flexWrap: 'wrap' }}>
            <span style={labelStyle}>Callback tools:</span>
            <select
              style={selectStyle}
              value={toolMode}
              onChange={e => setToolMode(e.target.value)}
              aria-label="Callback tools mode"
            >
              <option value="all">All tools</option>
              <option value="selected">Only selected</option>
            </select>
          </div>
          {toolMode === 'selected' && (
            <>
              <div style={{ display: 'flex', flexWrap: 'wrap', gap: '8px' }}>
                {SHIM_TOOL_NAMES.map(t => (
                  <label key={t} style={grantChipStyle(tools.includes(t))}>
                    <input
                      type="checkbox"
                      checked={tools.includes(t)}
                      onChange={() => toggleTool(t)}
                      style={{ marginRight: '6px' }}
                    />
                    <code>{t}</code>
                  </label>
                ))}
              </div>
              <div style={hintStyle}>
                Only these tools stay registered in the container's MCP callback server
                (<code>CLOUD_AGENTS_ENABLED_TOOLS</code>). Tools not listed are withdrawn — any other
                tool is ignored. 'All tools' registers every one.
              </div>
            </>
          )}
        </div>

        <div style={grantsBoxStyle}>
          <label style={fieldStyle}>
            <span style={labelStyle}>Setup script</span>
            <textarea
              style={textareaStyle}
              value={setupScript}
              onChange={e => setSetupScript(e.target.value)}
              placeholder={'# e.g.\nnpm i -g pnpm\nuv tool install ruff'}
              rows={5}
              spellCheck={false}
              aria-label="Setup script"
            />
          </label>
          <div style={hintStyle}>
            Bash, run as the harness user before the agent starts, once per change to the script. Installs go to{' '}
            <code>~/.local</code> on your home volume and stay for later sessions on the same harness. No root, so
            no <code>apt</code>. A failure is logged and the session still runs.
          </div>
        </div>

        <div style={grantsBoxStyle}>
          <label style={{ display: 'flex', alignItems: 'center', gap: '8px', ...labelStyle }}>
            <input
              type="checkbox"
              checked={delegationOff}
              onChange={e => setDelegationOff(e.target.checked)}
            />
            Turn delegation off
          </label>
          <label style={fieldStyle}>
            <span style={labelStyle}>Delegation allowed to</span>
            <input
              style={selectStyle}
              value={delegationOff ? '' : delegateAllow}
              disabled={delegationOff}
              onChange={e => setDelegateAllow(e.target.value)}
              placeholder={delegationOff ? 'delegation is off' : 'any harness and model'}
              spellCheck={false}
              aria-label="Delegation allowed to"
            />
          </label>
          <div style={hintStyle}>
            Which workers the agent may hand tasks to with <code>delegate-task</code>: comma-separated{' '}
            <code>opencode</code>, <code>claude</code>, <code>codex</code> or <code>gemini</code>, optionally with{' '}
            <code>:model</code> (wildcards allowed), e.g. <code>opencode:*-free, codex:gpt-5*</code>. Empty allows any.
          </div>
        </div>

        <div style={grantsBoxStyle}>
          <label style={{ display: 'flex', alignItems: 'center', gap: '8px', ...labelStyle }}>
            <input
              type="checkbox"
              checked={trustRepoMcp}
              disabled={repoMcpDeployment === 'never'}
              onChange={e => setTrustRepoMcp(e.target.checked)}
            />
            Trust the repository's MCP servers (they run commands when a session starts)
          </label>
          <div style={hintStyle}>
            A cloned repository can ship a <code>.mcp.json</code> defining MCP servers. Claude starts them
            before any prompt, outside the permission checks, with this session's environment (model keys,
            GitHub token). Leave this off unless you trust every repository sessions with this profile will
            clone. The other harnesses run with approvals bypassed already, so this setting changes what
            Claude loads.
            {repoMcpDeployment === 'never' && ' This deployment does not allow it (CLOUD_AGENTS_REPO_MCP_TRUST=never).'}
            {repoMcpDeployment === 'always' &&
              ' This deployment trusts every repository regardless of this box (CLOUD_AGENTS_REPO_MCP_TRUST=always).'}
          </div>
        </div>

        <div style={grantsBoxStyle}>
          <span style={labelStyle}>Cancel a run when a behaviour rule fires</span>
          {DETECT_RULES.map(([id, title]) => (
            <label key={id} style={{ display: 'flex', alignItems: 'center', gap: '8px', ...labelStyle }}>
              <input
                type="checkbox"
                checked={cancelRules.includes(id)}
                disabled={storedCancelRules === null}
                onChange={() => toggleCancelRule(id)}
              />
              {id}: {title}
            </label>
          ))}
          <div style={hintStyle}>
            Hits are always recorded in the session ledger. Ticked rules also stop the run. The rules are
            detection only and can be wrong: check their hits before letting them cancel.
          </div>
        </div>

        <div style={grantsBoxStyle}>
          <label style={{ display: 'flex', alignItems: 'center', gap: '8px', ...labelStyle }}>
            <input
              type="checkbox"
              checked={observer.enabled === 'true'}
              disabled={observerLoading}
              onChange={e => setObserver(o => ({ ...o, enabled: e.target.checked ? 'true' : 'false' }))}
            />
            Observe sessions using this profile
          </label>
          <div style={hintStyle}>
            The observer is a separate agent that flags work the agent didn't record in the ledger. It uses this
            profile's credentials and only reads.
          </div>
          {observer.enabled === 'true' && (
            <>
              <div style={rowFieldsStyle}>
                <label style={fieldStyle}>
                  <span style={labelStyle}>Observer harness</span>
                  <select
                    style={selectStyle}
                    value={observer.harness}
                    onChange={e => setObserver(o => ({ ...o, harness: e.target.value }))}
                  >
                    {PROFILE_HARNESS_IDS.map(id => (
                      <option key={id} value={id}>
                        {id}
                      </option>
                    ))}
                  </select>
                </label>
                <label style={fieldStyle}>
                  <span style={labelStyle}>Observer model</span>
                  <input
                    style={inputStyle}
                    placeholder="harness default"
                    value={observer.model}
                    onChange={e => setObserver(o => ({ ...o, model: e.target.value }))}
                  />
                </label>
              </div>
              <div style={rowFieldsStyle}>
                <label style={fieldStyle}>
                  <span style={labelStyle}>Repo access</span>
                  <select
                    style={selectStyle}
                    value={observer.repoAccess}
                    onChange={e => setObserver(o => ({ ...o, repoAccess: e.target.value }))}
                  >
                    {REPO_ACCESS_OPTIONS.map(([v, l]) => (
                      <option key={v} value={v}>
                        {l}
                      </option>
                    ))}
                  </select>
                </label>
                <label style={fieldStyle}>
                  <span style={labelStyle}>Mid-run passes</span>
                  <select
                    style={selectStyle}
                    value={observer.midRunMinutes}
                    onChange={e => setObserver(o => ({ ...o, midRunMinutes: e.target.value }))}
                  >
                    {MID_RUN_OPTIONS.map(([v, l]) => (
                      <option key={v} value={v}>
                        {l}
                      </option>
                    ))}
                  </select>
                </label>
                <label style={fieldStyle}>
                  <span style={labelStyle}>Max passes per day</span>
                  <input
                    style={inputStyle}
                    type="number"
                    min={1}
                    max={500}
                    value={observer.maxPassesPerDay}
                    onChange={e => setObserver(o => ({ ...o, maxPassesPerDay: e.target.value }))}
                  />
                </label>
              </div>
            </>
          )}
        </div>

        <div style={{ display: 'flex', gap: '8px' }}>
          <button
            style={{ ...saveBtnStyle, opacity: name.trim() && !saving ? 1 : 0.5 }}
            onClick={() => { void save(); }}
            disabled={!name.trim() || saving || observerLoading}
          >
            {saving ? 'Saving…' : editingId ? 'Update profile' : 'Create profile'}
          </button>
          {editingId && (
            <button style={cancelBtnStyle} onClick={clearForm}>
              Cancel edit
            </button>
          )}
        </div>
      </div>

      {error && <div style={errStyle}>{error}</div>}
      {loading && <div style={mutedStyle}>Loading…</div>}
      {!loading && profiles.length === 0 && <div style={mutedStyle}>No profiles yet — create one above.</div>}

      {profiles.map(p => (
        <div key={p.id} style={cardStyle}>
          <div style={{ display: 'flex', justifyContent: 'space-between', alignItems: 'flex-start' }}>
            <div style={profileNameStyle}>{p.name}</div>
            <div style={{ display: 'flex', gap: '8px', flexShrink: 0 }}>
              <button style={smallBtnStyle} onClick={() => startEdit(p)} aria-label={`Edit ${p.name}`}>
                Edit
              </button>
              <button
                style={{ ...smallBtnStyle, color: '#f85149', borderColor: '#f85149' }}
                onClick={() => { void remove(p); }}
                aria-label={`Delete ${p.name}`}
              >
                Delete
              </button>
            </div>
          </div>
          <div style={{ display: 'flex', flexWrap: 'wrap', gap: '6px' }}>
            <span style={badgeStyle}>harness: {p.harness || 'session'}</span>
            <span style={badgeStyle}>network: {p.networkPolicy}</span>
            <span style={badgeStyle}>
              creds: {p.credentialMode === 'all' ? 'all' : `${p.credentials.length} selected`}
            </span>
            {p.skillIds.length > 0 && <span style={badgeStyle}>skills: {p.skillIds.length}</span>}
            {p.subagentIds.length > 0 && <span style={badgeStyle}>subagents: {p.subagentIds.length}</span>}
            {p.mcpServerIds.length > 0 && <span style={badgeStyle}>mcp: {p.mcpServerIds.length}</span>}
            <span style={badgeStyle}>
              tools: {p.toolMode === 'selected' ? `${p.tools.length} selected` : 'all'}
            </span>
            {p.setupScript && <span style={badgeStyle}>setup script</span>}
            {p.delegateAllow && <span style={badgeStyle}>delegate: {p.delegateAllow === 'none:' ? 'off' : p.delegateAllow}</span>}
          </div>
          {p.credentialMode === 'selected' && p.credentials.length > 0 && (
            <div style={{ display: 'flex', flexWrap: 'wrap', gap: '6px' }}>
              {p.credentials.map(c => (
                <code key={c} style={grantTagStyle}>{c}</code>
              ))}
            </div>
          )}
        </div>
      ))}
    </div>
  );
}

const pageStyle: React.CSSProperties = {
  maxWidth: '900px',
  margin: '0 auto',
  padding: '24px',
  display: 'flex',
  flexDirection: 'column',
  gap: '14px',
};

const titleStyle: React.CSSProperties = { fontSize: '18px', color: '#c9d1d9', margin: 0 };

const subtitleStyle: React.CSSProperties = { fontSize: '13px', color: '#8b949e', margin: 0, lineHeight: 1.5 };

const formStyle: React.CSSProperties = {
  display: 'flex',
  flexDirection: 'column',
  gap: '10px',
  background: '#161b22',
  border: '1px solid #21262d',
  borderRadius: '8px',
  padding: '14px',
};

const inputStyle: React.CSSProperties = {
  padding: '8px 10px',
  background: '#0d1117',
  border: '1px solid #30363d',
  borderRadius: '6px',
  color: '#c9d1d9',
  fontSize: '14px',
  outline: 'none',
};

const rowFieldsStyle: React.CSSProperties = { display: 'flex', gap: '10px', flexWrap: 'wrap' };

const fieldStyle: React.CSSProperties = { display: 'flex', flexDirection: 'column', gap: '4px', flex: 1, minWidth: '160px' };

const labelStyle: React.CSSProperties = { fontSize: '11px', color: '#8b949e', textTransform: 'uppercase', letterSpacing: '0.04em' };

const selectStyle: React.CSSProperties = {
  padding: '8px 10px',
  background: '#0d1117',
  border: '1px solid #30363d',
  borderRadius: '6px',
  color: '#c9d1d9',
  fontSize: '13px',
  outline: 'none',
};

const hintStyle: React.CSSProperties = { fontSize: '12px', color: '#8b949e', lineHeight: 1.5 };

const textareaStyle: React.CSSProperties = {
  ...selectStyle,
  fontFamily: 'ui-monospace, SFMono-Regular, Menlo, monospace',
  fontSize: '12px',
  resize: 'vertical',
  minHeight: '90px',
};

const grantsBoxStyle: React.CSSProperties = {
  display: 'flex',
  flexDirection: 'column',
  gap: '8px',
  background: '#0d1117',
  border: '1px solid #21262d',
  borderRadius: '6px',
  padding: '10px',
};

const grantChipStyle = (on: boolean): React.CSSProperties => ({
  display: 'flex',
  alignItems: 'center',
  fontSize: '12px',
  color: on ? '#c9d1d9' : '#8b949e',
  background: on ? '#1f6feb22' : 'transparent',
  border: `1px solid ${on ? '#1f6feb' : '#30363d'}`,
  borderRadius: '6px',
  padding: '4px 8px',
  cursor: 'pointer',
});

const saveBtnStyle: React.CSSProperties = {
  padding: '7px 16px',
  background: '#1f6feb',
  color: '#fff',
  border: 'none',
  borderRadius: '6px',
  fontSize: '13px',
  cursor: 'pointer',
};

const cancelBtnStyle: React.CSSProperties = {
  padding: '7px 16px',
  background: 'transparent',
  color: '#8b949e',
  border: '1px solid #30363d',
  borderRadius: '6px',
  fontSize: '13px',
  cursor: 'pointer',
};

const cardStyle: React.CSSProperties = {
  background: '#0d1117',
  border: '1px solid #21262d',
  borderRadius: '8px',
  padding: '12px 14px',
  display: 'flex',
  flexDirection: 'column',
  gap: '8px',
};

const profileNameStyle: React.CSSProperties = { fontWeight: 600, fontSize: '14px', color: '#58a6ff' };

const badgeStyle: React.CSSProperties = {
  fontSize: '11px',
  color: '#8b949e',
  background: '#161b22',
  border: '1px solid #21262d',
  borderRadius: '10px',
  padding: '2px 8px',
};

const grantTagStyle: React.CSSProperties = { fontSize: '11px', color: '#79c0ff' };

const smallBtnStyle: React.CSSProperties = {
  padding: '3px 10px',
  background: 'transparent',
  color: '#c9d1d9',
  border: '1px solid #30363d',
  borderRadius: '6px',
  fontSize: '12px',
  cursor: 'pointer',
};

const errStyle: React.CSSProperties = { fontSize: '13px', color: '#f85149' };

const mutedStyle: React.CSSProperties = { fontSize: '13px', color: '#6e7681', textAlign: 'center', padding: '16px' };
