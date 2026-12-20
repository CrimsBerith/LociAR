import { forEachSequential, readPages } from './async';
import { randomUUID } from 'node:crypto';
import { auth, db, FieldValue, Timestamp, type Caller } from './core';
import { deleteAccountStorage } from './accountStorage';
import { claimAnchorDeletion, deleteAnchorOfPost } from './anchors';
import { deleteAnchorOrQueue } from './anchorQueue';
import { accountDeletionRef } from './profileGuard';
import { repairSpotCount, syncSpotMembership } from './denseSpots';
import { eraseSupportAccountLinks } from './supportLedger';

export const ACCOUNT_DELETION_LEASE_MS = 10 * 60_000;
const PAGE_SIZE = 300;
type DeletionJob = { uid?: string; status: 'pending' | 'done'; stage?: string; attempts?: number; lease_until?: Timestamp; repair_spot_ids?: string[] };

/** Fault-test I/O boundaries; these are never accepted from a callable's client payload. */
export type AccountDeletionDependencies = {
  commitBatch?: (batch: FirebaseFirestore.WriteBatch) => Promise<unknown>;
  deleteStorage?: (prefix: string) => Promise<number>;
  deleteAuthUser?: (uid: string) => Promise<void>;
  now?: () => number;
  budgetMs?: number;
  repairSpotCount?: (spotId: string) => Promise<void>;
};
export type DeletionOutcome = 'done' | 'pending' | 'busy';
class DeletionBudgetExceeded extends Error {}
class DeletionLeaseLost extends Error {}

/** Only invoked after fresh-auth validation and (for Apple) successful grant revocation. */
export async function acceptAccountDeletion(caller: Caller): Promise<void> {
  const jobRef = accountDeletionRef(caller.luid);
  const profileRef = db.collection('profiles').doc(caller.luid);
  await db.runTransaction(async tx => {
    const [job, profile] = await tx.getAll(jobRef, profileRef);
    if (job.exists) {
      tx.set(db.collection('account_access').doc(caller.luid), { state: job.get('status') === 'done' ? 'done' : 'deleting' });
      return;
    }
    tx.create(jobRef, {
      uid: caller.uid, status: 'pending', stage: 'firestore', attempts: 0,
      posts_removed: 0, storage_objects_removed: 0,
      apple_revoked: caller.isAppleUser, created_at: FieldValue.serverTimestamp(), next_at: Timestamp.now(),
    });
    if (profile.exists) tx.update(profileRef, { deleted_at: FieldValue.serverTimestamp() });
    tx.set(db.collection('account_access').doc(caller.luid), { state: 'deleting' });
  }, { maxAttempts: 10 });
}

