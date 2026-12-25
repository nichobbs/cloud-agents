/// <reference types="vite/client" />

import type { Attachment, AttachmentInput, Comment, Credential, Highlight, McpServer, Message, OpenPrResult, PendingCallbacksResponse, Profile, Prompt, RefreshHighlightsResult, Run, SearchMessagesResult, SessionGroup, Skill, Subagent, Todo, Webhook, WorkspaceDiff, WorkspaceFileContent, WorkspaceFileEntry } from '../types';
import { getStoredOrgId, storeOrgId } from './activeOrg';
import { getCsrfToken, isSignedIn, sessionEnded, setReturnPath } from './auth';
import type { EntryDetail, InboxEntry, LedgerFeedback, LedgerSnapshot, LedgerSyncReport, ObserverSettings, ObserverStatus, WorkItem } from './ledger';
import type { ContractHistory, NeedsYouItem, PlanHistory, Proposal, Space, SpaceSessionSummary } from './spaces';

const BASE = (import.meta.env['VITE_API_URL'] as string | undefined) ?? '';

/** One repository linked to a session (multi-repo sessions). `branch` is '' for
 *  the repo's default branch. */
export interface SessionRepo {
  id: string;
  repoUrl: string;
  branch: string;
}

/** One entry of GET /api/sessions. */
export interface ServerSession {
  sessionId: string;
  repoUrl: string;
  branch: string;
  harness?: string;
  model?: string;
  status?: string;
  createdAt?: string;
  lastMessageAt?: string;
  isArchived?: string;
  groupId?: string;
  lastViewedAt?: string;
  pendingCount?: string;
  parentSessionId?: string;
  forkedFromMessageId?: string;
  /** Ledger entries awaiting the owner's review (docs/session-ledger.md). */
  ledgerAttention?: string;
  attention?: string;
}

/** The one header every request carries. The session itself is an HttpOnly cookie the
 *  browser attaches (same origin); this is the per-session CSRF token the server
 *  requires on unsafe methods (docs/browser-sessions.md). There is no Authorization
 *  header: the page holds no bearer. */
export function authHeaders(): HeadersInit {
  const csrf = getCsrfToken();
  return csrf ? { 'X-CloudAgents-CSRF': csrf } : {};
}

/** Mirrors CloudAgents.OAuth.reconnectGitHubCode() on the server. */
const GITHUB_RECONNECT_CODE = 'github_reconnect_required';

async function isGitHubReconnectResponse(res: Response): Promise<boolean> {
  const body: unknown = await res.clone().json().catch(() => null);
  const detail = (body as { detail?: unknown } | null)?.detail;
  return Array.isArray(detail) && detail.includes(GITHUB_RECONNECT_CODE);
}

/** Central fetch wrapper for API endpoints: intercepts HTTP 401 status when
 *  signed in, attempts transparent token refresh (queuing concurrent 401s behind
 *  one in-flight refresh), and redirects to /login on failure. */
export async function apiFetch(input: RequestInfo | URL, rawInit?: RequestInit): Promise<Response> {
  // The one place the active organisation is attached; absent means personal.
  const orgId = getStoredOrgId();
  let init = rawInit;
  if (orgId) {
    const headers = new Headers(rawInit?.headers);
    headers.set('X-CloudAgents-Org', orgId);
    init = { ...rawInit, headers };
  }
  const res = await fetch(input, init);

  if (res.status === 403 && orgId) {
    // Membership was lost (removed, suspended): fall back to personal rather
    // than leaving every request failing.
    const text = await res.clone().text().catch(() => '');
    // Only the middleware's membership refusal names the header; other 403s
    // (an owner-only action, a GitHub check) leave the selection alone.
    if (text.includes('X-CloudAgents-Org') && getStoredOrgId() === orgId) storeOrgId('');
  }

  if (res.status === 401 && isSignedIn()) {
    const urlStr = typeof input === 'string' ? input : input instanceof URL ? input.toString() : input.url;
    if (urlStr.includes('/api/auth/')) {
      return res;
    }

    // The PR/checks/GitHub-proxy handlers answer 401 when the *vaulted GitHub
    // token* is dead, not when this session is. The session is still valid, so
    // hand the caller the error to display instead of signing out (which looped:
    // login, open a session, PR panel 401s, logged out).
    if (await isGitHubReconnectResponse(res)) {
      return res;
    }

    // The session ended (expired, revoked, signed out elsewhere, or GitHub refused
    // its token). The server refreshes an expiring GitHub token itself, so there is
    // nothing to retry here: go back to sign-in.
    if (typeof window !== 'undefined' && window.location) {
      setReturnPath(window.location.pathname + window.location.search);
    }
    sessionEnded();
  }

  return res;
}

/** A failed API response, carrying its HTTP status so callers branch on
 *  the status rather than on the message text. */
export class ApiError extends Error {
  readonly status: number;
  constructor(status: number, message: string) {
    super(message);
    this.name = 'ApiError';
    this.status = status;
  }
}

/** The server's `{"message": ...}` error text for a failed response, so a
 *  validation failure (e.g. "body is required for reject") reads as the
 *  server phrased it; falls back to status + raw body. */
async function errorMessage(res: Response): Promise<string> {
  const text = await res.text();
  try {
    const parsed = JSON.parse(text) as { message?: unknown };
    if (typeof parsed.message === 'string' && parsed.message) return parsed.message;
  } catch {
    /* not JSON */
  }
  // A gateway/proxy error page (e.g. Cloudflare's 524 timeout) is a whole HTML
  // document; never dump it into the UI.
  if (/^\s*<(!doctype|html)/i.test(text)) {
    return res.status >= 500
      ? `${res.status} The server did not respond in time. Retrying automatically.`
      : `${res.status} Unexpected HTML response from the server.`;
  }
  return `${res.status} ${text}`;
}

/** Ensure `tags` is always an array (older responses may omit it). */
function normalisePrompt(p: Prompt): Prompt {
  return { ...p, tags: p.tags ?? [] };
}

