import { describe, it, expect, beforeEach, afterEach, vi } from 'vitest';
import { render, screen, fireEvent, waitFor, within } from '@testing-library/react';

const api = vi.hoisted(() => ({ list: vi.fn(), put: vi.fn(), revoke: vi.fn() }));
vi.mock('../lib/modelKeys', async importOriginal => ({
  ...(await importOriginal<typeof import('../lib/modelKeys')>()),
  modelKeysApi: api,
}));

import { OrgModelKeysPanel } from './OrgModelKeysPanel';
import { ApiProblem } from '../lib/modelKeys';

const SECRET = 'sk-ant-api03-SUPERSECRET';

function panel(role: 'owner' | 'admin' | 'member' = 'owner', kind: 'native' | 'personal' | 'github_org' = 'native') {
  return render(<OrgModelKeysPanel orgId="org-1" kind={kind} role={role} />);
}

beforeEach(() => {
  vi.clearAllMocks();
  localStorage.clear();
  api.list.mockResolvedValue([]);
  api.put.mockResolvedValue(undefined);
  api.revoke.mockResolvedValue(undefined);
});
afterEach(() => {
  vi.restoreAllMocks();
});

describe('OrgModelKeysPanel role gating', () => {
  it.each(['owner', 'admin'] as const)('is available to an %s', async role => {
    panel(role);
    expect(await screen.findByText('ANTHROPIC_API_KEY')).toBeInTheDocument();
    expect(screen.getByText('GEMINI_API_KEY')).toBeInTheDocument();
    expect(api.list).toHaveBeenCalledWith('org-1');
  });

  it('shows a plain member a message and never calls the API', () => {
    panel('member');
    expect(screen.getByText(/Only owners and admins can see or change/)).toBeInTheDocument();
    expect(screen.queryByText('ANTHROPIC_API_KEY')).not.toBeInTheDocument();
    expect(api.list).not.toHaveBeenCalled();
  });

  it('explains that a personal organisation has no model keys and never calls the API', () => {
    panel('owner', 'personal');
    expect(screen.getByText(/belong to an organisation, not to your personal organisation/)).toBeInTheDocument();
    expect(api.list).not.toHaveBeenCalled();
  });
});

