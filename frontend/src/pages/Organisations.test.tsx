import { describe, it, expect, beforeEach, vi } from 'vitest';
import { render, screen, fireEvent, waitFor } from '@testing-library/react';
import type { Org } from '../lib/orgs';

const reload = vi.fn(async () => undefined);
const setActiveOrg = vi.fn();
let orgs: Org[] = [];
let activeId = 'personal:gh-1';
vi.mock('../context/OrgContext', () => ({
  useOrgs: () => ({ orgs, personalId: 'personal:gh-1', activeOrgId: activeId, activeOrg: orgs[0], setActiveOrg, reload }),
}));

const api = vi.hoisted(() => ({
  create: vi.fn(),
  connectGithub: vi.fn(),
  members: vi.fn(),
  setRole: vi.fn(),
  removeMember: vi.fn(),
  invitations: vi.fn(),
  invite: vi.fn(),
  revokeInvitation: vi.fn(),
  freezeStatus: vi.fn(),
  freeze: vi.fn(),
  unfreeze: vi.fn(),
}));
const ghApp = vi.hoisted(() => ({ get: vi.fn(), set: vi.fn(), clear: vi.fn() }));
vi.mock('../lib/orgs', async importOriginal => ({
  ...(await importOriginal<typeof import('../lib/orgs')>()),
  orgsApi: api,
  githubAppApi: ghApp,
}));

const keys = vi.hoisted(() => ({ list: vi.fn(), put: vi.fn(), revoke: vi.fn() }));
const tokensApi = vi.hoisted(() => ({ list: vi.fn(), create: vi.fn(), revoke: vi.fn() }));
vi.mock('../lib/modelKeys', async importOriginal => ({
  ...(await importOriginal<typeof import('../lib/modelKeys')>()),
  modelKeysApi: keys,
  handoffTokensApi: tokensApi,
}));

import { Organisations } from './Organisations';

const personal: Org = { id: 'personal:gh-1', name: 'octocat', kind: 'personal', role: 'owner', source: 'native', suspended: false };
const team: Org = { id: 'org-1', name: 'Team', kind: 'native', role: 'owner', source: 'native', suspended: false };

beforeEach(() => {
  localStorage.clear();
  localStorage.setItem('cloud_agents_login', 'octocat');
  vi.clearAllMocks();
  orgs = [personal, team];
  activeId = 'personal:gh-1';
  api.members.mockResolvedValue([
    { userId: 'gh-1', githubLogin: 'octocat', role: 'owner', source: 'native', suspended: false },
    { userId: 'gh-2', githubLogin: 'hubot', role: 'member', source: 'native', suspended: false },
  ]);
  api.invitations.mockResolvedValue([]);
  ghApp.get.mockResolvedValue({ configured: false });
  keys.list.mockResolvedValue([]);
  tokensApi.list.mockResolvedValue([]);
  api.freezeStatus.mockResolvedValue({ frozen: false, effectiveScope: '', canManage: true, tenantId: 'org-1', globalActive: false, freezes: [] });
});

