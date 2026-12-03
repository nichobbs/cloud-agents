import { useEffect, useState } from 'react';
import type { ReactNode } from 'react';
import { Navigate, useLocation } from 'react-router-dom';
import { useAuthConfig } from '../context/AuthConfigContext';
import { AUTH_CHANGED_EVENT, bootstrapSession, isSignedIn } from '../lib/auth';

/// Wraps a route element: redirects to /login when GitHub sign-in is
/// configured on this deployment and the device isn't signed in.
///
/// When sign-in isn't configured at all (no CLOUD_AGENTS_GITHUB_CLIENT_ID/
/// _SECRET set), renders children unguarded instead rather than stranding
/// every user behind a login page with no way to actually sign in. The
/// backend still decides access there: it accepts only the static
/// CLOUD_AGENTS_API_TOKEN bearer, or runs open when the operator set
/// CLOUD_AGENTS_ALLOW_UNAUTHENTICATED=1 (auth.l), so pages show its 401s.
export function RequireAuth({ children }: { children: ReactNode }) {
  const location = useLocation();
  const { configured } = useAuthConfig();
  const [signedIn, setSignedIn] = useState(isSignedIn);

  // Sign-out can happen without a route change (the nav bar's button on the
  // current page), so react to the explicit event rather than only
  // re-checking on navigation.
  useEffect(() => {
    const refresh = () => setSignedIn(isSignedIn());
    window.addEventListener(AUTH_CHANGED_EVENT, refresh);
    return () => window.removeEventListener(AUTH_CHANGED_EVENT, refresh);
  }, []);

  // After a page load the CSRF token is gone from memory; learn it again (and check the
  // session is still live) before any child makes a request that needs it. A device that
  // is not signed in has nothing to learn.
  const [ready, setReady] = useState(() => !isSignedIn());
  useEffect(() => {
    if (ready) return;
    let cancelled = false;
    void bootstrapSession().finally(() => {
      if (!cancelled) {
        setSignedIn(isSignedIn());
        setReady(true);
      }
    });
    return () => {
      cancelled = true;
    };
  }, [ready]);

  // Signed in (a synchronous localStorage hint, unlike `configured`) and the session
  // checked: nothing to gate regardless of OAuth config.
  if (signedIn && !ready) return <div style={mutedStyle}>Loading…</div>;
  if (signedIn) return <>{children}</>;

  // Not signed in: still waiting to learn whether GitHub sign-in is even
  // offered — show the same loading placeholder every other data-fetching
  // page uses (Prompts, Profiles, Credentials) rather than redirecting
  // prematurely.
  if (configured === null) return <div style={mutedStyle}>Loading…</div>;

  if (!configured) return <>{children}</>;

  return <Navigate to="/login" state={{ from: location }} replace />;
}

const mutedStyle: React.CSSProperties = {
  fontSize: '13px',
  color: '#6e7681',
  textAlign: 'center',
  padding: '16px',
};
