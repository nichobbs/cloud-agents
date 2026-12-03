import { afterEach, describe, it, expect, beforeEach, vi } from 'vitest';
import { renderHook, waitFor, act } from '@testing-library/react';

vi.mock('../lib/api', () => ({
  api: { getSpace: vi.fn(), listSpaceSessions: vi.fn(), getNeedsYou: vi.fn() },
}));

import { api } from '../lib/api';
import type { Space } from '../lib/spaces';
import { SPACE_POLL_ACTIVE_MS, SPACE_POLL_IDLE_MS, useSpace } from './useSpace';

const space: Space = {
  id: 'sp1', name: 'Checkout', ownerUserId: 'u1', sourceRef: 'gh:a/b#1',
  status: 'active', createdAt: '1', updatedAt: '1', role: 'owner',
};

function mockAll() {
  vi.mocked(api.getSpace).mockResolvedValue(space);
  vi.mocked(api.listSpaceSessions).mockResolvedValue([]);
  vi.mocked(api.getNeedsYou).mockResolvedValue([]);
}

describe('useSpace', () => {
  beforeEach(() => {
    vi.mocked(api.getSpace).mockReset();
    vi.mocked(api.listSpaceSessions).mockReset();
    vi.mocked(api.getNeedsYou).mockReset();
  });
  afterEach(() => {
    vi.useRealTimers();
    Object.defineProperty(document, 'visibilityState', { configurable: true, value: 'visible' });
  });

  it('loads the space, sessions and needs-you queue', async () => {
    mockAll();
    const { result } = renderHook(() => useSpace('sp1'));
    await waitFor(() => expect(result.current.loaded).toBe(true));
    expect(result.current.space?.name).toBe('Checkout');
    expect(result.current.error).toBe('');
  });

  it('useSpace stops polling while the tab is hidden and resumes when shown', async () => {
    vi.useFakeTimers();
    mockAll();
    renderHook(() => useSpace('sp1'));
    await vi.advanceTimersByTimeAsync(0);
    const afterMount = vi.mocked(api.getSpace).mock.calls.length;
    Object.defineProperty(document, 'visibilityState', { configurable: true, value: 'hidden' });
    await vi.advanceTimersByTimeAsync(SPACE_POLL_IDLE_MS * 3);
    expect(vi.mocked(api.getSpace).mock.calls.length).toBe(afterMount);
    Object.defineProperty(document, 'visibilityState', { configurable: true, value: 'visible' });
    await act(async () => {
      document.dispatchEvent(new Event('visibilitychange'));
      await vi.advanceTimersByTimeAsync(0);
    });
    expect(vi.mocked(api.getSpace).mock.calls.length).toBe(afterMount + 1);
    await vi.advanceTimersByTimeAsync(SPACE_POLL_IDLE_MS);
    expect(vi.mocked(api.getSpace).mock.calls.length).toBeGreaterThan(afterMount + 1);
  });

  it('polls faster while a session is running', async () => {
    vi.useFakeTimers();
    mockAll();
    vi.mocked(api.listSpaceSessions).mockResolvedValue([
      { sessionId: 's1', area: 'api', status: 'running', harness: 'claude', lastActivity: '1' },
    ]);
    renderHook(() => useSpace('sp1'));
    await vi.advanceTimersByTimeAsync(0);
    const afterMount = vi.mocked(api.getSpace).mock.calls.length;
    await vi.advanceTimersByTimeAsync(SPACE_POLL_ACTIVE_MS);
    expect(vi.mocked(api.getSpace).mock.calls.length).toBe(afterMount + 1);
  });

  it('does not poll at 5s while idle (15s cadence)', async () => {
    vi.useFakeTimers();
    mockAll();
    renderHook(() => useSpace('sp1'));
    await vi.advanceTimersByTimeAsync(0);
    const afterMount = vi.mocked(api.getSpace).mock.calls.length;
    await vi.advanceTimersByTimeAsync(SPACE_POLL_ACTIVE_MS);
    expect(vi.mocked(api.getSpace).mock.calls.length).toBe(afterMount);
    await vi.advanceTimersByTimeAsync(SPACE_POLL_IDLE_MS - SPACE_POLL_ACTIVE_MS);
    expect(vi.mocked(api.getSpace).mock.calls.length).toBe(afterMount + 1);
  });

  it('useSpace.refresh polls immediately even when a poll is in flight', async () => {
    let release: (s: Space) => void = () => {};
    vi.mocked(api.listSpaceSessions).mockResolvedValue([]);
    vi.mocked(api.getNeedsYou).mockResolvedValue([]);
    vi.mocked(api.getSpace)
      .mockImplementationOnce(() => new Promise(r => (release = r)))
      .mockResolvedValue({ ...space, name: 'Renamed' });
    const { result } = renderHook(() => useSpace('sp1'));
    await waitFor(() => expect(api.getSpace).toHaveBeenCalledTimes(1));
    act(() => void result.current.refresh());
    expect(api.getSpace).toHaveBeenCalledTimes(1);
    await act(async () => release(space));
    await waitFor(() => expect(api.getSpace).toHaveBeenCalledTimes(2));
    await waitFor(() => expect(result.current.space?.name).toBe('Renamed'));
  });
});
