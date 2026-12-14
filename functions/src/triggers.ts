import { forEachSequential } from './async';
import { onDocumentCreated, onDocumentDeleted, onDocumentUpdated, onDocumentWritten } from 'firebase-functions/v2/firestore';
import { createHash, randomUUID } from 'node:crypto';
import { isDeepStrictEqual } from 'node:util';
import { analyticsEventDoc, bucket, db, FieldValue, logger, Timestamp, TRIGGER_MAX_INSTANCES } from './core';
import { applyCountersOnce, isPublicActive } from './counters';
import { isAccountDeleting, postAvatarURL } from './profileGuard';
import { anyBlocked, containsBlockedTerm } from './moderation';
import { schedulePurgeOnStatusChange } from './cleanup';
import { getMessaging } from 'firebase-admin/messaging';
import { deliverPostApprovedPush } from './push';
import { autoApproveNote, indexNotificationLike } from './noteAutomation';
import { authorFenced, syncAuthorMapCells } from './mapCells';
import { claimAvatarFanout, fanOut } from './profileFanout';
import { MEMORY_LIMITS_ENABLED, WindowLimiter } from './memoryLimits';
import { commentRateExceeded } from './quotas';

/**
 * `stableId` makes repeat actions (unlike → like, follow → unfollow → follow) and trigger
 * redeliveries retain one activity instead of stacking new ones. `read_at` is kept.
 */
async function emitActivity(kind: 'like' | 'comment' | 'follow', actorId: string, recipientId: string | null, postId: string | null, body: string, stableId?: string) {
  if (!recipientId || actorId === recipientId) return;
  // Comment ids stay on the comment document. Like and follow stable ids are dedup
  // material only: the client receives act_ + UUID, never a hash of public luids.
  const commentId = stableId?.startsWith('comment_') ? stableId : undefined;
  const dedupMaterial = commentId ? undefined : stableId;
  const publicId = commentId ?? `act_${randomUUID()}`;
  const ref = db.collection('activity_events').doc(publicId);
  const keyRef = dedupMaterial
    ? db.collection('activity_keys').doc(createHash('sha256').update(dedupMaterial).digest('hex'))
    : null;
  await db.runTransaction(async tx => {
    const [activity, actorDeleting, recipientDeleting, key] = await Promise.all([
      tx.get(ref),
      isAccountDeleting(tx, actorId),
      isAccountDeleting(tx, recipientId),
      keyRef ? tx.get(keyRef) : Promise.resolve(null),
    ]);
    if (activity.exists || actorDeleting || recipientDeleting || key?.exists) return;
    tx.create(ref, {
      id: publicId,
      kind,
      actor_id: actorId,
      anonymous: kind === 'like',
      recipient_id: recipientId,
      post_id: postId,
      body,
      read_at: null,
      created_at: FieldValue.serverTimestamp(),
      expires_at: Timestamp.fromMillis(Date.now() + 180 * 86_400_000),
    });
    // The dedup key lives exactly as long as the event it guards (TTL on expires_at).
    if (keyRef) tx.create(keyRef, { event_id: publicId, created_at: FieldValue.serverTimestamp(),
      expires_at: Timestamp.fromMillis(Date.now() + 180 * 86_400_000) });
  });
}

async function postCreator(postId: string): Promise<string | null> {
  const snap = await db.collection('posts').doc(postId).get();
  const creator = snap.data()?.creator_id;
  return typeof creator === 'string' ? creator : null;
}

/**
 * Likes, saves and follows are client writes that rules cannot rate-limit, and each delivery recounts
 * and may notify. A user toggling faster than this on one instance has the extra deliveries skipped:
 * no write is spent on the guard, and the next delivery or the nightly counter repair recounts.
 */
const socialEdgeLimiter = new WindowLimiter(60, 60_000, 50_000);
function socialBurst(luid: unknown, kind: string): boolean {
  if (!MEMORY_LIMITS_ENABLED || typeof luid !== 'string' || socialEdgeLimiter.allow(luid)) return false;
  logger.warn('social_edge_burst', { kind });
  return true;
}

