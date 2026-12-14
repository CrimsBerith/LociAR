import { onDocumentCreated } from 'firebase-functions/v2/firestore';
import { db, logger, Timestamp } from './core';

/**
 * Size limits on documents that clients create directly through rules (owner request, 14 Dec 2026).
 * Rules cannot count, so a create past a limit is removed by its trigger right after it lands. The
 * limits sit far above ordinary use: they bound what one account can make every read pay for
 * (blocks are read on most readPublicContent calls) or store, not normal behaviour.
 */
/** Equal to the Blocked accounts list size, so every block stays visible and can be undone there. */
export const MAX_USER_BLOCKS = 200;
export const MAX_COLLECTIONS = 100;
export const MAX_COLLECTION_ITEMS = 2_000;
/** Comments per author: a burst window and a daily ceiling. */
export const COMMENT_LIMITS: readonly { windowMs: number; max: number }[] = [
  { windowMs: 60_000, max: 10 },
  { windowMs: 86_400_000, max: 200 },
];

/** Count aggregations cost one read per 1,000 index entries, whatever the result. */
async function countOf(query: FirebaseFirestore.Query): Promise<number> {
  return (await query.count().get()).data().count;
}

/** Removes the new document when its owner already holds more than `max`. Fails open on read errors. */
async function trimOverLimit(ref: FirebaseFirestore.DocumentReference, query: FirebaseFirestore.Query, max: number, kind: string) {
  let count: number;
  try { count = await countOf(query); } catch (error) {
    logger.warn('quota_count_failed', { kind, code: (error as { code?: unknown })?.code ?? null });
    return;
  }
  if (count <= max) return;
  await ref.delete();
  logger.warn('quota_exceeded', { kind, count, max });
}

/** True when the author has gone past a comment limit. Counts only; fails open while the index builds. */
export async function commentRateExceeded(userId: unknown, nowMs = Date.now()): Promise<boolean> {
  if (typeof userId !== 'string' || !userId) return false;
  try {
    for (const { windowMs, max } of COMMENT_LIMITS) {
      const recent = db.collection('comments').where('user_id', '==', userId)
        .where('created_at', '>=', Timestamp.fromMillis(nowMs - windowMs));
      if (await countOf(recent) > max) return true;
    }
  } catch (error) {
    logger.warn('quota_count_failed', { kind: 'comment', code: (error as { code?: unknown })?.code ?? null });
  }
  return false;
}

export const onUserBlockCreated = onDocumentCreated({ document: 'user_blocks/{id}', retry: true }, async event => {
  const snap = event.data;
  const blocker = snap?.get('blocker_id');
  if (!snap || typeof blocker !== 'string') return;
  await trimOverLimit(snap.ref, db.collection('user_blocks').where('blocker_id', '==', blocker), MAX_USER_BLOCKS, 'user_block');
});

export const onCollectionCreated = onDocumentCreated({ document: 'collections/{id}', retry: true }, async event => {
  const snap = event.data;
  const owner = snap?.get('owner_id');
  if (!snap || typeof owner !== 'string') return;
  await trimOverLimit(snap.ref, db.collection('collections').where('owner_id', '==', owner), MAX_COLLECTIONS, 'collection');
});

export const onCollectionItemCreated = onDocumentCreated({ document: 'collection_items/{id}', retry: true }, async event => {
  const snap = event.data;
  const owner = snap?.get('owner_id');
  if (!snap || typeof owner !== 'string') return;
  await trimOverLimit(snap.ref, db.collection('collection_items').where('owner_id', '==', owner), MAX_COLLECTION_ITEMS, 'collection_item');
});
