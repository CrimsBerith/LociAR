import { onCall } from 'firebase-functions/v2/https';
import { assertServiceEnabled, db, CALLABLE_MAX_INSTANCES, ENFORCE_APP_CHECK, FieldValue, HttpsError, isWarmup, requireCaller, Timestamp, warmInstance } from './core';
import { anchorDeletable } from './anchorAdmission';
import { reasonError, withContentionGuard } from './errors';
import { deleteAnchorOrQueue, anchorDeletionRef } from './anchorQueue';
import { requireActiveAccount } from './profileGuard';
import { mayPublishAnonymously } from './anonymous';

/** Same alphabet as placement.ts CLOUD_ANCHOR_ID. */
export const CLOUD_ANCHOR_ID_PATTERN = /^[A-Za-z0-9_-]{8,128}$/;
export const MAX_ANCHORS_PER_DAY = 100;
/** Unbound ownership records expire (Firestore TTL on expires_at); createPost clears the field. */
export const UNBOUND_ANCHOR_TTL_DAYS = 30;
const DAY_MS = 86_400_000;

/**
 * Ownership records for hosted Cloud Anchors: `cloud_anchors/{id} = {owner_luid, post_id, ...}`.
 * Written only through the Admin SDK (clients are default-denied by firestore.rules). createPost
 * binds an anchor to exactly one post of its owner, and every delete path refuses an anchor that
 * is not bound to the post being deleted, so a leaked anchor id cannot be used to take over or
 * delete someone else's anchor.
 */
export const registerCloudAnchor = onCall({ enforceAppCheck: ENFORCE_APP_CHECK, maxInstances: CALLABLE_MAX_INSTANCES, timeoutSeconds: 30 }, async (request) => {
  const caller = requireCaller(request);
  if (isWarmup(request)) return warmInstance();
  await assertServiceEnabled('register_anchor');
  if (!mayPublishAnonymously(caller)) {
    throw reasonError('permission-denied', 'A verified Apple or email identity is required', 'identity_unverified');
  }
  const id = (request.data as { cloudAnchorId?: unknown })?.cloudAnchorId;
  if (typeof id !== 'string' || !CLOUD_ANCHOR_ID_PATTERN.test(id)) throw new HttpsError('invalid-argument', 'Invalid cloud anchor');
  const ref = db.collection('cloud_anchors').doc(id);
  const now = Date.now();
  // Daily registration quota, counted in the same transaction as the create so parallel calls
  // cannot exceed it. Idempotent re-registration by the owner does not consume a slot.
  const quotaRef = db.collection('anchor_quota').doc(`${caller.luid}_d${Math.floor(now / DAY_MS)}`);
  const limited = await withContentionGuard(() => db.runTransaction(async (tx) => {
    // Account fence and the three anchor documents in one parallel round trip.
    const [, [snap, quota, deletion]] = await Promise.all([
      requireActiveAccount(tx, caller.luid),
      tx.getAll(ref, quotaRef, anchorDeletionRef(id)),
    ]);
    if (deletion.exists || snap.get('state') === 'deleting' || snap.get('state') === 'deleted') throw new HttpsError('failed-precondition', 'Cloud anchor is being reclaimed');
    if (snap.exists) {
      // Idempotent for the owner; never re-assign an id that someone else registered.
      if (snap.data()!.owner_luid !== caller.luid) throw new HttpsError('already-exists', 'Cloud anchor is already registered');
      return false;
    }
    const count = Number(quota.data()?.count ?? 0);
    if (count >= MAX_ANCHORS_PER_DAY) return true;
    tx.set(quotaRef, { owner_luid: caller.luid, count: count + 1, expires_at: Timestamp.fromMillis(now + 2 * DAY_MS) }, { merge: true });
    tx.create(ref, {
      owner_luid: caller.luid,
      post_id: null,
      created_at: FieldValue.serverTimestamp(),
      expires_at: Timestamp.fromMillis(now + UNBOUND_ANCHOR_TTL_DAYS * DAY_MS),
    });
    return false;
  }));
  if (limited) throw reasonError('resource-exhausted', 'Cloud anchor limit reached', 'rate_limited');
  return { registered: true };
});

export {
  admitPost, anchorBindError, anchorDeletable, DAILY_POST_LIMIT, HOURLY_POST_LIMIT, MAX_NOTES_NEARBY, MAX_POSTS_NEARBY,
  quotaDecision, type AnchorRecord, type PostAdmission,
} from './anchorAdmission';

/** Deletes the hosted anchor only when its ownership record is bound to `postId`. */
export async function deleteAnchorOfPost(anchorId: unknown, postId: string): Promise<boolean> {
  if (typeof anchorId !== 'string' || !anchorId) return false;
  const ref = db.collection('cloud_anchors').doc(anchorId);
  const claimed = await claimAnchorDeletion(anchorId, postId);
  if (!claimed) return false;
  const deleted = await deleteAnchorOrQueue(anchorId);
  if (deleted) await ref.set({ state: 'deleted', post_id: postId, deleted_at: FieldValue.serverTimestamp() }, { merge: true });
  return deleted;
}

/** Reclamation and publication contend on the same ownership document. The tombstone must
 * survive remote deletion and every retry, so the provider ID can never be re-bound. */
export async function claimAnchorDeletion(anchorId: string, postId: string | null): Promise<boolean> {
  const ref = db.collection('cloud_anchors').doc(anchorId);
  return await db.runTransaction(async tx => {
    const [record, queue] = await tx.getAll(ref, anchorDeletionRef(anchorId));
    const posts = await tx.get(db.collection('posts').where('cloud_anchor_id', '==', anchorId).limit(2));
    if (postId == null) {
      if (record.get('post_id') != null || !posts.empty) return false;
    } else if (!anchorDeletable(record.data(), postId)) return false;
    if (record.get('state') === 'deleted') return false;
    tx.set(ref, { state: 'deleting', post_id: postId, expires_at: FieldValue.delete(), deletion_claimed_at: FieldValue.serverTimestamp() }, { merge: true });
    if (!queue.exists) tx.create(queue.ref, { next_at: Timestamp.now(), attempts: 0, created_at: FieldValue.serverTimestamp() });
    return true;
  });
}