export const onLikeCreated = onDocumentCreated({ document: 'likes/{id}', retry: true, maxInstances: TRIGGER_MAX_INSTANCES }, async (event) => {
  const like = event.data?.data();
  if (!like || socialBurst(like.user_id, 'like')) return;
  await applyCountersOnce(event.id, [{ path: `posts/${like.post_id}`, fields: ['likes_count'] }]);
  const post = await db.collection('posts').doc(like.post_id).get();
  if (post.get('note_kind') === 'location' && (post.get('push_state') ?? 'none') === 'none' && isPublicActive(post.data())) {
    const ref = event.data?.ref ?? db.collection('likes').doc(`${like.post_id}_${like.user_id}`);
    await indexNotificationLike(ref);
    // Run after indexing even if a concurrent recount already wrote the same likes_count.
    await autoApproveNote(like.post_id);
  }
  const activityId = createHash('sha256').update(`like_${like.post_id}_${like.user_id}`).digest('hex');
  await emitActivity('like', like.user_id, typeof post.get('creator_id') === 'string' ? post.get('creator_id') : null, like.post_id, 'Postunu beğendi.', activityId);
});

export const onLikeDeleted = onDocumentDeleted({ document: 'likes/{id}', retry: true, maxInstances: TRIGGER_MAX_INSTANCES }, async (event) => {
  const like = event.data?.data();
  if (!like || socialBurst(like.user_id, 'unlike')) return;
  await applyCountersOnce(event.id, [{ path: `posts/${like.post_id}`, fields: ['likes_count'] }]);
});

export const onCommentCreated = onDocumentCreated({ document: 'comments/{id}', retry: true, maxInstances: TRIGGER_MAX_INSTANCES }, async (event) => {
  const snap = event.data;
  const comment = snap?.data();
  if (!snap || !comment) return;
  // Rules cannot rate-limit comments: an author past the minute or daily limit has the new comment
  // removed before any counter, activity or moderation work. Managed content identities are exempt.
  if (comment.admin_restored !== true && await commentRateExceeded(comment.user_id)) {
    const removed = await db.runTransaction(async (tx) => {
      const [current, profile] = await Promise.all([tx.get(snap.ref), tx.get(db.collection('profiles').doc(String(comment.user_id)))]);
      if (!current.exists || current.get('admin_restored') === true || profile.get('admin_managed') === true
        || (snap.createTime && !snap.createTime.isEqual(current.createTime!))) return false;
      tx.delete(snap.ref);
      return true;
    });
    if (removed) { logger.warn('comment_rate_limited'); return; }
  }
  if (comment.admin_restored !== true && containsBlockedTerm(String(comment.text ?? ''))) {
    // Fixed ids keep redelivered events from writing a second flag or analytics event.
    const flagRef = db.collection('moderation_flags').doc(`comment_${snap.id}`);
    await db.runTransaction(async (tx) => {
      const [flag, current] = await Promise.all([tx.get(flagRef), tx.get(snap.ref)]);
      // An old filtered delivery must never remove a later moderator restoration.
      if (!current.exists || current.get('admin_restored') === true
        || current.get('text') !== comment.text || current.get('user_id') !== comment.user_id
        || current.get('post_id') !== comment.post_id
        || (snap.createTime && !snap.createTime.isEqual(current.createTime!))
        || await isAccountDeleting(tx, comment.user_id)) return;
      if (!flag.exists) {
        tx.create(flagRef, {
          post_id: comment.post_id ?? null, user_id: null, reason: 'comment_filtered', status: 'open', server_origin: 'comment_filter',
          metadata: { comment_id: snap.id, author_id: comment.user_id, text: String(comment.text).slice(0, 500) },
          created_at: FieldValue.serverTimestamp(),
        });
        tx.create(db.collection('analytics_events').doc(`comment_filtered_${snap.id}`),
          analyticsEventDoc({ userId: comment.user_id, postId: comment.post_id, name: 'comment_filtered' }));
      }
      tx.set(db.collection('moderation_originals').doc(flagRef.id), {
        target: 'comment', id: snap.id, post_id: comment.post_id, user_id: comment.user_id, text: String(comment.text),
        source_created_at: current.createTime, created_at: FieldValue.serverTimestamp(),
        expires_at: Timestamp.fromMillis(Date.now() + 90 * 86_400_000),
      });
      // Marker, moderation records and deletion commit together. Delete deliveries recount
      // current source rows, so this uncounted comment cannot decrement an unrelated count.
      tx.set(db.collection('filtered_comments').doc(snap.id), {
        post_id: comment.post_id ?? null, user_id: comment.user_id,
        created_at: FieldValue.serverTimestamp(), expires_at: Timestamp.fromMillis(Date.now() + 90 * 86_400_000),
      });
      tx.delete(snap.ref);
    });
    return;
  }
  // Read the live profile in the same transaction as the comment. A rename that
  // commits after this delivery started must not be overwritten with the old handle.
  await db.runTransaction(async (tx) => {
    if (await isAccountDeleting(tx, comment.user_id)) return;
    const [current, profile] = await Promise.all([
      tx.get(snap.ref),
      tx.get(db.collection('profiles').doc(comment.user_id)),
    ]);
    if (!current.exists) return;
    const handle = profile.exists ? String(profile.get('handle')) : 'loci';
    if (current.get('username') === handle) return;
    tx.update(current.ref, { username: handle });
  });
  await applyCountersOnce(event.id, [{ path: `posts/${comment.post_id}`, fields: ['comments_count'] }]);
  await emitActivity('comment', comment.user_id, await postCreator(comment.post_id), comment.post_id, 'Postuna yorum yaptı.', `comment_${snap.id}`);
});

