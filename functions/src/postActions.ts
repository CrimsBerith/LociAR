import { onCall } from 'firebase-functions/v2/https';
import { db, CALLABLE_MAX_INSTANCES, deleteStoragePrefix, ENFORCE_APP_CHECK, FieldValue, HttpsError, isUUID, requireCaller, Timestamp } from './core';
import { deleteAnchorOfPost } from './anchors';
import { assertAccountNotDeleting, requireActiveAccount } from './profileGuard';
import { contentBlocked } from './anonymousAccess';
import { campaignOffer } from './campaigns';

/*
 * Post deletion and view counting. Kept out of posts.ts so createPost and createPlaceNote cold starts
 * do not load the campaign, anonymous-access and ARCore management modules these two need.
 */

export const deleteOwnPost = onCall({ enforceAppCheck: ENFORCE_APP_CHECK, maxInstances: CALLABLE_MAX_INSTANCES }, async (request) => {
  const caller = requireCaller(request);
  const postId = (request.data as { postId?: unknown })?.postId;
  if (!isUUID(postId)) throw new HttpsError('invalid-argument', 'Invalid post ID');
  const ref = db.collection('posts').doc(postId.toLowerCase());
  let cloudAnchorId: string | null = null;
  const removed = await db.runTransaction(async (tx) => {
    await assertAccountNotDeleting(tx, caller.luid);
    const snap = await tx.get(ref);
    if (!snap.exists) return false;
    const post = snap.data()!;
    if (post.creator_id !== caller.luid || post.deleted_at) return false;
    if (!['active', 'pending_review', 'flagged', 'draft'].includes(post.status)) return false;
    cloudAnchorId = typeof post.cloud_anchor_id === 'string' ? post.cloud_anchor_id : null;
    tx.set(db.collection('storage_reclamations').doc(postId.toLowerCase()), { creator_id: caller.luid, state: 'removed', public_readable: false }, { merge: true });
    tx.update(ref, { status: 'removed', deleted_at: FieldValue.serverTimestamp(), updated_at: FieldValue.serverTimestamp(),
      // A deleted note leaves the push_state == 'approved' candidate set read on every region refresh.
      ...(post.push_state === 'approved' ? { push_state: 'revoked', push_revoked_by: 'system:author_delete' } : {}) });
    return true;
  });
  if (removed) {
    await deleteStoragePrefix(`${caller.luid}/${postId.toLowerCase()}/`);
    await deleteAnchorOfPost(cloudAnchorId, postId.toLowerCase());
  }
  return { removed };
});

export const recordPostView = onCall({ enforceAppCheck: ENFORCE_APP_CHECK, maxInstances: CALLABLE_MAX_INSTANCES }, async (request) => {
  const caller = requireCaller(request);
  const postId = (request.data as { postId?: unknown })?.postId;
  if (!isUUID(postId)) throw new HttpsError('invalid-argument', 'Invalid post ID');
  const id = postId.toLowerCase();
  const postRef = db.collection('posts').doc(id);
  const day = new Date().toISOString().slice(0, 10);
  const receiptRef = db.collection('post_view_receipts').doc(`${id}_${caller.luid}_${day}`);

  return db.runTransaction(async (tx) => {
    // Same account fences as the read path (readablePost / readPublicContent): a suspended, deleted or
    // deleting viewer cannot move counters, and neither can views of a suspended author's post.
    await requireActiveAccount(tx, caller.luid);
    const snap = await tx.get(postRef);
    if (!snap.exists) {
      const offer = await campaignOffer(tx, caller.luid, id);
      if (!offer) throw new HttpsError('permission-denied', 'post_not_viewable');
      const campaign = await tx.get(db.collection('campaigns').doc(id));
      const campaignReceipt = await tx.get(db.collection('campaign_view_receipts').doc(`${id}_${caller.luid}_${day}`));
      const views = Number(campaign.get('views_count') ?? 0);
      if (campaignReceipt.exists) return { views };
      tx.create(campaignReceipt.ref, { owner_luid: caller.luid, campaign_id: id, created_at: FieldValue.serverTimestamp(), expires_at: Timestamp.fromMillis(Date.now() + 30 * 86_400_000) });
      tx.update(campaign.ref, { views_count: FieldValue.increment(1) });
      return { views: views + 1 };
    }
    const post = snap.data()!;
    await requireActiveAccount(tx, String(post.creator_id));
    const viewable = post.creator_id === caller.luid
      || (post.status === 'active' && post.visibility === 'public' && post.age_rating !== '18_plus' && !post.deleted_at);
    if (!viewable) throw new HttpsError('permission-denied', 'post_not_viewable');
    if (await contentBlocked(caller.luid, post, tx)) throw new HttpsError('permission-denied', 'post_not_viewable');
    const current = Number(post.views_count ?? 0);
    // An author opening their own post is not an audience view: no receipt, no counter change.
    if (post.creator_id === caller.luid) return { views: current };
    const receipt = await tx.get(receiptRef);
    if (receipt.exists) return { views: current };
    tx.create(receiptRef, { post_id: id, user_id: caller.luid, viewed_on: day, created_at: FieldValue.serverTimestamp(), expires_at: Timestamp.fromMillis(Date.now() + 30 * 86_400_000) });
    tx.update(postRef, {
      views_count: FieldValue.increment(1),
      engagement_score: FieldValue.increment(1),
    });
    return { views: current + 1 };
  });
});
