import type { CSSProperties } from 'react';

/** Styles shared by the organisation settings panels (same palette as the Organisations page). */
export const subheadStyle: CSSProperties = { fontSize: '13px', color: '#8b949e', margin: '8px 0 0', textTransform: 'uppercase', letterSpacing: '0.04em' };
export const boxStyle: CSSProperties = { display: 'flex', flexDirection: 'column', gap: '10px', background: '#161b22', border: '1px solid #21262d', borderRadius: '8px', padding: '14px' };
export const rowStyle: CSSProperties = { display: 'flex', justifyContent: 'space-between', alignItems: 'center', flexWrap: 'wrap', gap: '8px 10px', background: '#0d1117', border: '1px solid #21262d', borderRadius: '8px', padding: '10px 14px' };
export const inputStyle: CSSProperties = { flex: 1, minWidth: 0, width: '100%', boxSizing: 'border-box', padding: '8px 10px', background: '#0d1117', border: '1px solid #30363d', borderRadius: '6px', color: '#c9d1d9', fontSize: '13px' };
export const primaryBtnStyle: CSSProperties = { padding: '8px 16px', background: '#1f6feb', color: '#fff', border: 'none', borderRadius: '6px', fontSize: '13px', cursor: 'pointer' };
export const ghostBtnStyle: CSSProperties = { padding: '5px 12px', background: '#21262d', color: '#c9d1d9', border: '1px solid #30363d', borderRadius: '6px', fontSize: '12px', cursor: 'pointer' };
export const dangerBtnStyle: CSSProperties = { padding: '5px 12px', background: 'transparent', color: '#f85149', border: '1px solid #f85149', borderRadius: '6px', fontSize: '12px', cursor: 'pointer' };
export const metaStyle: CSSProperties = { fontSize: '12px', color: '#8b949e', lineHeight: 1.5 };
export const bodyTextStyle: CSSProperties = { fontSize: '13px', color: '#c9d1d9', lineHeight: 1.5, margin: 0 };
export const errStyle: CSSProperties = { fontSize: '13px', color: '#f85149' };
export const okStyle: CSSProperties = { fontSize: '13px', color: '#3fb950' };
export const noticeStyle: CSSProperties = { display: 'flex', flexDirection: 'column', gap: '8px', background: '#0d1117', border: '1px solid #d29922', borderRadius: '8px', padding: '12px' };
export const checkStyle: CSSProperties = { display: 'flex', gap: '8px', alignItems: 'flex-start', fontSize: '13px', color: '#c9d1d9' };
export const badgeStyle: CSSProperties = { fontSize: '11px', padding: '1px 8px', borderRadius: '10px', border: '1px solid #30363d', color: '#8b949e' };

export function formatTime(epochMillis: string): string {
  const n = Number(epochMillis);
  if (!Number.isFinite(n) || n <= 0) return 'unknown';
  return new Date(n).toLocaleString();
}