describe('Organisations page', () => {
  it('states the sync delay and that personal organisations have no members', () => {
    orgs = [personal];
    render(<Organisations />);
    expect(screen.getByText(/within an\s+hour/)).toBeInTheDocument();
    expect(screen.getByText(/no members to manage/)).toBeInTheDocument();
  });

  it('creates a native organisation and reloads the list', async () => {
    api.create.mockResolvedValue({ ...team, id: 'org-9', name: 'New Co' });
    render(<Organisations />);
    fireEvent.change(screen.getByLabelText('New organisation name'), { target: { value: ' New Co ' } });
    fireEvent.click(screen.getByRole('button', { name: 'Create organisation' }));
    await waitFor(() => expect(api.create).toHaveBeenCalledWith('New Co'));
    await waitFor(() => expect(reload).toHaveBeenCalled());
  });

  it('shows the server error when creation fails', async () => {
    api.create.mockRejectedValue(new Error('name too long'));
    render(<Organisations />);
    fireEvent.change(screen.getByLabelText('New organisation name'), { target: { value: 'x' } });
    fireEvent.click(screen.getByRole('button', { name: 'Create organisation' }));
    expect(await screen.findByRole('alert')).toHaveTextContent('name too long');
  });

  it('invites by login, shows the one-time link, and revokes a pending invitation', async () => {
    api.invite.mockResolvedValue({
      invitation: { id: 'inv-1', githubLogin: 'monalisa', role: 'admin', createdAt: '1', expiresAt: '2' },
      token: 'tok123',
    });
    render(<Organisations />);
    // the team org is the selected detail only after choosing it
    fireEvent.click(screen.getByRole('button', { name: /Team/ }));
    await screen.findByText('hubot');
    fireEvent.change(screen.getByLabelText('GitHub login to invite'), { target: { value: 'monalisa' } });
    fireEvent.change(screen.getByLabelText('Invitation role'), { target: { value: 'admin' } });
    api.invitations.mockResolvedValue([{ id: 'inv-1', githubLogin: 'monalisa', role: 'admin', createdAt: '1', expiresAt: '2' }]);
    fireEvent.click(screen.getByRole('button', { name: 'Invite' }));
    await waitFor(() => expect(api.invite).toHaveBeenCalledWith('org-1', 'monalisa', 'admin'));
    const link = await screen.findByLabelText('Invitation link');
    expect(link).toHaveValue(`${window.location.origin}/invite/tok123`);
    expect(screen.getByText(/shown only once/)).toBeInTheDocument();

    api.revokeInvitation.mockResolvedValue({ ok: true });
    fireEvent.click(await screen.findByRole('button', { name: 'Revoke invitation for monalisa' }));
    await waitFor(() => expect(api.revokeInvitation).toHaveBeenCalledWith('org-1', 'inv-1'));
  });

  it('lets an owner change a role and offers Leave only on the signed-in user', async () => {
    api.setRole.mockResolvedValue({ ok: true });
    render(<Organisations />);
    fireEvent.click(screen.getByRole('button', { name: /Team/ }));
    await screen.findByText('hubot');
    fireEvent.change(screen.getByLabelText('Role of hubot'), { target: { value: 'admin' } });
    await waitFor(() => expect(api.setRole).toHaveBeenCalledWith('org-1', 'gh-2', 'admin'));
    expect(screen.getAllByRole('button', { name: 'Leave' })).toHaveLength(1);
    expect(screen.getByRole('button', { name: 'Remove hubot' })).toBeInTheDocument();
  });

  it('connects a GitHub organisation', async () => {
    api.connectGithub.mockResolvedValue({ ...team, id: 'org-3', kind: 'github_org', source: 'github' });
    render(<Organisations />);
    fireEvent.change(screen.getByLabelText('GitHub organisation login'), { target: { value: 'acme' } });
    fireEvent.click(screen.getByRole('button', { name: 'Connect GitHub organisation' }));
    await waitFor(() => expect(api.connectGithub).toHaveBeenCalledWith('acme'));
  });

  describe('kill switch', () => {
    const status = (over: Record<string, unknown> = {}) => ({
      frozen: false,
      effectiveScope: '',
      canManage: true,
      tenantId: 'org-1',
      globalActive: false,
      freezes: [],
      ...over,
    });
    const openTeam = async () => {
      activeId = 'org-1';
      render(<Organisations />);
      fireEvent.click(screen.getByRole('button', { name: /Team/ }));
      await screen.findByText('hubot');
    };

    it('is not offered for an organisation that is not the active one', async () => {
      render(<Organisations />);
      fireEvent.click(screen.getByRole('button', { name: /Team/ }));
      await screen.findByText('hubot');
      expect(api.freezeStatus).not.toHaveBeenCalled();
      expect(screen.queryByRole('button', { name: 'Freeze organisation' })).not.toBeInTheDocument();
    });

    it('freezes the active organisation after a confirmation and reports what was stopped', async () => {
      const confirmSpy = vi.spyOn(window, 'confirm').mockReturnValue(true);
      api.freeze.mockResolvedValue({ frozen: true, sweep: { stopped: 2, failed: 1, noContainer: 0, skipped: 0 } });
      await openTeam();
      fireEvent.change(await screen.findByLabelText('Freeze reason'), { target: { value: ' leaked key ' } });
      api.freezeStatus.mockResolvedValue(status({ frozen: true, effectiveScope: 'tenant' }));
      fireEvent.click(screen.getByRole('button', { name: 'Freeze organisation' }));
      await waitFor(() => expect(api.freeze).toHaveBeenCalledWith('leaked key'));
      expect(confirmSpy).toHaveBeenCalled();
      expect(await screen.findByText(/Stopped 2 running agent/)).toHaveTextContent('1 could not be stopped');
      expect(await screen.findByRole('button', { name: 'Unfreeze organisation' })).toBeInTheDocument();
      expect(screen.getByText(/This organisation is frozen/)).toBeInTheDocument();
      confirmSpy.mockRestore();
    });

    it('does not freeze when the confirmation is declined', async () => {
      const confirmSpy = vi.spyOn(window, 'confirm').mockReturnValue(false);
      await openTeam();
      fireEvent.click(await screen.findByRole('button', { name: 'Freeze organisation' }));
      expect(api.freeze).not.toHaveBeenCalled();
      confirmSpy.mockRestore();
    });

    it('unfreezes, and disables that when the operator placed the freeze', async () => {
      api.freezeStatus.mockResolvedValue(
        status({
          frozen: true,
          effectiveScope: 'tenant',
          freezes: [{ scope: 'tenant', tenantId: 'org-1', userId: '', reason: '', frozenBy: 'operator', frozenAt: 't', byOperator: true }],
        }),
      );
      await openTeam();
      expect(await screen.findByRole('button', { name: 'Unfreeze organisation' })).toBeDisabled();
      expect(screen.getByText(/only the operator can lift it/)).toBeInTheDocument();
    });

    it('lifts an organisation freeze', async () => {
      api.freezeStatus.mockResolvedValue(status({ frozen: true, effectiveScope: 'tenant' }));
      api.unfreeze.mockResolvedValue({ unfrozen: true });
      await openTeam();
      api.freezeStatus.mockResolvedValue(status());
      fireEvent.click(await screen.findByRole('button', { name: 'Unfreeze organisation' }));
      await waitFor(() => expect(api.unfreeze).toHaveBeenCalled());
      expect(await screen.findByRole('button', { name: 'Freeze organisation' })).toBeInTheDocument();
    });

    it('shows a plain member the banner but no controls', async () => {
      api.freezeStatus.mockResolvedValue(status({ frozen: true, effectiveScope: 'global', canManage: false }));
      await openTeam();
      expect(await screen.findByRole('status')).toHaveTextContent('frozen by the operator');
      expect(screen.queryByRole('button', { name: 'Freeze organisation' })).not.toBeInTheDocument();
      expect(screen.queryByRole('button', { name: 'Unfreeze organisation' })).not.toBeInTheDocument();
    });
  });
});

