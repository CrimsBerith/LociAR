import test, { after } from 'node:test';
import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import { adminDb, closeClients } from './_harness.mjs';
import { Timestamp } from 'firebase-admin/firestore';
import { onUserBlockCreated, onCollectionCreated, MAX_USER_BLOCKS, MAX_COLLECTIONS, COMMENT_LIMITS, deleteCollectionItems, admitComment } from '../../lib/quotas.js';
import { onCommentCreated } from '../../lib/triggers.js';
import { stripPublicAdminFields } from '../../lib/adminProvenance.js';

after(closeClients);
const run = async (trigger, ref) => trigger.run({ id: `quota-${randomUUID()}`, data: await ref.get() });
const ownedCount = async (collection, field, owner) =>
  (await adminDb.collection(collection).where(field, '==', owner).count().get()).data().count;
// Comment limits use fixed one-minute windows, and the emulator's own triggers run on the real clock:
// start time-sensitive tests with enough of the current minute left that no window boundary falls inside.
async function awayFromMinuteEdge(needMs = 20_000) {
  const left = 60_000 - (Date.now() % 60_000);
  if (left < needMs) await new Promise(resolve => setTimeout(resolve, left + 250));
}

async function writeMany(collection, count, row) {
  const refs = [];
  for (let start = 0; start < count; start += 400) {
    const batch = adminDb.batch();
    for (let i = start; i < Math.min(count, start + 400); i += 1) {
      const ref = adminDb.collection(collection).doc(randomUUID());
      batch.set(ref, row(ref.id)); refs.push(ref);
    }
    await batch.commit();
  }
  return refs;
}

test('a block past the per-user limit is removed; blocks under it stay', async () => {
  const blocker = randomUUID();
  const refs = await writeMany('user_blocks', MAX_USER_BLOCKS + 1, () => ({ blocker_id: blocker, blocked_id: randomUUID(), created_at: new Date() }));
  for (const ref of refs) if ((await ref.get()).exists) await run(onUserBlockCreated, ref);
  assert.ok(await ownedCount('user_blocks', 'blocker_id', blocker) <= MAX_USER_BLOCKS);

  const calm = randomUUID();
  const few = await writeMany('user_blocks', 3, () => ({ blocker_id: calm, blocked_id: randomUUID(), created_at: new Date() }));
  for (const ref of few) await run(onUserBlockCreated, ref);
  assert.equal(await ownedCount('user_blocks', 'blocker_id', calm), 3);
});

test('a collection past the per-user limit is removed', async () => {
  const owner = randomUUID();
  const refs = await writeMany('collections', MAX_COLLECTIONS + 1, id => ({ id, owner_id: owner, title: 'List', visibility: 'private' }));
  for (const ref of refs) if ((await ref.get()).exists) await run(onCollectionCreated, ref);
  assert.ok(await ownedCount('collections', 'owner_id', owner) <= MAX_COLLECTIONS);
});

test('comments past the minute limit are removed; managed identities are exempt', async () => {
  await awayFromMinuteEdge();
  const burst = COMMENT_LIMITS.minute.max + 1;
  const post = adminDb.collection('posts').doc(randomUUID());
  await post.set({ creator_id: randomUUID(), status: 'active', visibility: 'public', likes_count: 0, comments_count: 0, saves_count: 0 });
  const spammer = randomUUID(), managed = randomUUID();
  await adminDb.collection('profiles').doc(managed).set({ handle: `m_${managed.slice(0, 8)}`, admin_managed: true });
  const row = user => id => ({ id, post_id: post.id, user_id: user, text: 'Allowed comment', created_at: new Date() });
  const spam = await writeMany('comments', burst, row(spammer));
  for (const ref of spam) if ((await ref.get()).exists) await onCommentCreated.run({ id: `quota-${randomUUID()}`, data: await ref.get() });
  assert.equal(await ownedCount('comments', 'user_id', spammer), COMMENT_LIMITS.minute.max);

  const guide = await writeMany('comments', burst, row(managed));
  for (const ref of guide) await onCommentCreated.run({ id: `quota-${randomUUID()}`, data: await ref.get() });
  assert.equal(await ownedCount('comments', 'user_id', managed), burst);
});

