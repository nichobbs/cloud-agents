import { describe, it, expect } from 'vitest';
import { needsYouCount, sortNeedsYou, type NeedsYouItem, type Proposal, type PlanHistory } from './spaces';

function item(over: Partial<NeedsYouItem>): NeedsYouItem {
  return { kind: 'proposal', id: 'x', title: 't', sessionId: 's1', actionable: 'true', createdAt: '1', ...over };
}

describe('sortNeedsYou', () => {
  it('puts blocking ledger entries first then oldest first', () => {
    const sorted = sortNeedsYou([
      item({ id: 'p-new', kind: 'proposal', createdAt: '30' }),
      item({ id: 'l-new', kind: 'ledger_entry', createdAt: '20' }),
      item({ id: 'p-old', kind: 'plan_draft', createdAt: '5' }),
      item({ id: 'l-old', kind: 'ledger_entry', createdAt: '10' }),
    ]);
    expect(sorted.map(i => i.id)).toEqual(['l-old', 'l-new', 'p-old', 'p-new']);
  });

  it('does not mutate its input', () => {
    const input = [item({ id: 'b', createdAt: '2' }), item({ id: 'a', createdAt: '1' })];
    sortNeedsYou(input);
    expect(input.map(i => i.id)).toEqual(['b', 'a']);
  });
});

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
      reason: '', createdAt: '1', decidedAt: '',
    };
    const h: PlanHistory = { latest: null, versions: [] };
    expect(p.decision).toBe('');
    expect(h.latest).toBeNull();
  });

  it('keeps ledger entries blocking even with a non-numeric createdAt', () => {
    const sorted = sortNeedsYou([
      item({ id: 'p', kind: 'proposal', createdAt: '1' }),
      item({ id: 'l', kind: 'ledger_entry', createdAt: '2026-01-02T00:00:00Z' }),
    ]);
    expect(sorted.map(i => i.id)).toEqual(['l', 'p']);
  });
});
