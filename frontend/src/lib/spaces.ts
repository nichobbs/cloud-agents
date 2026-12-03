/** Feature-space client model: the wire types the backend's /api/spaces
 *  endpoints return and the pure helpers the space views are built from.
 *  Every scalar arrives as a string (this backend's JSON convention); counts
 *  are decimal strings. */

export interface Space {
  id: string;
  name: string;
  ownerUserId: string;
  sourceRef: string;
  status: string;
  createdAt: string;
  updatedAt: string;
  /** The caller's role in the space (included by GET /api/spaces/{id}). */
  role: string;
}

export interface SpaceSessionSummary {
  sessionId: string;
  area: string;
  status: string;
  harness: string;
  lastActivity: string;
}

export interface PlanVersion {
  spaceId: string;
  version: string;
  body: string;
  status: string;
  createdBy: string;
  approvedBy: string;
  createdAt: string;
  approvedAt: string;
}

export interface ContractVersion {
  spaceId: string;
  version: string;
  body: string;
  proposalId: string;
  createdAt: string;
}

/** GET /plan and /contract: the latest version (null before the first) and every version, oldest first. */
export interface PlanHistory {
  /** The governing (approved) version, or null. */
  approved?: PlanVersion | null;
  latest: PlanVersion | null;
  versions: PlanVersion[];
}
export interface ContractHistory {
  latest: ContractVersion | null;
  versions: ContractVersion[];
}

export interface Proposal {
  id: string;
  spaceId: string;
  kind: 'plan_change' | 'contract_change' | 'question';
  status: 'open' | 'decided' | 'withdrawn';
  title: string;
  detail: string;
  optionsJson: string;
  recommendation: string;
  proposedBody: string;
  raisedBySession: string;
  raisedByUser: string;
  decision: 'approved' | 'rejected' | '';
  decidedBy: string;
  reason: string;
  createdAt: string;
  decidedAt: string;
}

export interface NeedsYouItem {
  kind: 'plan_draft' | 'proposal' | 'ledger_entry';
  id: string;
  title: string;
  sessionId: string;
  actionable: 'true' | 'false';
  createdAt: string;
}

/** A decimal-string timestamp (or ISO date) as a number; 0 when unparseable. */
function time(s: string | undefined): number {
  const raw = s ?? '';
  const n = Number(raw);
  if (raw !== '' && Number.isFinite(n)) return n;
  const d = Date.parse(raw);
  return Number.isFinite(d) ? d : 0;
}

/** The needs-you queue: blocking ledger entries first (every ledger_entry
 *  ranks as blocking because NeedsYouItem has no severity yet), then everything else,
 *  each class oldest first (stable for ties). Matches the backend's order. */
export function sortNeedsYou(items: NeedsYouItem[]): NeedsYouItem[] {
  const rank = (i: NeedsYouItem) => (i.kind === 'ledger_entry' ? 0 : 1);
  return [...items].sort((a, b) => rank(a) - rank(b) || time(a.createdAt) - time(b.createdAt));
}

/** How many items wait on the human; with `actionableOnly`, just those the
 *  caller can act on. */
export function needsYouCount(items: NeedsYouItem[], actionableOnly: boolean): number {
  return actionableOnly ? items.filter(i => i.actionable === 'true').length : items.length;
}
