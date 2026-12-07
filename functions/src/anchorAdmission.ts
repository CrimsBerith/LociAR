import { db, Timestamp } from './core';

/**
 * Pure anchor checks and the post quota/density admission used by createPost. Kept apart from
 * anchors.ts so a createPost cold start does not load the ARCore management client
 * (anchorQueue → arcoreManagement → google-auth-library), which only delete paths need.
 */

export type AnchorRecord = { owner_luid?: unknown; post_id?: unknown; state?: unknown } | undefined;

/** Pure check used by createPost: record exists, belongs to the caller and is still unbound. */
export function anchorBindError(record: AnchorRecord, luid: string): string | null {
  if (!record) return 'Cloud anchor is not registered';
  if (record.owner_luid !== luid) return 'Cloud anchor belongs to another user';
  if (record.state === 'deleting' || record.state === 'deleted') return 'Cloud anchor is being reclaimed';
  if (record.post_id != null) return 'Cloud anchor is already in use';
  return null;
}

/** Pure check used by delete paths: the anchor record must be bound to this very post. */
export function anchorDeletable(record: AnchorRecord, postId: string): boolean {
  return Boolean(record) && record!.post_id === postId;
}

export const HOURLY_POST_LIMIT = 10;
export const DAILY_POST_LIMIT = 50;

export function quotaDecision(hourly: number, daily: number): 'ok' | 'limited' {
  return hourly >= HOURLY_POST_LIMIT || daily >= DAILY_POST_LIMIT ? 'limited' : 'ok';
}

export const MAX_POSTS_NEARBY = 5;
/** Location notes may crowd a spot (dense spots open on site); this is only an abuse ceiling. */
export const MAX_NOTES_NEARBY = 200;

export type PostAdmission = { ok: boolean; reason: 'rate' | 'density' | null; flag: boolean; hourly: number; daily: number; density: number };

export const postQuotaRefs = (luid: string, nowMs: number) => ({
  hourRef: db.collection('post_quota').doc(`${luid}_h${Math.floor(nowMs / 3_600_000)}`),
  dayRef: db.collection('post_quota').doc(`${luid}_d${Math.floor(nowMs / 86_400_000)}`),
});

/**
 * Admission must be called from the transaction that creates the post, after reading its
 * identity, anchor and spatial locks. Both quota increments then commit with the insert;
 * failed/replayed inserts never reserve a slot and never need a compensating refund.
 * Rejections flag at most once per caller, hour and reason.
 */
export async function admitPost(
  tx: FirebaseFirestore.Transaction,
  luid: string,
  nowMs: number,
  countNearby: () => Promise<number>,
  maxNearby = MAX_POSTS_NEARBY,
  /** The hour and day quota documents when the caller already read them in its first batch. */
  quota?: [FirebaseFirestore.DocumentSnapshot, FirebaseFirestore.DocumentSnapshot],
): Promise<PostAdmission> {
  const { hourRef, dayRef } = postQuotaRefs(luid, nowMs);
  const [h, d] = quota ?? await Promise.all([tx.get(hourRef), tx.get(dayRef)]);
  const hourly = Number(h.data()?.count ?? 0);
  const daily = Number(d.data()?.count ?? 0);
  const hourExpiry = Timestamp.fromMillis(nowMs + 2 * 3_600_000);
  if (quotaDecision(hourly, daily) === 'limited') {
    const flag = h.data()?.flagged !== true;
    if (flag) tx.set(hourRef, { owner_luid: luid, count: hourly, flagged: true, expires_at: hourExpiry }, { merge: true });
    return { ok: false, reason: 'rate', flag, hourly, daily, density: 0 };
  }
  const density = await countNearby();
  if (density >= maxNearby) {
    const flag = h.data()?.density_flagged !== true;
    if (flag) tx.set(hourRef, { owner_luid: luid, count: hourly, density_flagged: true, expires_at: hourExpiry }, { merge: true });
    return { ok: false, reason: 'density', flag, hourly, daily, density };
  }
  tx.set(hourRef, { owner_luid: luid, count: hourly + 1, expires_at: hourExpiry }, { merge: true });
  tx.set(dayRef, { owner_luid: luid, count: daily + 1, expires_at: Timestamp.fromMillis(nowMs + 2 * 86_400_000) }, { merge: true });
  return { ok: true, reason: null, flag: false, hourly: hourly + 1, daily: daily + 1, density };
}
