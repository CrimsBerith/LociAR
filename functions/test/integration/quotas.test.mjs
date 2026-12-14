import test, { after } from 'node:test';
import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import { adminDb, closeClients } from './_harness.mjs';
import { onUserBlockCreated, onCollectionCreated, MAX_USER_BLOCKS, MAX_COLLECTIONS, COMMENT_LIMITS } from '../../lib/quotas.js';
import { onCommentCreated } from '../../lib/triggers.js';
import { stripPublicAdminFields } from '../../lib/adminProvenance.js';

after(closeClients);
const run = async (trigger, ref) => trigger.run({ id: `quota-${randomUUID()}`, data: await ref.get() });
const ownedCount = async (collection, field, owner) =>
  (await adminDb.collection(collection).where(field, '==', owner).count().get()).data().count;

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
  const burst = COMMENT_LIMITS[0].max + 1;
  const post = adminDb.collection('posts').doc(randomUUID());
  await post.set({ creator_id: randomUUID(), status: 'active', visibility: 'public', likes_count: 0, comments_count: 0, saves_count: 0 });
  const spammer = randomUUID(), managed = randomUUID();
  await adminDb.collection('profiles').doc(managed).set({ handle: `m_${managed.slice(0, 8)}`, admin_managed: true });
  const row = user => id => ({ id, post_id: post.id, user_id: user, text: 'Allowed comment', created_at: new Date() });
  const spam = await writeMany('comments', burst, row(spammer));
  for (const ref of spam) if ((await ref.get()).exists) await onCommentCreated.run({ id: `quota-${randomUUID()}`, data: await ref.get() });
  assert.ok(await ownedCount('comments', 'user_id', spammer) <= COMMENT_LIMITS[0].max);

  const guide = await writeMany('comments', burst, row(managed));
  for (const ref of guide) await onCommentCreated.run({ id: `quota-${randomUUID()}`, data: await ref.get() });
  assert.equal(await ownedCount('comments', 'user_id', managed), burst);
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
