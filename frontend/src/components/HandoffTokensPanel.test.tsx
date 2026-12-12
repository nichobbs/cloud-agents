import { describe, it, expect, beforeEach, vi } from 'vitest';
import { render, screen, fireEvent, waitFor } from '@testing-library/react';

const api = vi.hoisted(() => ({ list: vi.fn(), create: vi.fn(), revoke: vi.fn() }));
vi.mock('../lib/modelKeys', async importOriginal => ({
  ...(await importOriginal<typeof import('../lib/modelKeys')>()),
  handoffTokensApi: api,
}));

import { HandoffTokensPanel } from './HandoffTokensPanel';
import { ApiProblem } from '../lib/modelKeys';

const token = (over: Record<string, unknown> = {}) => ({
  id: 't1', label: 'Rangefinder', createdBy: 'u1', createdAt: '1700000000000', lastUsedAt: '',
  revoked: false, expiresAt: '1800000000000', expired: false, useOrgModelCredentials: false, ...over,
});

beforeEach(() => {
  vi.clearAllMocks();
  api.list.mockResolvedValue([]);
  api.create.mockResolvedValue({ token: token(), secret: 'rf_SECRETTOKEN' });
  api.revoke.mockResolvedValue(undefined);
});

describe('HandoffTokensPanel', () => {
  it('has the organisation-keys opt-in unticked by default and explains that it is fixed at creation', async () => {
    render(<HandoffTokensPanel orgId="org-1" />);
    await screen.findByText('No hand-off tokens yet.');
    const box = screen.getByRole('checkbox', { name: "Use the organisation's model keys" });
    expect(box).not.toBeChecked();
    expect(box).toHaveAccessibleDescription(/fixed when the token is created and cannot be changed later/);
    expect(box).toHaveAccessibleDescription(/Off by default/);
  });

  it('creates with the opt-in false unless ticked, shows the secret once, and resets the tick', async () => {
    render(<HandoffTokensPanel orgId="org-1" />);
    await screen.findByText('No hand-off tokens yet.');
    fireEvent.change(screen.getByLabelText('Label'), { target: { value: ' Rangefinder ' } });
    fireEvent.click(screen.getByRole('button', { name: 'Create token' }));
    await waitFor(() =>
      expect(api.create).toHaveBeenCalledWith('org-1', { label: 'Rangefinder', ttlDays: 30, useOrgModelCredentials: false }),
    );
    expect(await screen.findByLabelText('New hand-off token')).toHaveValue('rf_SECRETTOKEN');
    expect(screen.getByText(/do not use the organisation.s model keys/)).toBeInTheDocument();
    fireEvent.click(screen.getByRole('button', { name: 'Done' }));
    expect(screen.queryByLabelText('New hand-off token')).not.toBeInTheDocument();
    expect(document.body.innerHTML).not.toContain('SECRETTOKEN');
  });

  it('sends true when the opt-in is ticked, then un-ticks it for the next token', async () => {
    api.create.mockResolvedValue({ token: token({ useOrgModelCredentials: true }), secret: 'rf_X' });
    render(<HandoffTokensPanel orgId="org-1" />);
    await screen.findByText('No hand-off tokens yet.');
    fireEvent.change(screen.getByLabelText('Label'), { target: { value: 'RF' } });
    fireEvent.click(screen.getByRole('checkbox', { name: "Use the organisation's model keys" }));
    fireEvent.click(screen.getByRole('button', { name: 'Create token' }));
    await waitFor(() => expect(api.create).toHaveBeenCalledWith('org-1', { label: 'RF', ttlDays: 30, useOrgModelCredentials: true }));
    expect(await screen.findByText(/Its runs may use the organisation.s model keys/)).toBeInTheDocument();
    expect(screen.getByRole('checkbox', { name: "Use the organisation's model keys" })).not.toBeChecked();
  });

  it('disables Create for an empty label or a lifetime outside 1 to 90', async () => {
    render(<HandoffTokensPanel orgId="org-1" />);
    await screen.findByText('No hand-off tokens yet.');
    const create = screen.getByRole('button', { name: 'Create token' });
    expect(create).toBeDisabled();
    fireEvent.change(screen.getByLabelText('Label'), { target: { value: 'x' } });
    expect(create).toBeEnabled();
    fireEvent.change(screen.getByLabelText(/Lifetime/), { target: { value: '91' } });
    expect(create).toBeDisabled();
    fireEvent.change(screen.getByLabelText(/Lifetime/), { target: { value: '0' } });
    expect(create).toBeDisabled();
  });

  it('shows the flag on each listed token and offers revoke only on live ones', async () => {
    api.list.mockResolvedValue([
      token({ id: 'a', label: 'With keys', useOrgModelCredentials: true }),
      token({ id: 'b', label: 'Without keys' }),
      token({ id: 'c', label: 'Old', revoked: true, useOrgModelCredentials: true }),
    ]);
    render(<HandoffTokensPanel orgId="org-1" />);
    expect(await screen.findAllByText('Uses organisation model keys')).toHaveLength(2);
    expect(screen.getAllByText('No organisation model keys')).toHaveLength(1);
    expect(screen.getByRole('button', { name: 'Revoke With keys' })).toBeInTheDocument();
    expect(screen.queryByRole('button', { name: 'Revoke Old' })).not.toBeInTheDocument();
    expect(screen.getByText(/Old \(revoked\)/)).toBeInTheDocument();
  });

  it('revokes after confirmation', async () => {
    api.list.mockResolvedValue([token({ useOrgModelCredentials: true })]);
    const confirmSpy = vi.spyOn(window, 'confirm').mockReturnValue(true);
    render(<HandoffTokensPanel orgId="org-1" />);
    fireEvent.click(await screen.findByRole('button', { name: 'Revoke Rangefinder' }));
    await waitFor(() => expect(api.revoke).toHaveBeenCalledWith('org-1', 't1'));
    expect(String(confirmSpy.mock.calls[0]?.[0])).toMatch(/loses its model access/);
    confirmSpy.mockRestore();
  });

  it('maps a 409 on create to fixed text', async () => {
    api.create.mockRejectedValue(new ApiProblem(409));
    render(<HandoffTokensPanel orgId="org-1" />);
    await screen.findByText('No hand-off tokens yet.');
    fireEvent.change(screen.getByLabelText('Label'), { target: { value: 'x' } });
    fireEvent.click(screen.getByRole('button', { name: 'Create token' }));
    expect((await screen.findByRole('alert')).textContent).toMatch(/most live hand-off tokens/);
  });

  it('lists friendly text for every refusal code', async () => {
    render(<HandoffTokensPanel orgId="org-1" />);
    await screen.findByText('No hand-off tokens yet.');
    for (const code of ['no_model_credential', 'model_proxy_not_configured', 'model_harness_unsupported', 'model_harness_gated', 'throttled']) {
      expect(screen.getByText(code)).toBeInTheDocument();
    }
    expect(screen.getByText(/No organisation key is stored for this run/)).toBeInTheDocument();
  });
});
