import { db, logger, Timestamp } from './core';
import { postAvatarURL } from './profileGuard';

const FANOUT_PAGE = 500;
/** One avatar rewrite of a user's posts per this window; later changes wait for the quarter-hour task. */
export const AVATAR_FANOUT_COOLDOWN_MS = 10 * 60_000;
const RECORD_TTL_MS = 30 * 86_400_000;

/** Rewrites one denormalised field on every doc of a query, one page at a time (bounded memory). */
export async function fanOut(collection: string, ownerField: string, luid: string, field: string, value: unknown): Promise<number> {
  let total = 0;
  let last: FirebaseFirestore.QueryDocumentSnapshot | undefined;
  for (;;) {
    let query = db.collection(collection).where(ownerField, '==', luid).orderBy('__name__').limit(FANOUT_PAGE);
    if (last) query = query.startAfter(last);
    const page = await query.get();
    if (page.empty) return total;
    const batch = db.batch();
    let changed = 0;
    page.docs.forEach((d) => {
      if (collection === 'posts' && d.get('is_anonymous') === true) return;
      if (d.get(field) !== value) { batch.update(d.ref, { [field]: value }); changed++; }
    });
    if (changed) await batch.commit();
    total += page.size;
    last = page.docs[page.size - 1];
    if (page.size < FANOUT_PAGE) return total;
  }
}

const fanoutRef = (luid: string) => db.collection('profile_fanouts').doc(luid);

/**
 * Claims this user's avatar rewrite. Profile photo and preset changes are client writes with no
 * rate limit, and each rewrite reads every post of the author, so rapid changes inside the cooldown
 * only mark the record pending; `drainAvatarFanouts` then applies the latest avatar once.
 */
export async function claimAvatarFanout(luid: string, nowMs = Date.now()): Promise<boolean> {
  const ref = fanoutRef(luid);
  return db.runTransaction(async (tx) => {
    const record = await tx.get(ref);
    const last = record.get('last_at');
    const recent = last instanceof Timestamp && nowMs - last.toMillis() < AVATAR_FANOUT_COOLDOWN_MS;
    const expires_at = Timestamp.fromMillis(nowMs + RECORD_TTL_MS);
    if (recent) {
      tx.set(ref, { owner_luid: luid, pending: true, expires_at }, { merge: true });
      return false;
    }
    tx.set(ref, { owner_luid: luid, pending: false, last_at: Timestamp.fromMillis(nowMs), expires_at }, { merge: true });
    return true;
  });
}

/** Applies the current avatar of users whose rewrite waited for the cooldown (quarter-hour task). */
export async function drainAvatarFanouts(nowMs = Date.now(), limit = 50): Promise<{ applied: number; waiting: number; failed: number }> {
  const pending = await db.collection('profile_fanouts').where('pending', '==', true).limit(limit).get();
  let applied = 0;
  let waiting = 0;
  let failed = 0;
  for (const record of pending.docs) {
    const luid = record.id;
    if (!(await claimAvatarFanout(luid, nowMs))) { waiting++; continue; }
    try {
      const profile = await db.collection('profiles').doc(luid).get();
      if (!profile.exists || profile.get('deleted_at')) continue;
      await fanOut('posts', 'creator_id', luid, 'creator_avatar_url', postAvatarURL(profile.data()));
      applied++;
    } catch (error) {
      // Keep the change for the next run instead of losing it with the claim.
      await fanoutRef(luid).set({ pending: true }, { merge: true });
      failed++;
      logger.warn('avatar_fanout_failed', { code: (error as { code?: unknown }).code ?? 'unknown' });
    }
  }
  if (applied || waiting || failed) logger.info('avatar_fanout_drain', { applied, waiting, failed });
  return { applied, waiting, failed };
}
