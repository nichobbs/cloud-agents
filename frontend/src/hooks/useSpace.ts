import { useCallback, useEffect, useRef, useState } from 'react';
import { api } from '../lib/api';
import type { NeedsYouItem, Space, SpaceSessionSummary } from '../lib/spaces';

/** Poll cadence while a session in the space is running and while idle. */
export const SPACE_POLL_ACTIVE_MS = 5000;
export const SPACE_POLL_IDLE_MS = 15000;

/** Live feature-space state by polling: the space, its sessions and the
 *  needs-you queue. Pauses while the tab is hidden and catches up the moment
 *  it is shown. `refresh()` polls now (a poll already in flight is followed
 *  by another, so a refresh after the user acted is never swallowed). */
export function useSpace(spaceId: string) {
  const [space, setSpace] = useState<Space | null>(null);
  const [sessions, setSessions] = useState<SpaceSessionSummary[]>([]);
  const [needsYou, setNeedsYou] = useState<NeedsYouItem[]>([]);
  const [loaded, setLoaded] = useState(false);
  const [error, setError] = useState('');
  const spaceRef = useRef(spaceId);
  const inFlight = useRef('');
  const again = useRef(false);

  const poll = useCallback(async () => {
    const forSpace = spaceId;
    if (inFlight.current === forSpace) {
      again.current = true;
      return;
    }
    inFlight.current = forSpace;
    again.current = false;
    try {
      const [sp, ss, ny] = await Promise.all([
        api.getSpace(forSpace),
        api.listSpaceSessions(forSpace),
        api.getNeedsYou(forSpace),
      ]);
      if (spaceRef.current !== forSpace) return;
      setSpace(sp);
      setSessions(ss);
      setNeedsYou(ny);
      setLoaded(true);
      setError('');
    } catch (e) {
      if (spaceRef.current !== forSpace) return;
      setError(e instanceof Error ? e.message : String(e));
    } finally {
      if (inFlight.current === forSpace) inFlight.current = '';
    }
    if (again.current && spaceRef.current === forSpace) {
      again.current = false;
      await poll();
    }
  }, [spaceId]);

  // A new space starts from a clean load.
  useEffect(() => {
    spaceRef.current = spaceId;
    setSpace(null);
    setSessions([]);
    setNeedsYou([]);
    setLoaded(false);
    setError('');
    void poll();
  }, [spaceId, poll]);

  const busy = sessions.some(s => s.status === 'running');
  useEffect(() => {
    const id = window.setInterval(
      () => {
        if (typeof document !== 'undefined' && document.visibilityState === 'hidden') return;
        void poll();
      },
      busy ? SPACE_POLL_ACTIVE_MS : SPACE_POLL_IDLE_MS,
    );
    return () => window.clearInterval(id);
  }, [poll, busy]);

  // Polls were skipped while hidden: catch up as soon as the tab is shown.
  useEffect(() => {
    if (typeof document === 'undefined') return;
    const onVisible = () => {
      if (document.visibilityState === 'visible') void poll();
    };
    document.addEventListener('visibilitychange', onVisible);
    return () => document.removeEventListener('visibilitychange', onVisible);
  }, [poll]);

  return { space, sessions, needsYou, loaded, error, refresh: poll };
}