describe('GitHub App panel placement', () => {
  it('shows the personal tenant panel on the personal organisation and the org panel to owners', async () => {
    render(<Organisations />);
    expect(await screen.findByLabelText('GitHub App settings')).toBeInTheDocument();
    expect(ghApp.get).toHaveBeenCalledWith({ kind: 'personal' });
    fireEvent.click(screen.getByRole('button', { name: /Team/ }));
    await waitFor(() => expect(ghApp.get).toHaveBeenCalledWith({ kind: 'org', orgId: 'org-1' }));
  });

  it('does not show the panel to a plain member', async () => {
    orgs = [personal, { ...team, role: 'member' }];
    render(<Organisations />);
    fireEvent.click(screen.getByRole('button', { name: /Team/ }));
    await waitFor(() => expect(api.members).toHaveBeenCalled());
    expect(ghApp.get).not.toHaveBeenCalledWith({ kind: 'org', orgId: 'org-1' });
  });
});

describe('Organisation model keys and hand-off tokens', () => {
  it('shows both to an owner of an organisation', async () => {
    activeId = 'org-1';
    render(<Organisations />);
    expect(await screen.findByRole('heading', { name: 'Organisation model keys' })).toBeInTheDocument();
    expect(await screen.findByText('ANTHROPIC_API_KEY')).toBeInTheDocument();
    expect(screen.getByRole('heading', { name: 'Hand-off tokens' })).toBeInTheDocument();
    expect(keys.list).toHaveBeenCalledWith('org-1');
  });

  it('shows a plain member only the explanation, with no key or token calls', async () => {
    orgs = [personal, { ...team, role: 'member' }];
    activeId = 'org-1';
    render(<Organisations />);
    expect(await screen.findByText(/Only owners and admins can see or change/)).toBeInTheDocument();
    expect(screen.queryByRole('heading', { name: 'Hand-off tokens' })).not.toBeInTheDocument();
    expect(keys.list).not.toHaveBeenCalled();
    expect(tokensApi.list).not.toHaveBeenCalled();
  });

  it('tells a personal organisation that keys belong to an organisation', async () => {
    orgs = [personal];
    render(<Organisations />);
    expect(await screen.findByText(/not to your personal organisation/)).toBeInTheDocument();
    expect(screen.queryByRole('heading', { name: 'Hand-off tokens' })).not.toBeInTheDocument();
    expect(keys.list).not.toHaveBeenCalled();
  });
});