describe('OrgModelKeysPanel content', () => {
  it('explains the proxy, subscription logins and the opt-in', async () => {
    panel();
    await screen.findByText('ANTHROPIC_API_KEY');
    const text = document.body.textContent ?? '';
    expect(text).toMatch(/stays on the server/);
    expect(text).toMatch(/agent never holds it/);
    expect(text).toMatch(/Subscription logins/);
    expect(text).toMatch(/Use the organisation's model keys/);
  });

  it('shows set state with when and by whom, and not-set otherwise', async () => {
    api.list.mockResolvedValue([{ name: 'ANTHROPIC_API_KEY', updatedAt: '1700000000000', updatedBy: 'user-9' }]);
    panel();
    const row = (await screen.findByText('ANTHROPIC_API_KEY')).closest('li') as HTMLElement;
    expect(within(row).getByText(/^Set\. Updated .* by user-9\.$/)).toBeInTheDocument();
    expect(within(row).getByRole('button', { name: 'Replace ANTHROPIC_API_KEY' })).toBeInTheDocument();
    const other = screen.getByText('GEMINI_API_KEY').closest('li') as HTMLElement;
    expect(within(other).getByText('Not set.')).toBeInTheDocument();
    expect(within(other).getByRole('button', { name: 'Set GEMINI_API_KEY' })).toBeInTheDocument();
  });
});

describe('OrgModelKeysPanel write-only behaviour', () => {
  async function openEditor(name = 'ANTHROPIC_API_KEY') {
    panel();
    await screen.findByText(name);
    fireEvent.click(screen.getByRole('button', { name: `Set ${name}` }));
    return screen.getByLabelText(`New value for ${name}`) as HTMLInputElement;
  }

  it('uses a labelled, focused, empty password field with autocomplete off', async () => {
    const input = await openEditor();
    expect(input.type).toBe('password');
    expect(input.getAttribute('autocomplete')).toBe('off');
    expect(input.getAttribute('spellcheck')).toBe('false');
    expect(input.value).toBe('');
    expect(input).toHaveFocus();
    expect(input).not.toHaveAttribute('name');
  });

  it('keeps Save disabled until there is a value', async () => {
    const input = await openEditor();
    const save = screen.getByRole('button', { name: 'Save key' });
    expect(save).toBeDisabled();
    fireEvent.change(input, { target: { value: '   ' } });
    expect(save).toBeDisabled();
    fireEvent.change(input, { target: { value: SECRET } });
    expect(save).toBeEnabled();
  });

  it('sends the value once, clears the field at submit, and never renders it afterwards', async () => {
    let resolvePut: () => void = () => {};
    api.put.mockImplementation(() => new Promise<void>(r => { resolvePut = r; }));
    const input = await openEditor();
    fireEvent.change(input, { target: { value: SECRET } });
    fireEvent.click(screen.getByRole('button', { name: 'Save key' }));
    // In flight: the field is already empty and the key is nowhere in the DOM.
    await waitFor(() => expect(api.put).toHaveBeenCalledWith('org-1', 'ANTHROPIC_API_KEY', SECRET));
    expect(input.value).toBe('');
    expect(document.body.innerHTML).not.toContain('SUPERSECRET');

    api.list.mockResolvedValue([{ name: 'ANTHROPIC_API_KEY', updatedAt: '1700000000000', updatedBy: 'u1' }]);
    resolvePut();
    expect(await screen.findByText(/Saved\. The key for ANTHROPIC_API_KEY is stored encrypted/)).toBeInTheDocument();
    expect(screen.queryByLabelText('New value for ANTHROPIC_API_KEY')).not.toBeInTheDocument();
    expect(await screen.findByRole('button', { name: 'Replace ANTHROPIC_API_KEY' })).toBeInTheDocument();
    expect(document.body.innerHTML).not.toContain('SUPERSECRET');
    expect(JSON.stringify({ ...localStorage, ...sessionStorage })).not.toContain('SUPERSECRET');
    expect(window.location.href).not.toContain('SUPERSECRET');
  });

  it('announces success in a polite live region', async () => {
    const input = await openEditor();
    fireEvent.change(input, { target: { value: SECRET } });
    fireEvent.click(screen.getByRole('button', { name: 'Save key' }));
    const status = await screen.findByText(/^Saved\./);
    expect(status.closest('[aria-live]')).toHaveAttribute('aria-live', 'polite');
  });

  it('does not show a value even when the server wrongly lists one', async () => {
    api.list.mockResolvedValue([{ name: 'ANTHROPIC_API_KEY', updatedAt: '1', updatedBy: 'u', value: SECRET }]);
    panel();
    await screen.findByText('ANTHROPIC_API_KEY');
    expect(document.body.innerHTML).not.toContain('SUPERSECRET');
  });

  it('on a failure keeps the field empty, says why in fixed words, and leaves the key out of the message', async () => {
    api.put.mockRejectedValue(new ApiProblem(403, ''));
    const input = await openEditor();
    fireEvent.change(input, { target: { value: SECRET } });
    fireEvent.click(screen.getByRole('button', { name: 'Save key' }));
    const alert = await screen.findByRole('alert');
    expect(alert.textContent).toMatch(/Only owners and admins/);
    expect(alert.textContent).toMatch(/Enter the key again/);
    expect(document.body.innerHTML).not.toContain('SUPERSECRET');
    expect((screen.getByLabelText('New value for ANTHROPIC_API_KEY') as HTMLInputElement).value).toBe('');
  });

  it('cancel clears the draft and returns focus to the row button', async () => {
    const input = await openEditor();
    fireEvent.change(input, { target: { value: SECRET } });
    fireEvent.click(screen.getByRole('button', { name: 'Cancel' }));
    expect(screen.queryByLabelText('New value for ANTHROPIC_API_KEY')).not.toBeInTheDocument();
    await waitFor(() => expect(screen.getByRole('button', { name: 'Set ANTHROPIC_API_KEY' })).toHaveFocus());
    fireEvent.click(screen.getByRole('button', { name: 'Set ANTHROPIC_API_KEY' }));
    expect((screen.getByLabelText('New value for ANTHROPIC_API_KEY') as HTMLInputElement).value).toBe('');
  });
});

describe('OrgModelKeysPanel revoke', () => {
  beforeEach(() => {
    api.list.mockResolvedValue([{ name: 'GEMINI_API_KEY', updatedAt: '1700000000000', updatedBy: 'u1' }]);
  });

  it('asks for confirmation and does nothing when declined', async () => {
    const confirmSpy = vi.spyOn(window, 'confirm').mockReturnValue(false);
    panel();
    fireEvent.click(await screen.findByRole('button', { name: 'Revoke GEMINI_API_KEY' }));
    expect(confirmSpy).toHaveBeenCalledOnce();
    expect(String(confirmSpy.mock.calls[0]?.[0])).toMatch(/Revoke the organisation's GEMINI_API_KEY/);
    expect(api.revoke).not.toHaveBeenCalled();
  });

  it('revokes once confirmed, then reloads and announces it', async () => {
    vi.spyOn(window, 'confirm').mockReturnValue(true);
    panel();
    fireEvent.click(await screen.findByRole('button', { name: 'Revoke GEMINI_API_KEY' }));
    api.list.mockResolvedValue([]);
    await waitFor(() => expect(api.revoke).toHaveBeenCalledWith('org-1', 'GEMINI_API_KEY'));
    expect(await screen.findByText(/Revoked\. GEMINI_API_KEY is no longer stored/)).toBeInTheDocument();
    await waitFor(() => expect(screen.queryByRole('button', { name: 'Revoke GEMINI_API_KEY' })).not.toBeInTheDocument());
  });

  it('refreshes the list and says the key is already gone on a 404', async () => {
    vi.spyOn(window, 'confirm').mockReturnValue(true);
    api.revoke.mockRejectedValue(new ApiProblem(404));
    panel();
    fireEvent.click(await screen.findByRole('button', { name: 'Revoke GEMINI_API_KEY' }));
    expect((await screen.findByRole('alert')).textContent).toMatch(/already gone/);
    await waitFor(() => expect(api.list).toHaveBeenCalledTimes(2));
  });
});

describe('OrgModelKeysPanel error mapping', () => {
  it.each([
    [403, /Only owners and admins of this organisation/],
    [404, /not found, or you are no longer a member/],
    [429, /Too many requests/],
    [0, /Could not reach the server/],
    [500, /server had a problem/],
  ])('shows fixed text for a failed load with status %i, and a retry', async (status, text) => {
    api.list.mockRejectedValueOnce(new ApiProblem(status));
    panel();
    const alert = await screen.findByRole('alert');
    expect(alert.textContent).toMatch(text);
    api.list.mockResolvedValue([]);
    fireEvent.click(within(alert).getByRole('button', { name: 'Try again' }));
    expect(await screen.findByText('ANTHROPIC_API_KEY')).toBeInTheDocument();
  });

  it('explains a 409 on save as the ceiling on stored keys', async () => {
    api.put.mockRejectedValue(new ApiProblem(409));
    panel();
    fireEvent.click(await screen.findByRole('button', { name: 'Set ANTHROPIC_API_KEY' }));
    fireEvent.change(screen.getByLabelText('New value for ANTHROPIC_API_KEY'), { target: { value: SECRET } });
    fireEvent.click(screen.getByRole('button', { name: 'Save key' }));
    expect((await screen.findByRole('alert')).textContent).toMatch(/most model keys allowed/);
  });
});