test('collections that land together at the limit keep the earliest ones', async () => {
  const owner = randomUUID();
  const at = Timestamp.fromMillis(Date.now() - 60_000);
  await writeMany('collections', MAX_COLLECTIONS - 1, id => ({ id, owner_id: owner, title: 'List', visibility: 'private', created_at: at }));
  const later = Timestamp.fromMillis(at.toMillis() + 1_000);
  const racing = await writeMany('collections', 3, id => ({ id, owner_id: owner, title: 'Race', visibility: 'private', created_at: later }));
  // Every trigger sees MAX + 2 before any removal: only the ones ranked past the limit go.
  await Promise.all(racing.map(ref => run(onCollectionCreated, ref)));
  assert.equal(await ownedCount('collections', 'owner_id', owner), MAX_COLLECTIONS);
  const kept = racing.map(ref => ref.id).sort()[0];
  assert.ok((await adminDb.collection('collections').doc(kept).get()).exists, 'lowest id at the shared time stays');
});

test('a deleted and rewritten comment still counts; redelivery counts once', async () => {
  const author = randomUUID(), postId = randomUUID();
  await awayFromMinuteEdge();
  // A fixed clock inside one minute window: the real clock could cross a window during the test.
  const now = Math.floor(Date.now() / 60_000) * 60_000 + 1_000;
  const write = async () => {
    const ref = adminDb.collection('comments').doc(randomUUID());
    const data = { id: ref.id, post_id: postId, user_id: author, text: 'Hello', created_at: new Date(now) };
    await ref.set(data);
    return { snap: await ref.get(), data, ref };
  };
  const first = await write();
  assert.equal(await admitComment(first.snap, first.data, now), true);
  assert.equal(await admitComment(first.snap, first.data, now), true, 'a redelivery repeats the decision');
  assert.equal((await adminDb.collection('comment_quota').doc(author).get()).get('minute.count'), 1);
  for (let i = 1; i < COMMENT_LIMITS.minute.max; i += 1) {
    const next = await write();
    assert.equal(await admitComment(next.snap, next.data, now), true);
    await next.ref.delete();
  }
  const over = await write();
  assert.equal(await admitComment(over.snap, over.data, now), false);
  assert.equal((await over.ref.get()).exists, false, 'deleting earlier comments does not free the limit');
});

test('deleting a collection removes its items', async () => {
  const owner = randomUUID(), collectionId = randomUUID();
  await writeMany('collection_items', 450, id => ({ collection_id: collectionId, post_id: id, owner_id: owner, sort_order: 1, created_at: new Date() }));
  assert.equal(await deleteCollectionItems(collectionId, owner), 450);
  assert.equal(await ownedCount('collection_items', 'owner_id', owner), 0);
});

test('admin ids move off readable profiles and comments', async () => {
  const luid = randomUUID(), actor = `admin-${randomUUID()}`;
  await adminDb.collection('profiles').doc(luid).set({ handle: `p_${luid.slice(0, 8)}`, admin_managed: true, created_by_admin: actor });
  const comment = adminDb.collection('comments').doc(randomUUID());
  await comment.set({ post_id: randomUUID(), user_id: luid, text: 'x', admin_restored: true, created_by_admin: actor, updated_by_admin: actor });
  for (let i = 0; i < 20 && (await adminDb.collection('profiles').doc(luid).get()).get('created_by_admin') !== undefined; i += 1) {
    await stripPublicAdminFields();
  }
  assert.equal((await adminDb.collection('profiles').doc(luid).get()).get('created_by_admin'), undefined);
  assert.equal((await adminDb.collection('users_private').doc(luid).get()).get('created_by_admin'), actor);
  const after = (await comment.get()).data();
  assert.equal(after.created_by_admin, undefined); assert.equal(after.updated_by_admin, undefined);
});