export const api = {
  // ─── GitHub OAuth ───────────────────────────────────────────────────────────

  /** Whether the server has a GitHub OAuth app configured, and its client id. */
  getAuthConfig: async (): Promise<{ configured: boolean; clientId: string }> => {
    const res = await fetch(`${BASE}/api/auth/github/config`);
    if (!res.ok) throw new Error(`${res.status} ${await res.text()}`);
    const body = (await res.json()) as { configured?: string; clientId?: string };
    return { configured: body.configured === 'true', clientId: body.clientId ?? '' };
  },

  /** Swap the OAuth callback code for a browser session. The server sets the HttpOnly
   *  cookie and answers with who you are and the session's CSRF token: never the
   *  GitHub token. */
  exchangeCode: async (code: string): Promise<{ login: string; userId: string; csrfToken: string }> => {
    const res = await fetch(`${BASE}/api/auth/github/exchange`, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ code }),
    });
    if (!res.ok) throw new Error(`${res.status} ${await res.text()}`);
    return res.json() as Promise<{ login: string; userId: string; csrfToken: string }>;
  },

  /** Who the session cookie says this is, and its CSRF token (to recover it after a
   *  reload). Rejects with a message starting with the HTTP status. */
  getSession: async (): Promise<{ login: string; userId: string; csrfToken: string }> => {
    const res = await fetch(`${BASE}/api/auth/session`);
    if (!res.ok) throw new Error(`${res.status} ${await res.text()}`);
    return res.json() as Promise<{ login: string; userId: string; csrfToken: string }>;
  },

  /** Server-side sign-out: end the session and clear the cookie. Throws on failure —
   *  the caller (lib/auth signOut) treats it as best-effort. */
  logout: async (): Promise<void> => {
    const res = await fetch(`${BASE}/api/auth/session/logout`, {
      method: 'POST',
      headers: authHeaders(),
    });
    if (!res.ok) throw new Error(`${res.status} ${await res.text()}`);
  },

  /** Server-side session list (`GET /api/sessions`). Newer backends include
   *  status/createdAt/lastMessageAt (epoch-millis strings); older ones omit
   *  them, so all are optional here. */
  listSessions: async (): Promise<ServerSession[]> => {
    const res = await apiFetch(`${BASE}/api/sessions`, { headers: authHeaders() });
    if (!res.ok) throw new Error(`${res.status} ${await res.text()}`);
    const body = (await res.json()) as { sessions?: ServerSession[] };
    return body.sessions ?? [];
  },

  createSession: async (body: { repoUrl: string; branch: string; harness: string; model: string }): Promise<{ sessionId: string }> => {
    const res = await apiFetch(`${BASE}/api/sessions`, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json', ...authHeaders() },
      body: JSON.stringify(body),
    });
    if (!res.ok) throw new Error(`${res.status} ${await res.text()}`);
    return res.json() as Promise<{ sessionId: string }>;
  },

  branchSession: async (
    sessionId: string,
    body: { messageId?: string; branch?: string } = {}
  ): Promise<{ sessionId: string }> => {
    const res = await apiFetch(`${BASE}/api/sessions/${sessionId}/branch`, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json', ...authHeaders() },
      body: JSON.stringify(body),
    });
    if (!res.ok) throw new Error(`${res.status} ${await res.text()}`);
    return res.json() as Promise<{ sessionId: string }>;
  },

  updateSessionModel: async (sessionId: string, model: string): Promise<void> => {
    const res = await apiFetch(`${BASE}/api/sessions/${sessionId}/model`, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json', ...authHeaders() },
      body: JSON.stringify({ model }),
    });
    if (!res.ok) throw new Error(`${res.status} ${await res.text()}`);
  },

  deleteSession: async (sessionId: string): Promise<void> => {
    const res = await apiFetch(`${BASE}/api/sessions/${sessionId}`, {
      method: 'DELETE',
      headers: authHeaders(),
    });
    if (!res.ok) throw new Error(`${res.status} ${await res.text()}`);
  },

  archiveSession: async (sessionId: string): Promise<void> => {
    const res = await apiFetch(`${BASE}/api/sessions/${sessionId}/archive`, {
      method: 'POST',
      headers: authHeaders(),
    });
    if (!res.ok) throw new Error(`${res.status} ${await res.text()}`);
  },

  unarchiveSession: async (sessionId: string): Promise<void> => {
    const res = await apiFetch(`${BASE}/api/sessions/${sessionId}/unarchive`, {
      method: 'POST',
      headers: authHeaders(),
    });
    if (!res.ok) throw new Error(`${res.status} ${await res.text()}`);
  },

  // ─── Linked repositories (multi-repo sessions) ───────────────────────────────

  /** Repositories linked to a session beyond its primary repo. Newer backends
   *  only — an older one 404s these routes; callers treat a failure as "feature
   *  unavailable" and hide the panel. */
  listSessionRepos: async (sessionId: string): Promise<SessionRepo[]> => {
    const res = await apiFetch(`${BASE}/api/sessions/${sessionId}/repos`, { headers: authHeaders() });
    if (!res.ok) throw new Error(`${res.status} ${await res.text()}`);
    const body = (await res.json()) as { repos?: SessionRepo[] };
    return body.repos ?? [];
  },

  /** Link another repository to a session. `branch` may be '' (the repo's
   *  default branch). Throws with the backend's message on invalid input,
   *  duplicate, or over the per-session cap. */
  addSessionRepo: async (sessionId: string, repoUrl: string, branch: string): Promise<SessionRepo> => {
    const res = await apiFetch(`${BASE}/api/sessions/${sessionId}/repos`, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json', ...authHeaders() },
      body: JSON.stringify({ repoUrl, branch }),
    });
    if (!res.ok) throw new Error(`${res.status} ${await res.text()}`);
    return res.json() as Promise<SessionRepo>;
  },

  /** Unlink a repository from a session. */
  removeSessionRepo: async (sessionId: string, repoId: string): Promise<void> => {
    const res = await apiFetch(`${BASE}/api/sessions/${sessionId}/repos/${repoId}`, {
      method: 'DELETE',
      headers: authHeaders(),
    });
    if (!res.ok) throw new Error(`${res.status} ${await res.text()}`);
  },

  /** The profile currently attached to a session ('' when none). */
  getSessionProfile: async (sessionId: string): Promise<string> => {
    const res = await apiFetch(`${BASE}/api/sessions/${sessionId}/profile`, { headers: authHeaders() });
    if (!res.ok) throw new Error(`${res.status} ${await res.text()}`);
    const body = (await res.json()) as { profileId?: string };
    return body.profileId ?? '';
  },

  /** Attach a profile to a session (empty string clears it). */
  setSessionProfile: async (sessionId: string, profileId: string): Promise<void> => {
    const res = await apiFetch(`${BASE}/api/sessions/${sessionId}/profile`, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json', ...authHeaders() },
      body: JSON.stringify({ profileId }),
    });
    if (!res.ok) throw new Error(`${res.status} ${await res.text()}`);
  },

  /** Cancel an in-flight run (terminates its container). 409 if nothing is running. */
  cancelRun: async (sessionId: string): Promise<void> => {
    const res = await apiFetch(`${BASE}/api/sessions/${sessionId}/cancel`, {
      method: 'POST',
      headers: authHeaders(),
    });
    if (!res.ok) throw new Error(`${res.status} ${await res.text()}`);
  },

  /** Restart the session's container (terminates any running container and resets status to IDLE). */
  restartContainer: async (sessionId: string): Promise<void> => {
    const res = await apiFetch(`${BASE}/api/sessions/${sessionId}/restart`, {
      method: 'POST',
      headers: authHeaders(),
    });
    if (!res.ok) throw new Error(`${res.status} ${await res.text()}`);
  },

  /** A session's run history, newest first. */
  getRuns: async (sessionId: string): Promise<Run[]> => {
    const res = await apiFetch(`${BASE}/api/sessions/${sessionId}/runs`, { headers: authHeaders() });
    if (!res.ok) throw new Error(`${res.status} ${await res.text()}`);
    const body = (await res.json()) as { runs?: Run[] };
    return body.runs ?? [];
  },

  /** Every attachment ever uploaded to a session, oldest first — group by
   *  `messageId` to render past uploads under their transcript message. */
  listAttachments: async (sessionId: string): Promise<Attachment[]> => {
    const res = await apiFetch(`${BASE}/api/sessions/${sessionId}/attachments`, { headers: authHeaders() });
    if (!res.ok) throw new Error(`${res.status} ${await res.text()}`);
    const body = (await res.json()) as { attachments?: Attachment[] };
    return body.attachments ?? [];
  },

  /** Fetch one attachment's bytes as a Blob (the download route is
   *  bearer-authenticated, so a plain `<img src>`/`<a href>` can't reach it —
   *  callers build an object URL from the result instead). */
  getAttachmentBlob: async (sessionId: string, attachmentId: string): Promise<Blob> => {
    const res = await apiFetch(`${BASE}/api/sessions/${sessionId}/attachments/${attachmentId}`, { headers: authHeaders() });
    if (!res.ok) throw new Error(`${res.status} ${await res.text()}`);
    return res.blob();
  },

  sendMessage: async (
    sessionId: string,
    text: string,
    onChunk: (chunk: string) => void,
    onDone?: (messageId: string) => void,
    /** Called for every named event frame other than done/error (e.g.
     *  `todo_update`, `progress_update`), so panels can refresh push-style
     *  instead of waiting for their next poll. */
    onEvent?: (eventType: string) => void,
    /** Files staged in the composer for this send, if any (defaults to none
     *  so every existing text-only caller/test is unaffected). */
    attachments?: AttachmentInput[],
  ): Promise<void> => {
    const res = await apiFetch(`${BASE}/api/sessions/${sessionId}/messages`, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json', ...authHeaders() },
      body: JSON.stringify({ text, attachments: attachments ?? [] }),
    });
    if (!res.ok) throw new Error(`${res.status} ${await res.text()}`);
    if (!res.body) return;

    const reader = res.body.getReader();
    const decoder = new TextDecoder();
    let buffer = '';

    while (true) {
      const { done, value } = await reader.read();
      if (done) break;
      buffer += decoder.decode(value, { stream: true });

      let idx: number;
      while ((idx = buffer.indexOf('\n\n')) !== -1) {
        const frame = buffer.slice(0, idx);
        buffer = buffer.slice(idx + 2);

        let eventType = 'message';
        let dataStr = '';
        for (const line of frame.split('\n')) {
          if (line.startsWith('event:')) eventType = line.slice(6).trim();
          else if (line.startsWith('data:')) dataStr += line.slice(5).trim();
        }
        if (eventType === 'error') {
          // The backend committed 200 then the run failed mid-stream, so the
          // failure arrives in-band as an `event: error` frame (#485). Throw so
          // the caller (useStreamMessage) marks the send failed — surfacing the
          // error banner and NOT folding the run into the transcript as done.
          let msg = 'run failed';
          try {
            const parsed = JSON.parse(dataStr) as { error?: string };
            if (parsed.error) msg = parsed.error;
          } catch {
            // non-JSON error payload — keep the generic message
          }
          throw new Error(msg);
        }
        if (eventType === 'done') {
          if (onDone && dataStr) {
            try {
              const parsed = JSON.parse(dataStr) as { messageId?: string };
              if (parsed.messageId) onDone(parsed.messageId);
            } catch {
              // no message id in the done frame — fine
            }
          }
          return;
        }
        if (eventType !== 'message') {
          // A supplementary named event (todo_update, permission_request,
          // progress_update, …) — its data is not a chunk; just signal it.
          onEvent?.(eventType);
          continue;
        }
        if (!dataStr) continue;
        try {
          const parsed = JSON.parse(dataStr) as { chunk?: string };
          if (parsed.chunk) onChunk(parsed.chunk);
        } catch {
          // ignore malformed frame
        }
      }
    }
  },

  /** Poll live output for an in-progress run (see useStreamMessage). The
   *  backend sends `running` as the string "true"/"false" (TEXT-only JSON
   *  records); normalise it to a boolean here. */
  getRunOutput: async (
    sessionId: string,
  ): Promise<{ running: boolean; output: string; length?: number }> => {
    const res = await apiFetch(`${BASE}/api/sessions/${sessionId}/output`, { headers: authHeaders() });
    if (!res.ok) throw new Error(`${res.status} ${await res.text()}`);
    const body = (await res.json()) as { running?: string; output?: string; length?: string };
    // `output` is now RENDERED transcript text; `length` (newer backend, running
    // response only) is the RAW NDJSON log length — the cursor the incremental
    // /output/{offset} endpoint advances against. A reattaching client seeds its
    // delta offset from `length`, not output.length, since the two differ once
    // the log is stream-json (#975). Absent (older backend, which returned the
    // raw log as `output`) → undefined, and callers fall back to output.length.
    const len = body.length !== undefined ? Number(body.length) : undefined;
    return {
      running: body.running === 'true',
      output: body.output ?? '',
      length: len !== undefined && Number.isFinite(len) ? len : undefined,
    };
  },

  /** Incremental live output: only the log bytes past `offset` travel, so a
   *  long run's polling cost is proportional to new output rather than the
   *  whole accumulated log each tick. `length` is the server's current total
   *  log length — feed it back as the next offset. A `length` below the
   *  offset you sent means the log was truncated/replaced (new run) and
   *  `chunk` is the full new log: replace your accumulated output (resync).
   *  Newer backends only — callers fall back to getRunOutput when this
   *  throws (e.g. a 404 route miss on an older backend). Values arrive as
   *  strings (TEXT-only hand-built JSON, like getRunOutput's `running`) and
   *  are normalised here. */
  getRunOutputDelta: async (
    sessionId: string,
    offset: number,
  ): Promise<{ running: boolean; length: number; chunk: string }> => {
    const res = await apiFetch(`${BASE}/api/sessions/${sessionId}/output/${offset}`, {
      headers: authHeaders(),
    });
    if (!res.ok) throw new Error(`${res.status} ${await res.text()}`);
    const body = (await res.json()) as { running?: string; length?: string; chunk?: string };
    const total = Number(body.length ?? '0');
    return {
      running: body.running === 'true',
      length: Number.isFinite(total) ? total : 0,
      chunk: body.chunk ?? '',
    };
  },

  // ─── Transcript ──────────────────────────────────────────────────────────────

  getMessages: async (sessionId: string): Promise<Message[]> => {
    const res = await apiFetch(`${BASE}/api/sessions/${sessionId}/messages`, {
      headers: authHeaders(),
    });
    if (!res.ok) throw new Error(`${res.status} ${await res.text()}`);
    const body = (await res.json()) as { messages?: Message[] };
    return body.messages ?? [];
  },

  /** Full-text search across every message in the caller's own sessions
   *  (`GET /api/search/messages?q=...`), newest first, capped at 50 —
   *  `truncated` signals when the true match count exceeded that cap. */
  searchMessages: async (term: string): Promise<SearchMessagesResult> => {
    const res = await apiFetch(`${BASE}/api/search/messages?q=${encodeURIComponent(term)}`, {
      headers: authHeaders(),
    });
    if (!res.ok) throw new Error(`${res.status} ${await res.text()}`);
    const body = (await res.json()) as Partial<SearchMessagesResult>;
    return { messages: body.messages ?? [], truncated: body.truncated ?? false };
  },

  // ─── Comments ────────────────────────────────────────────────────────────────

  getComments: async (messageId: string): Promise<Comment[]> => {
    const res = await apiFetch(`${BASE}/api/messages/${messageId}/comments`, {
      headers: authHeaders(),
    });
    if (!res.ok) throw new Error(`${res.status} ${await res.text()}`);
    const body = (await res.json()) as { comments?: Comment[] };
    return body.comments ?? [];
  },

  addComment: async (messageId: string, body: string): Promise<Comment> => {
    // No sessionId in the payload: the backend's AddCommentRequest doesn't
    // declare one — it derives the owning session from the stored message.
    const res = await apiFetch(`${BASE}/api/messages/${messageId}/comments`, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json', ...authHeaders() },
      body: JSON.stringify({ body }),
    });
    if (!res.ok) throw new Error(`${res.status} ${await res.text()}`);
    return res.json() as Promise<Comment>;
  },

  // ─── Prompt library ──────────────────────────────────────────────────────────

  getPrompts: async (): Promise<Prompt[]> => {
    const res = await apiFetch(`${BASE}/api/prompts`, { headers: authHeaders() });
    if (!res.ok) throw new Error(`${res.status} ${await res.text()}`);
    const body = (await res.json()) as { prompts?: Prompt[] };
    return (body.prompts ?? []).map(normalisePrompt);
  },

  /** Prompts ordered most-used first (`GET /api/prompts/popular`). */
  getPopularPrompts: async (): Promise<Prompt[]> => {
    const res = await apiFetch(`${BASE}/api/prompts/popular`, { headers: authHeaders() });
    if (!res.ok) throw new Error(`${res.status} ${await res.text()}`);
    const body = (await res.json()) as { prompts?: Prompt[] };
    return (body.prompts ?? []).map(normalisePrompt);
  },

  /** Prompts carrying a given tag (`GET /api/prompts/tag/{tag}`). */
  getPromptsByTag: async (tag: string): Promise<Prompt[]> => {
    const res = await apiFetch(`${BASE}/api/prompts/tag/${encodeURIComponent(tag)}`, { headers: authHeaders() });
    if (!res.ok) throw new Error(`${res.status} ${await res.text()}`);
    const body = (await res.json()) as { prompts?: Prompt[] };
    return (body.prompts ?? []).map(normalisePrompt);
  },

  addPrompt: async (name: string, body: string, tags: string[] = []): Promise<Prompt> => {
    const res = await apiFetch(`${BASE}/api/prompts`, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json', ...authHeaders() },
      body: JSON.stringify({ name, body, tags }),
    });
    if (!res.ok) throw new Error(`${res.status} ${await res.text()}`);
    return normalisePrompt((await res.json()) as Prompt);
  },

  updatePrompt: async (promptId: string, name: string, body: string, tags: string[] = []): Promise<Prompt> => {
    const res = await apiFetch(`${BASE}/api/prompts/${promptId}`, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json', ...authHeaders() },
      body: JSON.stringify({ name, body, tags }),
    });
    if (!res.ok) throw new Error(`${res.status} ${await res.text()}`);
    return normalisePrompt((await res.json()) as Prompt);
  },

  /** Render a prompt's `{{var}}` placeholders and return the result. Counts as
   *  a use. `vars` is a flat key→value map. */
  renderPrompt: async (promptId: string, vars: Record<string, string>): Promise<string> => {
    const keys = Object.keys(vars);
    const values = keys.map(k => vars[k] ?? '');
    const res = await apiFetch(`${BASE}/api/prompts/${promptId}/render`, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json', ...authHeaders() },
      body: JSON.stringify({ keys, values }),
    });
    if (!res.ok) throw new Error(`${res.status} ${await res.text()}`);
    const out = (await res.json()) as { rendered?: string };
    return out.rendered ?? '';
  },

  /** Best-effort usage bookkeeping; callers may fire-and-forget. */
  usePrompt: async (promptId: string): Promise<void> => {
    const res = await apiFetch(`${BASE}/api/prompts/${promptId}/use`, {
      method: 'POST',
      headers: authHeaders(),
    });
    if (!res.ok) throw new Error(`${res.status} ${await res.text()}`);
  },

  deletePrompt: async (promptId: string): Promise<void> => {
    const res = await apiFetch(`${BASE}/api/prompts/${promptId}`, {
      method: 'DELETE',
      headers: authHeaders(),
    });
    if (!res.ok) throw new Error(`${res.status} ${await res.text()}`);
  },

  // ─── Credentials (write-only: values are never read back) ─────────────────────

  getCredentialNames: async (): Promise<Credential[]> => {
    const res = await apiFetch(`${BASE}/api/credentials`, { headers: authHeaders() });
    if (!res.ok) throw new Error(`${res.status} ${await res.text()}`);
    const body = (await res.json()) as { credentials?: Credential[] };
    return body.credentials ?? [];
  },

  putCredential: async (name: string, value: string): Promise<void> => {
    const res = await apiFetch(`${BASE}/api/credentials`, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json', ...authHeaders() },
      body: JSON.stringify({ name, value }),
    });
    if (!res.ok) throw new Error(`${res.status} ${await res.text()}`);
  },

  deleteCredential: async (name: string): Promise<void> => {
    const res = await apiFetch(`${BASE}/api/credentials/${encodeURIComponent(name)}`, {
      method: 'DELETE',
      headers: authHeaders(),
    });
    if (!res.ok) throw new Error(`${res.status} ${await res.text()}`);
  },

  // ─── Todos / bookmarks ───────────────────────────────────────────────────────

  getTodos: async (sessionId: string): Promise<Todo[]> => {
    const res = await apiFetch(`${BASE}/api/sessions/${sessionId}/todos`, {
      headers: authHeaders(),
    });
    if (!res.ok) throw new Error(`${res.status} ${await res.text()}`);
    const body = (await res.json()) as { todos?: Todo[] };
    return body.todos ?? [];
  },

  addTodo: async (sessionId: string, messageId: string, note: string): Promise<Todo> => {
    const res = await apiFetch(`${BASE}/api/sessions/${sessionId}/todos`, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json', ...authHeaders() },
      body: JSON.stringify({ messageId, note }),
    });
    if (!res.ok) throw new Error(`${res.status} ${await res.text()}`);
    return res.json() as Promise<Todo>;
  },

  toggleTodo: async (todoId: string): Promise<void> => {
    const res = await apiFetch(`${BASE}/api/todos/${todoId}/toggle`, {
      method: 'POST',
      headers: authHeaders(),
    });
    if (!res.ok) throw new Error(`${res.status} ${await res.text()}`);
  },

  deleteTodo: async (todoId: string): Promise<void> => {
    const res = await apiFetch(`${BASE}/api/todos/${todoId}`, {
      method: 'DELETE',
      headers: authHeaders(),
    });
    if (!res.ok) throw new Error(`${res.status} ${await res.text()}`);
  },

  setTodoStatus: async (todoId: string, status: 'pending' | 'in_progress' | 'done'): Promise<void> => {
    const res = await apiFetch(`${BASE}/api/todos/${todoId}/status`, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json', ...authHeaders() },
      body: JSON.stringify({ status }),
    });
    if (!res.ok) throw new Error(`${res.status} ${await res.text()}`);
  },

  // ─── Feature spaces ──────────────────────────────────────────────────────────

  listSpaces: async (): Promise<Space[]> => {
    const res = await apiFetch(`${BASE}/api/spaces`, { headers: authHeaders() });
    if (!res.ok) throw new ApiError(res.status, await errorMessage(res));
    const body = (await res.json()) as { spaces?: Space[] };
    return body.spaces ?? [];
  },

  createSpace: async (name: string, sourceRef: string): Promise<Space> => {
    const res = await apiFetch(`${BASE}/api/spaces`, {
      method: 'POST',
      headers: { ...authHeaders(), 'Content-Type': 'application/json' },
      body: JSON.stringify({ name, sourceRef }),
    });
    if (!res.ok) throw new ApiError(res.status, await errorMessage(res));
    return (await res.json()) as Space;
  },

  getSpace: async (id: string): Promise<Space> => {
    const res = await apiFetch(`${BASE}/api/spaces/${encodeURIComponent(id)}`, { headers: authHeaders() });
    if (!res.ok) throw new ApiError(res.status, await errorMessage(res));
    return (await res.json()) as Space;
  },

  listSpaceSessions: async (id: string): Promise<SpaceSessionSummary[]> => {
    const res = await apiFetch(`${BASE}/api/spaces/${encodeURIComponent(id)}/sessions`, { headers: authHeaders() });
    if (!res.ok) throw new ApiError(res.status, await errorMessage(res));
    const body = (await res.json()) as { sessions?: SpaceSessionSummary[] };
    return body.sessions ?? [];
  },

  /** Read-only transcript of a space-attached session; any space member (404 otherwise). */
  getSpaceSessionMessages: async (id: string, sid: string): Promise<Message[]> => {
    const res = await apiFetch(
      `${BASE}/api/spaces/${encodeURIComponent(id)}/sessions/${encodeURIComponent(sid)}/messages`,
      { headers: authHeaders() },
    );
    if (!res.ok) throw new ApiError(res.status, await errorMessage(res));
    const body = (await res.json()) as { messages?: Message[] };
    return body.messages ?? [];
  },

  getNeedsYou: async (id: string): Promise<NeedsYouItem[]> => {
    const res = await apiFetch(`${BASE}/api/spaces/${encodeURIComponent(id)}/needs-you`, { headers: authHeaders() });
    if (!res.ok) throw new ApiError(res.status, await errorMessage(res));
    const body = (await res.json()) as { items?: NeedsYouItem[] };
    return body.items ?? [];
  },

  getPlan: async (id: string): Promise<PlanHistory> => {
    const res = await apiFetch(`${BASE}/api/spaces/${encodeURIComponent(id)}/plan`, { headers: authHeaders() });
    if (!res.ok) throw new ApiError(res.status, await errorMessage(res));
    return (await res.json()) as PlanHistory;
  },

  getContract: async (id: string): Promise<ContractHistory> => {
    const res = await apiFetch(`${BASE}/api/spaces/${encodeURIComponent(id)}/contract`, { headers: authHeaders() });
    if (!res.ok) throw new ApiError(res.status, await errorMessage(res));
    return (await res.json()) as ContractHistory;
  },

  listProposals: async (id: string, status = ''): Promise<Proposal[]> => {
    const q = status ? `?status=${encodeURIComponent(status)}` : '';
    const res = await apiFetch(`${BASE}/api/spaces/${encodeURIComponent(id)}/proposals${q}`, { headers: authHeaders() });
    if (!res.ok) throw new ApiError(res.status, await errorMessage(res));
    const body = (await res.json()) as { proposals?: Proposal[] };
    return body.proposals ?? [];
  },

  decideProposal: async (
    id: string, pid: string, decision: 'approved' | 'rejected', reason: string, reviewedHash: string,
  ): Promise<Proposal> => {
    const res = await apiFetch(`${BASE}/api/spaces/${encodeURIComponent(id)}/proposals/${encodeURIComponent(pid)}/decide`, {
      method: 'POST',
      headers: { ...authHeaders(), 'Content-Type': 'application/json' },
      body: JSON.stringify({ decision, reason, reviewedHash }),
    });
    if (!res.ok) throw new ApiError(res.status, await errorMessage(res));
    return (await res.json()) as Proposal;
  },

  approvePlan: async (id: string, version: string): Promise<{ spaceId: string; version: string; status: string }> => {
    const res = await apiFetch(`${BASE}/api/spaces/${encodeURIComponent(id)}/plan/${encodeURIComponent(version)}/approve`, {
      method: 'POST',
      headers: authHeaders(),
    });
    if (!res.ok) throw new ApiError(res.status, await errorMessage(res));
    return (await res.json()) as { spaceId: string; version: string; status: string };
  },

  /** Answers whether a run was active when it was cancelled. */
  pauseSession: async (id: string, sid: string): Promise<{ sessionId: string; paused: 'true' | 'false'; active: 'true' | 'false' }> => {
    const res = await apiFetch(`${BASE}/api/spaces/${encodeURIComponent(id)}/sessions/${encodeURIComponent(sid)}/pause`, {
      method: 'POST',
      headers: authHeaders(),
    });
    if (!res.ok) throw new ApiError(res.status, await errorMessage(res));
    return (await res.json()) as { sessionId: string; paused: 'true' | 'false'; active: 'true' | 'false' };
  },

  redirectSession: async (id: string, sid: string, body: string): Promise<void> => {
    const res = await apiFetch(`${BASE}/api/spaces/${encodeURIComponent(id)}/sessions/${encodeURIComponent(sid)}/redirect`, {
      method: 'POST',
      headers: { ...authHeaders(), 'Content-Type': 'application/json' },
      body: JSON.stringify({ body }),
    });
    if (!res.ok) throw new ApiError(res.status, await errorMessage(res));
  },

  // ─── Session highlights (summarizer-extracted notable items) ────────────────

  // ─── Session ledger (docs/session-ledger.md) ─────────────────────────────────

  /** The session ledger; with `after` (a previous `cursor`) only what changed
   *  since. */
  getLedger: async (sessionId: string, after = '0'): Promise<LedgerSnapshot> => {
    const res = await apiFetch(`${BASE}/api/sessions/${sessionId}/ledger?after=${encodeURIComponent(after)}`, {
      headers: authHeaders(),
    });
    if (!res.ok) throw new ApiError(res.status, await errorMessage(res));
    return (await res.json()) as LedgerSnapshot;
  },

  getLedgerEntry: async (sessionId: string, entryId: string): Promise<EntryDetail> => {
    const res = await apiFetch(`${BASE}/api/sessions/${sessionId}/ledger/entries/${encodeURIComponent(entryId)}`, {
      headers: authHeaders(),
    });
    if (!res.ok) throw new Error(`${res.status} ${await res.text()}`);
    return (await res.json()) as EntryDetail;
  },

  /** Approve / reject / comment on an entry; the agent receives it as feedback. */
  reviewLedgerEntry: async (
    sessionId: string,
    entryId: string,
    kind: 'approve' | 'reject' | 'comment',
    body: string,
  ): Promise<LedgerFeedback> => {
    const res = await apiFetch(
      `${BASE}/api/sessions/${sessionId}/ledger/entries/${encodeURIComponent(entryId)}/review`,
      {
        method: 'POST',
        headers: { 'Content-Type': 'application/json', ...authHeaders() },
        body: JSON.stringify({ kind, body }),
      },
    );
    if (!res.ok) throw new Error(await errorMessage(res));
    return (await res.json()) as LedgerFeedback;
  },

  /** A directive or comment for the agent, session-wide or about one item. */
  giveLedgerFeedback: async (
    sessionId: string,
    item: string,
    kind: 'directive' | 'comment',
    body: string,
  ): Promise<LedgerFeedback> => {
    const res = await apiFetch(`${BASE}/api/sessions/${sessionId}/ledger/feedback`, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json', ...authHeaders() },
      body: JSON.stringify({ item, kind, body }),
    });
    if (!res.ok) throw new Error(await errorMessage(res));
    return (await res.json()) as LedgerFeedback;
  },

  addLedgerItems: async (sessionId: string, items: Array<{ id: string; title: string; url: string }>): Promise<void> => {
    const res = await apiFetch(`${BASE}/api/sessions/${sessionId}/ledger/items`, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json', ...authHeaders() },
      body: JSON.stringify({ items }),
    });
    if (!res.ok) throw new Error(await errorMessage(res));
  },

  /** A human item transition (unblock, skip, requeue, reopen). */
  setLedgerItemState: async (sessionId: string, item: string, to: string, reason: string): Promise<WorkItem> => {
    const res = await apiFetch(`${BASE}/api/sessions/${sessionId}/ledger/item-state`, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json', ...authHeaders() },
      body: JSON.stringify({ item, to, reason }),
    });
    if (!res.ok) throw new Error(await errorMessage(res));
    return (await res.json()) as WorkItem;
  },

  /** Reconcile this session's GitHub-backed items with GitHub now (labels,
   *  blocker comments, closed blockers, merged PRs). */
  syncLedger: async (sessionId: string): Promise<LedgerSyncReport> => {
    const res = await apiFetch(`${BASE}/api/sessions/${sessionId}/ledger/sync`, {
      method: 'POST',
      headers: authHeaders(),
    });
    if (!res.ok) throw new Error(await errorMessage(res));
    return (await res.json()) as LedgerSyncReport;
  },

  /** A profile's observer settings (disabled defaults when it has none). */
  getObserverSettings: async (profileId: string): Promise<ObserverSettings> => {
    const res = await apiFetch(`${BASE}/api/profiles/${encodeURIComponent(profileId)}/observer`, {
      headers: authHeaders(),
    });
    if (!res.ok) throw new Error(await errorMessage(res));
    return (await res.json()) as ObserverSettings;
  },

  saveObserverSettings: async (profileId: string, settings: ObserverSettings): Promise<ObserverSettings> => {
    const res = await apiFetch(`${BASE}/api/profiles/${encodeURIComponent(profileId)}/observer`, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json', ...authHeaders() },
      body: JSON.stringify(settings),
    });
    if (!res.ok) throw new Error(await errorMessage(res));
    return (await res.json()) as ObserverSettings;
  },

  /** The behaviour rules ("R1,R3") a profile lets cancel a run; "" is none. */
  getDetectCancel: async (profileId: string): Promise<{ rules: string }> => {
    const res = await apiFetch(`${BASE}/api/profiles/${encodeURIComponent(profileId)}/detect-cancel`, {
      headers: authHeaders(),
    });
    if (!res.ok) throw new Error(await errorMessage(res));
    return (await res.json()) as { rules: string };
  },

  setDetectCancel: async (profileId: string, rules: string): Promise<{ rules: string }> => {
    const res = await apiFetch(`${BASE}/api/profiles/${encodeURIComponent(profileId)}/detect-cancel`, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json', ...authHeaders() },
      body: JSON.stringify({ rules }),
    });
    if (!res.ok) throw new Error(await errorMessage(res));
    return (await res.json()) as { rules: string };
  },

  /** Whether a profile trusts a cloned repository's own .mcp.json (off by default), the deployment's
   *  setting, and the effective result (docs/runner-isolation.md). */
  getRepoMcpTrust: async (profileId: string): Promise<{ trust: boolean; deployment: string; effective: boolean }> => {
    const res = await apiFetch(`${BASE}/api/profiles/${encodeURIComponent(profileId)}/repo-mcp-trust`, {
      headers: authHeaders(),
    });
    if (!res.ok) throw new Error(`${res.status} ${await res.text()}`);
    return res.json();
  },

  setRepoMcpTrust: async (
    profileId: string,
    trust: boolean,
  ): Promise<{ trust: boolean; deployment: string; effective: boolean }> => {
    const res = await apiFetch(`${BASE}/api/profiles/${encodeURIComponent(profileId)}/repo-mcp-trust`, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json', ...authHeaders() },
      body: JSON.stringify({ trust }),
    });
    if (!res.ok) throw new Error(`${res.status} ${await res.text()}`);
    return res.json();
  },

  /** The observer's state for a session. A 404 (ApiError) means an older backend. */
  getObserverStatus: async (sessionId: string): Promise<ObserverStatus> => {
    const res = await apiFetch(`${BASE}/api/sessions/${sessionId}/ledger/observer`, {
      headers: authHeaders(),
    });
    if (!res.ok) throw new ApiError(res.status, await errorMessage(res));
    return (await res.json()) as ObserverStatus;
  },

  /** Queue an observer pass now; it runs at the next maintenance pass. */
  observeNow: async (sessionId: string): Promise<void> => {
    const res = await apiFetch(`${BASE}/api/sessions/${sessionId}/ledger/observe`, {
      method: 'POST',
      headers: authHeaders(),
    });
    if (!res.ok) throw new Error(await errorMessage(res));
  },

  /** Every entry awaiting review across the user's sessions. */
  getLedgerInbox: async (): Promise<InboxEntry[]> => {
    const res = await apiFetch(`${BASE}/api/ledger/inbox`, { headers: authHeaders() });
    if (!res.ok) throw new Error(`${res.status} ${await res.text()}`);
    const body = (await res.json()) as { entries?: InboxEntry[] };
    return body.entries ?? [];
  },

  getHighlights: async (sessionId: string): Promise<Highlight[]> => {
    const res = await apiFetch(`${BASE}/api/sessions/${sessionId}/highlights`, {
      headers: authHeaders(),
    });
    if (!res.ok) throw new Error(`${res.status} ${await res.text()}`);
    const body = (await res.json()) as { highlights?: Highlight[] };
    return body.highlights ?? [];
  },

  refreshHighlights: async (sessionId: string): Promise<RefreshHighlightsResult> => {
    const res = await apiFetch(`${BASE}/api/sessions/${sessionId}/highlights/refresh`, {
      method: 'POST',
      headers: authHeaders(),
    });
    if (!res.ok) throw new Error(`${res.status} ${await res.text()}`);
    return res.json() as Promise<RefreshHighlightsResult>;
  },

  /** Opt-in "Open PR" action (`POST /api/sessions/{id}/open-pr`) — never
   *  called automatically. Server-side only: resolves the repo's default
   *  branch, checks for commits ahead via GitHub's compare API, reuses an
   *  already-open PR if one exists, otherwise opens one with the vaulted
   *  GITHUB_TOKEN (never exposed to the browser). */
  openPr: async (sessionId: string): Promise<OpenPrResult> => {
    const res = await apiFetch(`${BASE}/api/sessions/${sessionId}/open-pr`, {
      method: 'POST',
      headers: authHeaders(),
    });
    if (!res.ok) throw new Error(`${res.status} ${await res.text()}`);
    return res.json() as Promise<OpenPrResult>;
  },

  // ─── Profiles (per-container policy: creds, harness, network) ──────────────────

  getProfiles: async (): Promise<Profile[]> => {
    const res = await apiFetch(`${BASE}/api/profiles`, { headers: authHeaders() });
    if (!res.ok) throw new Error(`${res.status} ${await res.text()}`);
    const body = (await res.json()) as { profiles?: Profile[] };
    return (body.profiles ?? []).map(normaliseProfile);
  },

  addProfile: async (p: {
    name: string;
    harness: string;
    networkPolicy: string;
    credentialMode: string;
    credentials: string[];
    skillIds: string[];
    subagentIds: string[];
    mcpServerIds: string[];
    toolMode: string;
    tools: string[];
    setupScript: string;
    delegateAllow: string;
  }): Promise<Profile> => {
    const res = await apiFetch(`${BASE}/api/profiles`, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json', ...authHeaders() },
      body: JSON.stringify(p),
    });
    if (!res.ok) throw new Error(`${res.status} ${await res.text()}`);
    return normaliseProfile((await res.json()) as Profile);
  },

  updateProfile: async (
    profileId: string,
    p: {
      name: string;
      harness: string;
      networkPolicy: string;
      credentialMode: string;
      credentials: string[];
      skillIds: string[];
      subagentIds: string[];
      mcpServerIds: string[];
      toolMode: string;
      tools: string[];
      setupScript: string;
      delegateAllow: string;
    },
  ): Promise<Profile> => {
    const res = await apiFetch(`${BASE}/api/profiles/${profileId}`, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json', ...authHeaders() },
      body: JSON.stringify(p),
    });
    if (!res.ok) throw new Error(`${res.status} ${await res.text()}`);
    return normaliseProfile((await res.json()) as Profile);
  },

  deleteProfile: async (profileId: string): Promise<void> => {
    const res = await apiFetch(`${BASE}/api/profiles/${profileId}`, {
      method: 'DELETE',
      headers: authHeaders(),
    });
    if (!res.ok) throw new Error(`${res.status} ${await res.text()}`);
  },

  // ─── Library (skills, subagents, MCP servers a profile can grant) ─────────────

  getSkills: async (): Promise<Skill[]> => {
    const res = await apiFetch(`${BASE}/api/library/skills`, { headers: authHeaders() });
    if (!res.ok) throw new Error(`${res.status} ${await res.text()}`);
    const body = (await res.json()) as { skills?: Skill[] };
    return body.skills ?? [];
  },

  addSkill: async (s: { name: string; description: string; body: string }): Promise<Skill> => {
    const res = await apiFetch(`${BASE}/api/library/skills`, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json', ...authHeaders() },
      body: JSON.stringify(s),
    });
    if (!res.ok) throw new Error(`${res.status} ${await res.text()}`);
    return res.json() as Promise<Skill>;
  },

  updateSkill: async (id: string, s: { name: string; description: string; body: string }): Promise<Skill> => {
    const res = await apiFetch(`${BASE}/api/library/skills/${id}`, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json', ...authHeaders() },
      body: JSON.stringify(s),
    });
    if (!res.ok) throw new Error(`${res.status} ${await res.text()}`);
    return res.json() as Promise<Skill>;
  },

  deleteSkill: async (id: string): Promise<void> => {
    const res = await apiFetch(`${BASE}/api/library/skills/${id}`, { method: 'DELETE', headers: authHeaders() });
    if (!res.ok) throw new Error(`${res.status} ${await res.text()}`);
  },

  getSubagents: async (): Promise<Subagent[]> => {
    const res = await apiFetch(`${BASE}/api/library/subagents`, { headers: authHeaders() });
    if (!res.ok) throw new Error(`${res.status} ${await res.text()}`);
    const body = (await res.json()) as { subagents?: Subagent[] };
    return body.subagents ?? [];
  },

  addSubagent: async (s: { name: string; description: string; systemPrompt: string; model: string }): Promise<Subagent> => {
    const res = await apiFetch(`${BASE}/api/library/subagents`, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json', ...authHeaders() },
      body: JSON.stringify(s),
    });
    if (!res.ok) throw new Error(`${res.status} ${await res.text()}`);
    return res.json() as Promise<Subagent>;
  },

  updateSubagent: async (
    id: string,
    s: { name: string; description: string; systemPrompt: string; model: string },
  ): Promise<Subagent> => {
    const res = await apiFetch(`${BASE}/api/library/subagents/${id}`, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json', ...authHeaders() },
      body: JSON.stringify(s),
    });
    if (!res.ok) throw new Error(`${res.status} ${await res.text()}`);
    return res.json() as Promise<Subagent>;
  },

  deleteSubagent: async (id: string): Promise<void> => {
    const res = await apiFetch(`${BASE}/api/library/subagents/${id}`, { method: 'DELETE', headers: authHeaders() });
    if (!res.ok) throw new Error(`${res.status} ${await res.text()}`);
  },

  getMcpServers: async (): Promise<McpServer[]> => {
    const res = await apiFetch(`${BASE}/api/library/mcp-servers`, { headers: authHeaders() });
    if (!res.ok) throw new Error(`${res.status} ${await res.text()}`);
    const body = (await res.json()) as { mcpServers?: McpServer[] };
    return body.mcpServers ?? [];
  },

  addMcpServer: async (
    s: { name: string; transport: string; command: string; args: string[]; url: string; env: string[]; enabled?: string; headers?: string[] },
  ): Promise<McpServer> => {
    const res = await apiFetch(`${BASE}/api/library/mcp-servers`, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json', ...authHeaders() },
      body: JSON.stringify(s),
    });
    if (!res.ok) throw new Error(`${res.status} ${await res.text()}`);
    return res.json() as Promise<McpServer>;
  },

  updateMcpServer: async (
    id: string,
    s: { name: string; transport: string; command: string; args: string[]; url: string; env: string[]; enabled?: string; headers?: string[] },
  ): Promise<McpServer> => {
    const res = await apiFetch(`${BASE}/api/library/mcp-servers/${id}`, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json', ...authHeaders() },
      body: JSON.stringify(s),
    });
    if (!res.ok) throw new Error(`${res.status} ${await res.text()}`);
    return res.json() as Promise<McpServer>;
  },

  deleteMcpServer: async (id: string): Promise<void> => {
    const res = await apiFetch(`${BASE}/api/library/mcp-servers/${id}`, { method: 'DELETE', headers: authHeaders() });
    if (!res.ok) throw new Error(`${res.status} ${await res.text()}`);
  },

  // ─── Webhooks (run-completion notifications) ──────────────────────────────────

  getWebhooks: async (): Promise<Webhook[]> => {
    const res = await apiFetch(`${BASE}/api/webhooks`, { headers: authHeaders() });
    if (!res.ok) throw new Error(`${res.status} ${await res.text()}`);
    const body = (await res.json()) as { webhooks?: Webhook[] };
    return body.webhooks ?? [];
  },

  registerWebhook: async (url: string): Promise<Webhook> => {
    const res = await apiFetch(`${BASE}/api/webhooks`, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json', ...authHeaders() },
      body: JSON.stringify({ url }),
    });
    if (!res.ok) throw new Error(`${res.status} ${await res.text()}`);
    return res.json() as Promise<Webhook>;
  },

  deleteWebhook: async (webhookId: string): Promise<void> => {
    const res = await apiFetch(`${BASE}/api/webhooks/${webhookId}`, {
      method: 'DELETE',
      headers: authHeaders(),
    });
    if (!res.ok) throw new Error(`${res.status} ${await res.text()}`);
  },

  // ─── Human-in-the-loop pending callbacks (Phase 6) ───────────────────────────

  /** List of all pending callback requests (permissions, questions, secrets) */
  getPendingCallbacks: async (sessionId: string): Promise<PendingCallbacksResponse> => {
    const res = await apiFetch(`${BASE}/api/sessions/${sessionId}/callbacks/pending`, {
      headers: authHeaders(),
    });
    if (!res.ok) throw new Error(`${res.status} ${await res.text()}`);
    const body = (await res.json()) as PendingCallbacksResponse;
    return {
      permissionRequests: body.permissionRequests ?? [],
      userQuestions: body.userQuestions ?? [],
      secretRequests: body.secretRequests ?? [],
    };
  },

  /** Approve, deny, or allow-always a tool permission request */
  answerPermissionRequest: async (
    sessionId: string,
    requestId: string,
    body: { decision: 'allow' | 'deny' | 'allow_always'; note: string; updatedInputJson: string },
  ): Promise<void> => {
    const res = await apiFetch(`${BASE}/api/sessions/${sessionId}/callbacks/permission/${requestId}/answer`, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json', ...authHeaders() },
      body: JSON.stringify(body),
    });
    if (!res.ok) throw new Error(`${res.status} ${await res.text()}`);
  },

  /** Submit an answer to an agent's question */
  answerUserQuestion: async (
    sessionId: string,
    requestId: string,
    answer: string,
  ): Promise<void> => {
    const res = await apiFetch(`${BASE}/api/sessions/${sessionId}/callbacks/question/${requestId}/answer`, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json', ...authHeaders() },
      body: JSON.stringify({ answer }),
    });
    if (!res.ok) throw new Error(`${res.status} ${await res.text()}`);
  },

  /** Approve or deny a secret request */
  answerSecretRequest: async (
    sessionId: string,
    requestId: string,
    decision: 'allow' | 'deny',
  ): Promise<void> => {
    const res = await apiFetch(`${BASE}/api/sessions/${sessionId}/callbacks/secret/${requestId}/answer`, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json', ...authHeaders() },
      body: JSON.stringify({ decision }),
    });
    if (!res.ok) throw new Error(`${res.status} ${await res.text()}`);
  },

  // ─── Harness availability (#523) ───────────────────────────────────────────

  /** Which harnesses have a runner image on this deployment, or null when
   *  the backend doesn't report it (older backend, network failure) — the
   *  caller should treat null as "unknown" and fail open (show everything). */
  getEnabledHarnesses: async (): Promise<string[] | null> => {
    try {
      const res = await apiFetch(`${BASE}/api/harnesses`, { headers: authHeaders() });
      if (!res.ok) return null;
      const body = (await res.json()) as { enabled?: string[] };
      return body.enabled ?? null;
    } catch {
      return null;
    }
  },

  /** Send a key to the backend models validator proxy to verify it and retrieve
   *  the live models listing without CORS issues. */
  validateModelKey: async (provider: string, key: string): Promise<{ provider: string; body: string }> => {
    return proxyPost<{ provider: string; body: string }>('/api/models/validate', { provider, key });
  },

  // ─── Session groups (session tree) ──────────────────────────────────────────

  /** The user's session groups (folders). 404 = older backend without groups. */
  listGroups: async (): Promise<SessionGroup[]> => {
    const res = await apiFetch(`${BASE}/api/groups`, { headers: authHeaders() });
    if (!res.ok) throw new Error(`${res.status} ${await res.text()}`);
    const body = (await res.json()) as { groups?: SessionGroup[] };
    return body.groups ?? [];
  },

  /** Create a group. `parentId` '' makes it a root group. */
  createGroup: async (name: string, parentId: string): Promise<SessionGroup> => {
    const res = await apiFetch(`${BASE}/api/groups`, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json', ...authHeaders() },
      body: JSON.stringify({ name, parentId }),
    });
    if (!res.ok) throw new Error(`${res.status} ${await res.text()}`);
    return res.json() as Promise<SessionGroup>;
  },

  /** Full update (rename / reparent) of a group — both fields required. */
  updateGroup: async (id: string, name: string, parentId: string): Promise<SessionGroup> => {
    const res = await apiFetch(`${BASE}/api/groups/${encodeURIComponent(id)}`, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json', ...authHeaders() },
      body: JSON.stringify({ name, parentId }),
    });
    if (!res.ok) throw new Error(`${res.status} ${await res.text()}`);
    return res.json() as Promise<SessionGroup>;
  },

  /** Delete a group; its children and sessions are reparented server-side. */
  deleteGroup: async (id: string): Promise<void> => {
    const res = await apiFetch(`${BASE}/api/groups/${encodeURIComponent(id)}`, {
      method: 'DELETE',
      headers: authHeaders(),
    });
    if (!res.ok) throw new Error(`${res.status} ${await res.text()}`);
  },

  /** Move a session into a group ('' clears the assignment). */
  setSessionGroup: async (sessionId: string, groupId: string): Promise<void> => {
    const res = await apiFetch(`${BASE}/api/sessions/${sessionId}/group`, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json', ...authHeaders() },
      body: JSON.stringify({ groupId }),
    });
    if (!res.ok) throw new Error(`${res.status} ${await res.text()}`);
  },

  /** Record that the user has looked at this session (attention → viewed). */
  markSessionViewed: async (sessionId: string): Promise<void> => {
    const res = await apiFetch(`${BASE}/api/sessions/${sessionId}/viewed`, {
      method: 'POST',
      headers: authHeaders(),
    });
    if (!res.ok) throw new Error(`${res.status} ${await res.text()}`);
  },

  // ─── Workspace inspector (diff + files) ─────────────────────────────────────
  //
  // Each call spawns a short-lived read-only inspect container against the
  // session's workspace volume, so callers fetch on demand (panel expand /
  // explicit refresh), never on a poll. Error prefixes callers branch on:
  // '404 ' older backend / unknown session, '409 ' workspace not initialized.

  /** Uncommitted changes in the session workspace (status + diffstat + patch). */
  getWorkspaceDiff: async (sessionId: string): Promise<WorkspaceDiff> => {
    const res = await apiFetch(`${BASE}/api/sessions/${sessionId}/workspace/diff`, {
      headers: authHeaders(),
    });
    if (!res.ok) throw new Error(`${res.status} ${await res.text()}`);
    const body = (await res.json()) as Partial<WorkspaceDiff>;
    return { files: body.files ?? [], patch: body.patch ?? '', clean: body.clean ?? '' };
  },

  /** Tracked + untracked-not-ignored files in the session workspace. */
  listWorkspaceFiles: async (sessionId: string): Promise<{ files: WorkspaceFileEntry[]; truncated: string }> => {
    const res = await apiFetch(`${BASE}/api/sessions/${sessionId}/workspace/files`, {
      headers: authHeaders(),
    });
    if (!res.ok) throw new Error(`${res.status} ${await res.text()}`);
    const body = (await res.json()) as { files?: WorkspaceFileEntry[]; truncated?: string };
    return { files: body.files ?? [], truncated: body.truncated ?? 'false' };
  },

  /** One workspace file's content (base64, capped at 1 MiB). */
  getWorkspaceFile: async (sessionId: string, path: string): Promise<WorkspaceFileContent> => {
    const res = await apiFetch(
      `${BASE}/api/sessions/${sessionId}/workspace/file?path=${encodeURIComponent(path)}`,
      { headers: authHeaders() },
    );
    if (!res.ok) throw new Error(`${res.status} ${await res.text()}`);
    return res.json() as Promise<WorkspaceFileContent>;
  },
};

