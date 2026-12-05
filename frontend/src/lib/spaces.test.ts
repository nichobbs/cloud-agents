import { describe, it, expect } from 'vitest';
import { needsYouCount, type NeedsYouItem, type Proposal, type PlanHistory } from './spaces';

function item(over: Partial<NeedsYouItem>): NeedsYouItem {
  return { kind: 'proposal', id: 'x', title: 't', sessionId: 's1', actionable: 'true', createdAt: '1', ...over };
}

describe('needsYouCount', () => {
  it('counts only actionable items when asked', () => {
    const items = [item({ id: '1' }), item({ id: '2', actionable: 'false' }), item({ id: '3' })];
    expect(needsYouCount(items, true)).toBe(2);
    expect(needsYouCount(items, false)).toBe(3);
  });
});

describe('wire types', () => {
  it('Proposal and PlanHistory carry the plan fields', () => {
    const p: Proposal = {
      id: '1', spaceId: 's', kind: 'question', status: 'open', title: 't', detail: '', optionsJson: '[]',
      recommendation: '', proposedBody: '', raisedBySession: 's1', raisedByUser: '', decision: '', decidedBy: '',
      reason: '', createdAt: '1', decidedAt: '', contentHash: '',
    };
    const h: PlanHistory = { latest: null, versions: [] };
    expect(p.decision).toBe('');
    expect(h.latest).toBeNull();
  });
});
