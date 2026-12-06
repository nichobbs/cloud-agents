import { describe, it, expect, beforeEach, vi } from 'vitest';
import { render, screen, fireEvent, waitFor } from '@testing-library/react';

const api = vi.hoisted(() => ({ get: vi.fn(), set: vi.fn(), clear: vi.fn() }));
vi.mock('../lib/orgs', async importOriginal => ({
  ...(await importOriginal<typeof import('../lib/orgs')>()),
  githubAppApi: api,
}));

import { GithubAppPanel } from './GithubAppPanel';

const onError = vi.fn();
const orgScope = { kind: 'org', orgId: 'org-1' } as const;

beforeEach(() => {
  vi.clearAllMocks();
  api.get.mockResolvedValue({ configured: false });
});

function fill(appId: string, key: string) {
  fireEvent.change(screen.getByLabelText('GitHub App id'), { target: { value: appId } });
  fireEvent.change(screen.getByLabelText('GitHub App private key'), { target: { value: key } });
}

describe('GithubAppPanel', () => {
  it('says there is no App of its own and keeps Save disabled until both fields are filled', async () => {
    render(<GithubAppPanel scope={orgScope} onError={onError} />);
    expect(await screen.findByText(/No App of its own/)).toBeInTheDocument();
    const save = screen.getByRole('button', { name: 'Save App' });
    expect(save).toBeDisabled();
    fill('123456', '');
    expect(save).toBeDisabled();
    fill('123456', 'KEY');
    expect(save).toBeEnabled();
  });

  it('saves with both flags, clears the key field, and reports GitHub confirmation', async () => {
    api.set.mockResolvedValue({ configured: true, appId: '123456', requireTokens: true, strictIsolation: true, updatedAt: '1', verified: true });
    render(<GithubAppPanel scope={orgScope} onError={onError} />);
    await screen.findByText(/No App of its own/);
    fill(' 123456 ', 'PEMTEXT');
    fireEvent.click(screen.getByLabelText(/Never fall back/));
    fireEvent.click(screen.getByLabelText(/Never use the platform/));
    fireEvent.click(screen.getByRole('button', { name: 'Save App' }));
    await waitFor(() =>
      expect(api.set).toHaveBeenCalledWith(orgScope, { appId: '123456', privateKey: 'PEMTEXT', requireTokens: true, strictIsolation: true }),
    );
    expect(await screen.findByText(/GitHub confirmed/)).toBeInTheDocument();
    expect((screen.getByLabelText('GitHub App private key') as HTMLTextAreaElement).value).toBe('');
    expect(screen.getByRole('button', { name: 'Replace App' })).toBeInTheDocument();
  });

  it('says so when GitHub could not confirm the App', async () => {
    api.set.mockResolvedValue({ configured: true, appId: '1', requireTokens: false, strictIsolation: false, updatedAt: '1', verified: false, verifyNote: 'GitHub is down' });
    render(<GithubAppPanel scope={orgScope} onError={onError} />);
    await screen.findByText(/No App of its own/);
    fill('1', 'K');
    fireEvent.click(screen.getByRole('button', { name: 'Save App' }));
    expect(await screen.findByText(/could not confirm it \(GitHub is down\)/)).toBeInTheDocument();
  });

  it('shows the stored App and the key is never rendered; removing returns to none', async () => {
    api.get.mockResolvedValue({ configured: true, appId: '777', requireTokens: true, strictIsolation: false, updatedAt: '1' });
    api.clear.mockResolvedValue({ ok: true });
    render(<GithubAppPanel scope={{ kind: 'personal' }} onError={onError} />);
    expect(await screen.findByText(/Using your own App \(id 777\)/)).toBeInTheDocument();
    expect((screen.getByLabelText('GitHub App private key') as HTMLTextAreaElement).value).toBe('');
    fireEvent.click(screen.getByRole('button', { name: 'Remove App' }));
    await waitFor(() => expect(api.clear).toHaveBeenCalledWith({ kind: 'personal' }));
    expect(await screen.findByText(/Removed/)).toBeInTheDocument();
    expect(screen.queryByRole('button', { name: 'Remove App' })).not.toBeInTheDocument();
  });

  it('passes a server refusal to onError and keeps the key for another try', async () => {
    api.set.mockRejectedValue(new Error('the private key belongs to a different GitHub App than this id'));
    render(<GithubAppPanel scope={orgScope} onError={onError} />);
    await screen.findByText(/No App of its own/);
    fill('1', 'K');
    fireEvent.click(screen.getByRole('button', { name: 'Save App' }));
    await waitFor(() => expect(onError).toHaveBeenCalledWith('the private key belongs to a different GitHub App than this id'));
    expect((screen.getByLabelText('GitHub App private key') as HTMLTextAreaElement).value).toBe('K');
  });
});