/** Ensure a profile's optional array fields are always arrays.
 *  Defaults for toolMode/tools cover a pre-#614 backend whose Profile
 *  response predates per-profile tool enablement, and setupScript one that
 *  predates profile setup scripts, and delegateAllow one that predates
 *  delegation allowlists. */
function normaliseProfile(p: Profile): Profile {
  return {
    ...p,
    credentials: p.credentials ?? [],
    skillIds: p.skillIds ?? [],
    subagentIds: p.subagentIds ?? [],
    mcpServerIds: p.mcpServerIds ?? [],
    toolMode: p.toolMode ?? 'all',
    tools: p.tools ?? [],
    setupScript: p.setupScript ?? '',
    delegateAllow: p.delegateAllow ?? '',
  };
}

// ─── Server-side provider proxies (ADR-006) ───────────────────────────────────
//
// The backend calls GitHub / model-provider APIs with credential-vault keys
// and passes each provider's raw JSON through untouched, so the browser needs
// no locally-held key. 404 means "no key in the vault" (or an older backend
// without these routes) — callers fall back to the direct browser-side path.

async function proxyGet<T>(path: string): Promise<T> {
  const res = await apiFetch(`${BASE}${path}`, { headers: authHeaders() });
  if (!res.ok) throw new Error(`${res.status} ${await res.text()}`);
  return res.json() as Promise<T>;
}