/** All mutations are awaited. A failed batch cannot advance the cascade to Storage/Auth. */
export async function runAccountDeletion(luid: string, deps: AccountDeletionDependencies = {}): Promise<DeletionOutcome> {
  const now = deps.now ?? Date.now;
  const started = now();
  const budgetMs = deps.budgetMs ?? 240_000;
  const jobRef = accountDeletionRef(luid);
  const owner = randomUUID();
  const job = await db.runTransaction(async tx => {
    const snap = await tx.get(jobRef);
    if (!snap.exists) return null;
    const data = snap.data() as DeletionJob;
    if (data.status === 'done') return data;
    if (data.lease_until instanceof Timestamp && data.lease_until.toMillis() > now()) return null;
    const leaseUntil = Timestamp.fromMillis(now() + ACCOUNT_DELETION_LEASE_MS);
    tx.update(jobRef, {
      lease_owner: owner, lease_until: leaseUntil, next_at: leaseUntil,
      attempts: FieldValue.increment(1), updated_at: FieldValue.serverTimestamp(),
    });
    return data;
  });
  if (!job) return 'busy';
  if (job.status === 'done') return 'done';
  if (!job.uid) throw new Error('Account deletion job lacks an Auth identity');
  const checkBudget = () => { if (now() - started >= budgetMs) throw new DeletionBudgetExceeded(); };
  const commit = deps.commitBatch ?? (batch => batch.commit());
  const assertLease = async (tx: FirebaseFirestore.Transaction) => {
    const current = await tx.get(jobRef);
    if (!current.exists || current.get('lease_owner') !== owner) throw new DeletionLeaseLost();
  };
  const setStage = async (stage: string) => {
    checkBudget();
    await db.runTransaction(async tx => {
      await assertLease(tx);
      tx.update(jobRef, { stage, updated_at: FieldValue.serverTimestamp() });
    });
  };
  let hasPendingSpots = Boolean(job.repair_spot_ids?.length);
  const repairPendingSpots = async () => {
    if (!hasPendingSpots) return;
    const pending = await db.runTransaction(async tx => {
      const current = await tx.get(jobRef);
      if (current.get('lease_owner') !== owner) throw new DeletionLeaseLost();
      return [...new Set((current.get('repair_spot_ids') ?? []) as string[])];
    });
    for (const spot of pending) { checkBudget(); await (deps.repairSpotCount ?? repairSpotCount)(spot); }
    if (pending.length) await db.runTransaction(async tx => {
      await assertLease(tx);
      tx.update(jobRef, { repair_spot_ids: FieldValue.arrayRemove(...pending) });
    });
    hasPendingSpots = false;
  };
  const deletionPages = (query: FirebaseFirestore.Query, size = PAGE_SIZE) => readPages(async () => {
    checkBudget();
    const page = await query.limit(size).get();
    return { value: page, next: page.empty ? undefined : true };
  });
  const deleteQuery = async (query: FirebaseFirestore.Query) => {
    for await (const page of deletionPages(query)) {
      if (page.empty) return;
      const batch = db.batch();
      page.docs.forEach(doc => batch.delete(doc.ref));
      // BulkWriter.flush()/close() do not propagate every rejected per-operation promise.
      await commit(batch);
      if (page.size < PAGE_SIZE) return;
    }
  };
  const removeAuthoredPosts = async () => {
    for await (const posts of deletionPages(db.collection('posts').where('creator_id', '==', luid))) {
      if (posts.empty) break;
      await forEachSequential(posts.docs, async (post) => {
        checkBudget();
        await deleteAnchorOfPost(post.get('cloud_anchor_id'), post.id);
        await deleteQuery(db.collection('map_group_sessions').where('post_ids', 'array-contains', post.id));
        await forEachSequential(['likes', 'comments', 'post_saves', 'collection_items', 'filtered_comments', 'activity_events', 'place_note_notification_receipts', 'dense_spot_unlocks'], async (collection) => {
          await deleteQuery(db.collection(collection).where('post_id', '==', post.id));
        });
        await db.collection('media_purge_queue').doc(post.id).delete();
      });
      await db.runTransaction(async tx => {
        await assertLease(tx);
        const remaining = await tx.getAll(...posts.docs.map(post => post.ref));
        const existing = remaining.filter(post => post.exists);
        existing.forEach(post => tx.delete(post.ref));
        const spots = [...new Set(existing.map(post => post.get('spot_id')).filter((id): id is string => typeof id === 'string'))];
        if (spots.length) hasPendingSpots = true;
        // Preserve repair work atomically with hard deletion. A crash after membership cleanup
        // must not lose the only remaining reference to an inflated legacy spot count.
        tx.update(jobRef, { posts_removed: FieldValue.increment(existing.length),
          ...(spots.length ? { repair_spot_ids: FieldValue.arrayUnion(...spots) } : {}) });
      });
      await forEachSequential(posts.docs, async (post) => {
        if (typeof post.get('spot_id') !== 'string') return;
        checkBudget();
        await syncSpotMembership(post.id);
      });
      await repairPendingSpots();
    }
  };
  const settleSpotMemberships = async () => {
    for await (const members of deletionPages(db.collection('note_spot_members').where('owner_luid', '==', luid), 100)) {
      if (members.empty) break;
      const spots = [...new Set(members.docs.map(member => member.get('spot_id')).filter((id): id is string => typeof id === 'string'))];
      if (spots.length) {
        await db.runTransaction(async tx => {
          await assertLease(tx); tx.update(jobRef, { repair_spot_ids: FieldValue.arrayUnion(...spots) });
        });
        hasPendingSpots = true;
      }
      await forEachSequential(members.docs, async (member) => {
        checkBudget();
        await syncSpotMembership(member.id);
      });
      await repairPendingSpots();
    }
  };
  const eraseFirestore = async () => {
    await setStage('firestore');
    await repairPendingSpots();
    await removeAuthoredPosts();
    // Resume cleanup even if a worker died after deleting posts but before settling their spots.
    await settleSpotMemberships();
    await repairPendingSpots();
    await eraseSupportAccountLinks(luid);
    const byField: Array<[string, string]> = [
      ['likes', 'user_id'], ['comments', 'user_id'], ['post_saves', 'user_id'], ['filtered_comments', 'user_id'],
      ['follows', 'follower_id'], ['follows', 'following_id'],
      ['user_blocks', 'blocker_id'], ['user_blocks', 'blocked_id'],
      ['anonymous_blocks', 'blocker_id'], ['anonymous_blocks', 'blocked_id'],
      ['collection_items', 'owner_id'], ['collections', 'owner_id'],
      ['activity_events', 'recipient_id'], ['activity_events', 'actor_id'],
      ['post_view_receipts', 'user_id'], ['analytics_events', 'user_id'],
      ['user_data_preferences', 'owner_luid'], ['user_device_context', 'owner_luid'], ['user_locations', 'owner_luid'],
      ['campaign_targets', 'owner_luid'], ['campaign_departure_regions', 'owner_luid'], ['campaign_view_receipts', 'owner_luid'], ['brand_memberships', 'owner_luid'], ['brand_submission_quota', 'owner_luid'],
      ['place_note_notification_receipts', 'owner_luid'], ['dense_spot_unlocks', 'owner_luid'], ['map_group_sessions', 'owner_luid'], ['campaign_progress', 'owner_luid'], ['campaign_codes', 'owner_luid'], ['dense_spot_receipts', 'owner_luid'],
      ['admin_notification_jobs', 'owner_luid'], ['admin_notification_receipts', 'owner_luid'], ['promotion_push_quota', 'owner_luid'],
      ['brands', 'author_luid'], ['campaigns', 'author_luid'], ['campaigns', 'submitted_by'], ['campaign_locations', 'author_luid'],
      ['post_quota', 'owner_luid'], ['profile_fanouts', 'owner_luid'], ['anchor_quota', 'owner_luid'], ['arcore_token_quota', 'owner_luid'], ['gif_search_quota', 'owner_luid'],
      ['report_quota', 'owner_luid'], ['comment_quota', 'owner_luid'], ['map_read_quota', 'owner_luid'], ['report_receipts', 'owner_luid'], ['report_receipts', 'target_luid'], ['anonymous_block_quota', 'owner_luid'],
      ['push_tokens', 'owner_luid'], ['push_devices', 'luid'], ['push_quota', 'owner_luid'], ['push_delivery_receipts', 'owner_luid'],
      ['handles', 'luid'], ['avatar_reviews', 'luid'], ['avatar_uploads', 'luid'], ['avatar_screenings', 'luid'], ['avatar_deletions', 'luid'], ['moderation_originals', 'user_id'],
      ['storage_reclamations', 'creator_id'], ['storage_reclamation_queue', 'creator_id'],
      ['invites', 'creator_id'], ['invites', 'redeemed_by'], ['invite_attempts', 'owner_luid'],
      ['support_balances', 'owner_luid'], ['support_quota', 'owner_luid'],
      // Admin-created persona jobs name the managed account they made or changed.
      ['admin_user_creations', 'luid'], ['admin_managed_avatar_uploads', 'luid'],
      ['support_checkout_locks', 'owner_luid'], ['support_refresh_quota', 'owner_luid'],
    ];
    await forEachSequential(byField, async ([collection, field]) => { await deleteQuery(db.collection(collection).where(field, '==', luid)); });
    await deleteQuery(db.collection('admin_notification_batches').where('actor_uid', '==', job.uid));
    for await (const batches of deletionPages(db.collection('admin_notification_batches').where('recipient_ids', 'array-contains', luid))) {
      if (batches.empty) break;
      checkBudget();
      const removal = db.batch();
      batches.docs.forEach(batch => removal.update(batch.ref, { recipient_ids: FieldValue.arrayRemove(luid) }));
      await commit(removal);
      if (batches.size < PAGE_SIZE) break;
    }
    await deleteQuery(db.collection('admin_role_assignments').where('user_id', '==', job.uid));
    await deleteQuery(db.collection('admin_user_invites').where('invited_user_id', '==', job.uid));
    await forEachSequential(['admin_email_challenges', 'admin_email_sessions', 'admin_email_limits'], async (collection) => {
      await deleteQuery(db.collection(collection).where('owner_uid', '==', job.uid));
    });
    // Legacy ARCore quota buckets predate owner_luid but still have deterministic owner IDs.
    await deleteQuery(db.collection('arcore_token_quota').orderBy('__name__').startAt(`${luid}_`).endAt(`${luid}_\uf8ff`));
    for await (const anchors of deletionPages(db.collection('cloud_anchors').where('owner_luid', '==', luid))) {
      if (anchors.empty) break;
      const outcomes = new Map<string, boolean>();
      await forEachSequential(anchors.docs, async (record) => {
        const claimed = await claimAnchorDeletion(record.id, record.get('post_id') ?? null);
        outcomes.set(record.id, claimed ? await deleteAnchorOrQueue(record.id) : record.get('state') === 'deleted');
      });
      const batch = db.batch();
      anchors.docs.forEach(record => batch.set(record.ref, {
        owner_luid: FieldValue.delete(), state: outcomes.get(record.id) ? 'deleted' : 'deleting',
        expires_at: FieldValue.delete(),
      }, {merge: true}));
      await commit(batch);
    }
    const anonymize = async (field: string, patch: (doc: FirebaseFirestore.QueryDocumentSnapshot) => FirebaseFirestore.UpdateData<FirebaseFirestore.DocumentData>) => {
      const pages = readPages(async (cursor: FirebaseFirestore.QueryDocumentSnapshot | undefined) => {
        checkBudget();
        const base = db.collection('moderation_flags').where(field, '==', luid).orderBy('__name__').limit(PAGE_SIZE);
        const page = await (cursor ? base.startAfter(cursor) : base).get();
        return { value: page, next: page.size < PAGE_SIZE ? undefined : page.docs.at(-1) };
      });
      for await (const page of pages) {
        if (page.empty) return;
        const batch = db.batch();
        page.docs.forEach(doc => batch.update(doc.ref, patch(doc)));
        await commit(batch);
        if (page.size < PAGE_SIZE) return;
      }
    };
    await anonymize('user_id', doc => doc.get('reason') === 'profile_text_filtered'
      ? { user_id: null, 'metadata.text': null, author_deleted: true }
      : { user_id: null, reporter_deleted: true });
    await anonymize('metadata.author_id', () => ({ 'metadata.author_id': null, 'metadata.text': null, author_deleted: true }));
    await anonymize('metadata.reported_user_id', () => ({ 'metadata.reported_user_id': null, target_deleted: true }));
    await db.runTransaction(async tx => {
      await assertLease(tx);
      tx.delete(db.collection('profiles').doc(luid));
      tx.delete(db.collection('users_private').doc(luid));
      tx.delete(db.collection('admin_mfa_state').doc(job.uid!));
      tx.update(jobRef, { stage: 'storage' });
    });
  };
  try {
    // A stage is advanced only after all previous work is awaited and under the same lease.
    // Resume completed phases without rescanning dozens of empty collections on an outage.
    if (job.stage !== 'storage' && job.stage !== 'auth') await eraseFirestore();
    checkBudget();
    const deleteStorage = deps.deleteStorage ?? (prefix => deleteAccountStorage(prefix, checkBudget));
    if (job.stage !== 'auth') {
      const objects = await deleteStorage(`${luid}/`);
      await db.runTransaction(async tx => {
        await assertLease(tx);
        tx.update(jobRef, { storage_objects_removed: FieldValue.increment(objects), stage: 'auth' });
      });
    }
    checkBudget();
    try { await (deps.deleteAuthUser ?? (uid => auth.deleteUser(uid)))(job.uid); }
    catch (error) { if ((error as { code?: unknown }).code !== 'auth/user-not-found') throw error; }
    // Repeat after deleting Auth to catch uploads already in flight at the first sweep.
    const lateObjects = await deleteStorage(`${luid}/`);
    await db.runTransaction(async tx => {
      await assertLease(tx);
      tx.update(jobRef, {
        status: 'done', stage: 'done', done_at: FieldValue.serverTimestamp(),
        storage_objects_removed: FieldValue.increment(lateObjects),
        uid: FieldValue.delete(), next_at: FieldValue.delete(), lease_owner: FieldValue.delete(),
        lease_until: FieldValue.delete(), last_error: FieldValue.delete(),
      });
      tx.set(db.collection('account_access').doc(luid), { state: 'done' });
    });
    return 'done';
  } catch (error) {
    if (error instanceof DeletionLeaseLost) return 'busy';
    const yieldOnly = error instanceof DeletionBudgetExceeded;
    await db.runTransaction(async tx => {
      const current = await tx.get(jobRef);
      if (current.get('lease_owner') !== owner) return;
      const attempts = Number(current.get('attempts') ?? 1);
      tx.update(jobRef, {
        lease_owner: FieldValue.delete(), lease_until: FieldValue.delete(),
        next_at: Timestamp.fromMillis(now() + (yieldOnly ? 0 : Math.min(60, 2 ** Math.min(attempts, 6)) * 60_000)),
        // SDK messages may contain email, paths or credential details; never persist them.
        last_error: yieldOnly ? 'budget_exhausted' : 'retryable_operation_failed',
        updated_at: FieldValue.serverTimestamp(),
      });
    });
    if (yieldOnly) return 'pending';
    throw error;
  }
}

/** Single-field next_at index reaches jobs abandoned by an abruptly terminated worker too. */
export async function retryPendingAccountDeletions(now = Date.now(), maxJobs = 10): Promise<number> {
  const pending = await db.collection('account_deletion_jobs').where('next_at', '<=', Timestamp.fromMillis(now))
    .orderBy('next_at').limit(maxJobs).get();
  let done = 0;
  await forEachSequential(pending.docs, async (job) => {
    try { if (await runAccountDeletion(job.id) === 'done') done++; }
    catch { console.error('account_deletion_retry_failed', { stage: job.get('stage') ?? 'unknown' }); }
  });
  return done;
}