export const onCommentDeleted = onDocumentDeleted({ document: 'comments/{id}', retry: true, maxInstances: TRIGGER_MAX_INSTANCES }, async (event) => {
  const comment = event.data?.data();
  if (!comment) return;
  const filtered = db.collection('filtered_comments').doc(event.params.id);
  await applyCountersOnce(event.id, [{ path: `posts/${comment.post_id}`, fields: ['comments_count'] }], filtered);
});

export const onSaveCreated = onDocumentCreated({ document: 'post_saves/{id}', retry: true, maxInstances: TRIGGER_MAX_INSTANCES }, async (event) => {
  const save = event.data?.data();
  if (save && !socialBurst(save.user_id, 'save')) await applyCountersOnce(event.id, [{ path: `posts/${save.post_id}`, fields: ['saves_count'] }]);
});

export const onSaveDeleted = onDocumentDeleted({ document: 'post_saves/{id}', retry: true, maxInstances: TRIGGER_MAX_INSTANCES }, async (event) => {
  const save = event.data?.data();
  if (save && !socialBurst(save.user_id, 'unsave')) await applyCountersOnce(event.id, [{ path: `posts/${save.post_id}`, fields: ['saves_count'] }]);
});

export const onFollowCreated = onDocumentCreated({ document: 'follows/{id}', retry: true, maxInstances: TRIGGER_MAX_INSTANCES }, async (event) => {
  const follow = event.data?.data();
  if (!follow || socialBurst(follow.follower_id, 'follow')) return;
  await applyCountersOnce(event.id, [
    { path: `profiles/${follow.follower_id}`, fields: ['following_count'] },
    { path: `profiles/${follow.following_id}`, fields: ['follower_count'] },
  ]);
  await emitActivity('follow', follow.follower_id, follow.following_id, null, 'Seni takip etmeye başladı.', `follow_${follow.follower_id}_${follow.following_id}`);
});

export const onFollowDeleted = onDocumentDeleted({ document: 'follows/{id}', retry: true, maxInstances: TRIGGER_MAX_INSTANCES }, async (event) => {
  const follow = event.data?.data();
  if (!follow || socialBurst(follow.follower_id, 'unfollow')) return;
  await applyCountersOnce(event.id, [
    { path: `profiles/${follow.follower_id}`, fields: ['following_count'] },
    { path: `profiles/${follow.following_id}`, fields: ['follower_count'] },
  ]);
});