async function proxyPost<T>(path: string, body: unknown): Promise<T> {
  const res = await apiFetch(`${BASE}${path}`, {
    method: 'POST',
    headers: { 'Content-Type': 'application/json', ...authHeaders() },
    body: JSON.stringify(body),
  });
  if (!res.ok) throw new Error(`${res.status} ${await res.text()}`);
  return res.json() as Promise<T>;
}

/** One page (100 repos) of the vault token's accessible repositories — GitHub's raw JSON. */
export function proxyGithubRepos<T = unknown>(page: number): Promise<T> {
  return proxyGet<T>(`/api/github/repos/${page}`);
}

/** A single repository — GitHub's raw JSON. */
export function proxyGithubRepo<T = unknown>(owner: string, repo: string): Promise<T> {
  return proxyGet<T>(`/api/github/repos/${encodeURIComponent(owner)}/${encodeURIComponent(repo)}`);
}

/** A branch name as a query value: percent-encoded except '/', which is legal in a query
 *  and which the server's branch validator expects (feature/x). */
function branchQuery(branch: string): string {
  return encodeURIComponent(branch).replace(/%2F/gi, '/');
}

/** Open PRs whose head is owner:branch — GitHub's raw JSON. The branch is a query
 *  parameter so names containing '/' work. */
export function proxyGithubPulls<T = unknown>(owner: string, repo: string, branch: string): Promise<T> {
  return proxyGet<T>(
    `/api/github/pulls/${encodeURIComponent(owner)}/${encodeURIComponent(repo)}?branch=${branchQuery(branch)}`,
  );
}

/** Check runs for the tip of a branch — GitHub's raw check-runs payload. */
export function proxyGithubChecks<T = unknown>(owner: string, repo: string, branch: string): Promise<T> {
  return proxyGet<T>(
    `/api/github/checks/${encodeURIComponent(owner)}/${encodeURIComponent(repo)}?ref=${branchQuery(branch)}`,
  );
}

/** Raw model listings from every provider the vault has a key for, one
 *  JSON-string body per provider — the caller parses each with its existing
 *  per-provider filter functions. */
export function proxyModels(harness: string): Promise<{ providers?: { provider: string; body: string }[] }> {
  return proxyGet(`/api/models/${encodeURIComponent(harness)}`);
}
