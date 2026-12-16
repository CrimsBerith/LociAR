import { onDocumentCreated, onDocumentDeleted } from 'firebase-functions/v2/firestore';
import { FieldPath } from 'firebase-admin/firestore';
import { db, FieldValue, logger, Timestamp } from './core';
import { COMMENT_LIMITS, nextCommentQuota, type CommentQuota } from './limits';
import { isAccountDeleting } from './profileGuard';

export { COMMENT_LIMITS };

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

/** Count aggregations cost one read per 1,000 index entries, whatever the result. */
async function countOf(query: FirebaseFirestore.Query): Promise<number> {
  return (await query.count().get()).data().count;
}

/**
 * Removes the new document when its owner holds more than `max` and it is not among the owner's
 * first `max` by (created_at, id). Documents that land together at the limit therefore keep the
 * earliest ones instead of each trigger seeing "over" and removing every one of them. Fails open
 * on count errors; without a usable created_at the new document is the one removed.
 */
async function trimOverLimit(snap: FirebaseFirestore.QueryDocumentSnapshot, owned: FirebaseFirestore.Query, max: number, kind: string) {
  let count: number;
  try { count = await countOf(owned); } catch (error) {
    logger.warn('quota_count_failed', { kind, code: (error as { code?: unknown })?.code ?? null });
    return;
  }
  if (count <= max) return;
  const createdAt = snap.get('created_at');
  if (createdAt instanceof Timestamp) {
    try {
      const [earlier, tied] = await Promise.all([
        countOf(owned.where('created_at', '<', createdAt)),
        countOf(owned.where('created_at', '==', createdAt).where(FieldPath.documentId(), '<', snap.id)),
      ]);
      if (earlier + tied < max) return;
    } catch (error) {
      logger.warn('quota_rank_failed', { kind, code: (error as { code?: unknown })?.code ?? null });
    }
  }
  await snap.ref.delete();
  logger.warn('quota_exceeded', { kind, count, max });
}

/**
 * Counts a new comment in its author's server-only ledger (`comment_quota/{luid}`, owner-readable so
 * the app can say why before writing) and removes it when a limit is reached. The ledger is never
 * decremented, so deleting and rewriting a comment still counts, and one transaction per author
 * serialises comments that arrive together at the limit. A receipt keeps redeliveries from counting
 * twice. Returns whether the trigger should go on with the comment.
 */
export async function admitComment(
  snap: { id: string; ref: FirebaseFirestore.DocumentReference; createTime?: FirebaseFirestore.Timestamp },
  comment: FirebaseFirestore.DocumentData,
  nowMs = Date.now(),
): Promise<boolean> {
  const userId = comment.user_id;
  if (comment.admin_restored === true || typeof userId !== 'string' || !userId) return true;
  const receiptRef = db.collection('trigger_receipts').doc(`comment_quota_${snap.id}`);
  const ledgerRef = db.collection('comment_quota').doc(userId);
  const profileRef = db.collection('profiles').doc(userId);
  const decision = await db.runTransaction(async tx => {
    const [receipt, current, profile, ledger] = await tx.getAll(receiptRef, snap.ref, profileRef, ledgerRef);
    if (receipt.exists) return receipt.get('allowed') !== false;
    // Managed content identities are exempt; a deleting account leaves no new ledger behind.
    if (profile.get('admin_managed') === true || await isAccountDeleting(tx, userId)) return true;
    const { allowed, next } = nextCommentQuota(ledger.data() as CommentQuota | undefined, nowMs);
    if (allowed) {
      tx.set(ledgerRef, { owner_luid: userId, ...next, updated_at: FieldValue.serverTimestamp(),
        expires_at: Timestamp.fromMillis(nowMs + 2 * COMMENT_LIMITS.day.windowMs) });
    } else if (current.exists && (!snap.createTime || snap.createTime.isEqual(current.createTime!))) {
      tx.delete(current.ref);
    }
    tx.create(receiptRef, { allowed, created_at: FieldValue.serverTimestamp(), expires_at: Timestamp.fromMillis(nowMs + 7 * 86_400_000) });
    return allowed;
  });
  if (!decision) logger.warn('comment_rate_limited');
  return decision;
}

export const onUserBlockCreated = onDocumentCreated({ document: 'user_blocks/{id}', retry: true }, async event => {
  const snap = event.data;
  const blocker = snap?.get('blocker_id');
  if (!snap || typeof blocker !== 'string') return;
  await trimOverLimit(snap, db.collection('user_blocks').where('blocker_id', '==', blocker), MAX_USER_BLOCKS, 'user_block');
});

export const onCollectionCreated = onDocumentCreated({ document: 'collections/{id}', retry: true }, async event => {
  const snap = event.data;
  const owner = snap?.get('owner_id');
  if (!snap || typeof owner !== 'string') return;
  await trimOverLimit(snap, db.collection('collections').where('owner_id', '==', owner), MAX_COLLECTIONS, 'collection');
});

export const onCollectionItemCreated = onDocumentCreated({ document: 'collection_items/{id}', retry: true }, async event => {
  const snap = event.data;
  const owner = snap?.get('owner_id');
  if (!snap || typeof owner !== 'string') return;
  await trimOverLimit(snap, db.collection('collection_items').where('owner_id', '==', owner), MAX_COLLECTION_ITEMS, 'collection_item');
});

/** Removes a deleted collection's items (owner-only rows) so they stop counting toward the item limit. */
export async function deleteCollectionItems(collectionId: string, owner: string, pageSize = 400): Promise<number> {
  let removed = 0;
  for (;;) {
    const page = await db.collection('collection_items').where('collection_id', '==', collectionId)
      .where('owner_id', '==', owner).limit(pageSize).get();
    if (page.empty) return removed;
    const batch = db.batch();
    page.docs.forEach(doc => batch.delete(doc.ref));
    await batch.commit();
    removed += page.size;
    if (page.size < pageSize) return removed;
  }
}

export const onCollectionDeleted = onDocumentDeleted({ document: 'collections/{id}', retry: true }, async event => {
  const owner = event.data?.get('owner_id');
  if (typeof owner !== 'string') return;
  await deleteCollectionItems(event.params.id, owner);
});