/**
 * Storage rules let a draft owner upload map files under the post folder until it is committed, but only
 * one is published. Remove the others once the post exists so a draft cannot leave unbounded geometry behind.
 * Runs here rather than in createPost so the publish response does not wait for a Storage list.
 * Best effort: the post is already live, and a later post deletion clears the whole folder anyway.
 */
async function pruneUnusedWorldMaps(luid: string, postId: string, keep: string | null): Promise<void> {
  try {
    const [files] = await bucket().getFiles({ prefix: `post-world-maps/${luid}/${postId}/`, autoPaginate: false, maxResults: 50 });
    await Promise.all(files.filter(file => file.name !== keep).map(file => file.delete({ ignoreNotFound: true })));
  } catch (error) {
    console.warn('world_map_prune_failed', { code: (error as { code?: unknown })?.code ?? 'unknown' });
  }
}

export const onPostWritten = onDocumentWritten({ document: 'posts/{postId}', retry: true, maxInstances: TRIGGER_MAX_INSTANCES }, async (event) => {
  const before = event.data?.before.data();
  const after = event.data?.after.data();
  // Counter-only writes (views, likes, comments, saves) change none of these fields: exit at once.
  if (before && after && before.status === after.status && before.visibility === after.visibility
    && before.age_rating === after.age_rating && Boolean(before.deleted_at) === Boolean(after.deleted_at)
    && before.creator_id === after.creator_id && before.is_anonymous === after.is_anonymous) return;
  // Pending/private posts cannot change the public count. Avoid locking the creator
  // profile for every draft, especially during a large account deletion.
  const publicCreator = (data: FirebaseFirestore.DocumentData | undefined): string | null =>
    isPublicActive(data) && data?.is_anonymous !== true && typeof data?.creator_id === 'string' ? data.creator_id : null;
  const previousCreator = publicCreator(before), nextCreator = publicCreator(after);
  if (previousCreator !== nextCreator) {
    const creators = [...new Set([previousCreator, nextCreator].filter((creator): creator is string => creator !== null))];
    if (creators.length > 0) await applyCountersOnce(event.id, creators.map((creator) => ({ path: `profiles/${creator}`, fields: ['public_post_count'] })));
  }
  // Location notes never carry a world map.
  if (!before && after && typeof after.creator_id === 'string' && after.note_kind !== 'location') {
    await pruneUnusedWorldMaps(after.creator_id, event.params.postId, typeof after.world_map_path === 'string' ? after.world_map_path : null);
  }
  if (after) {
    await db.runTransaction(async tx => {
      const current = await tx.get(db.collection('posts').doc(event.params.postId));
      const data = current.data();
      if (!data || typeof data.creator_id !== 'string' || await isAccountDeleting(tx, data.creator_id)) return;
      tx.set(db.collection('storage_reclamations').doc(current.id), { post_id: current.id, creator_id: data.creator_id, state: data.deleted_at ? 'removed' : 'committed',
        world_map_path: data.world_map_path ?? null, is_anonymous: data.is_anonymous === true, public_readable: isPublicActive(data) }, { merge: true });
    });
  }
  if (before?.status !== after?.status) await schedulePurgeOnStatusChange(event.params.postId, before, after);
  // Moderator approval: tell the author once. FCM has no emulator; a push failure never fails the trigger.
  if (before?.status === 'pending_review' && after?.status === 'active' && !after.deleted_at
    && process.env.FUNCTIONS_EMULATOR !== 'true') {
    await deliverPostApprovedPush(event.params.postId, message => getMessaging().send(message))
      .catch(error => console.warn('post_approved_push_failed', { code: (error as { code?: string }).code ?? 'unknown' }));
  }
});

/**
 * Keeps denormalised handles on posts and comments in sync with profile renames (paged; the
 * 30-day handle cooldown bounds how often this can run per user). Free-text profile fields
 * are screened here because Security Rules cannot run the blocklist.
 */
export const onProfileUpdated = onDocumentUpdated({ document: 'profiles/{luid}', retry: true, maxInstances: TRIGGER_MAX_INSTANCES, timeoutSeconds: 300 }, async (event) => {
  const before = event.data?.before.data();
  const after = event.data?.after.data();
  if (!before || !after) return;
  const counterFields = new Set(['follower_count', 'following_count', 'public_post_count']);
  const changed = [...new Set([...Object.keys(before), ...Object.keys(after)])]
    .filter(key => !isDeepStrictEqual(before[key], after[key]));
  // Any additional change, including status/moderation fields, keeps the fresh account path.
  if (changed.length > 0 && changed.every(key => counterFields.has(key)
    && Number.isSafeInteger(before[key]) && Number.isSafeInteger(after[key]))) return;
  const luid = event.params.luid;
  const active = await db.runTransaction(async (tx) => {
    const [profile, access, deleting] = await Promise.all([
      tx.get(db.collection('profiles').doc(luid)), tx.get(db.collection('account_access').doc(luid)), isAccountDeleting(tx, luid),
    ]);
    if (deleting || !profile.exists) return false;
    let state = profile.get('suspended') === true ? 'suspended' : 'active';
    if (profile.get('deleted_at')) state = 'deleting';
    if (access.get('state') !== state) tx.set(access.ref, { state });
    return true;
  });
  // Map index author fence, after the access fence above (which every read and write checks first):
  // suspension, restoration or deletion moves all of this author's posts in or out of the map index.
  if (authorFenced(before) !== authorFenced(after)) {
    const checked = await syncAuthorMapCells(luid);
    logger.info('map_cells_author_sync', { checked, fenced: authorFenced(after) });
  }
  if (!active) return;
  await forEachSequential(['bio', 'display_name'] as const, async (field) => {
    if (before[field] !== after[field] && anyBlocked([after[field]]) && after.moderation_approved_text?.[field] !== after[field]) {
      await db.runTransaction(async (tx) => {
        if (await isAccountDeleting(tx, luid)) return;
        const flag = db.collection('moderation_flags').doc('profile_' + createHash('sha256').update(`${event.id}:${luid}:${field}`).digest('hex'));
        const [existingFlag, current] = await tx.getAll(flag, db.collection('profiles').doc(luid));
        if (existingFlag.exists || !current.exists || current.get(field) !== after[field]) return;
        tx.create(flag, {
          post_id: null, user_id: luid, reason: 'profile_text_filtered', status: 'open', server_origin: 'profile_filter',
          metadata: { field, text: String(after[field]).slice(0, 300) }, created_at: FieldValue.serverTimestamp(),
        });
        tx.create(db.collection('moderation_originals').doc(flag.id), {
          target: 'profile', user_id: luid, field, text: String(after[field]), replacement: null,
          created_at: FieldValue.serverTimestamp(), expires_at: Timestamp.fromMillis(Date.now() + 90 * 86_400_000),
        });
        tx.update(current.ref, { [field]: null, updated_at: FieldValue.serverTimestamp() });
      });
    }
  });
  const handleChanged = before.handle !== after.handle;
  // A preset choice is an avatar too: posts show it through the same creator_avatar_url field.
  const avatarChanged = postAvatarURL(before) !== postAvatarURL(after);
  if (!handleChanged && !avatarChanged) return;
  const currentProfile = await db.collection('profiles').doc(luid).get();
  if (!currentProfile.exists || currentProfile.get('deleted_at')) return;
  if (handleChanged) {
    await fanOut('posts', 'creator_id', luid, 'creator_handle', currentProfile.get('handle'));
    await fanOut('comments', 'user_id', luid, 'username', currentProfile.get('handle'));
  }
  // Avatar rewrites are debounced per user (profileFanout.ts); a skipped change is applied by the quarter-hour task.
  if (avatarChanged && await claimAvatarFanout(luid)) {
    await fanOut('posts', 'creator_id', luid, 'creator_avatar_url', postAvatarURL(currentProfile.data()));
  }
});
