import test, { after } from 'node:test';
import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import { Timestamp } from 'firebase-admin/firestore';
import { adminDb, closeClients } from './_harness.mjs';
import { CONTENT_READ_LIMIT, checkContentReadRate, chargeMapGroupPage } from '../../lib/publicContent.js';
import { MAP_GROUP_PAGE_LIMITS } from '../../lib/limits.js';
import { WindowLimiter } from '../../lib/memoryLimits.js';
import { AVATAR_FANOUT_COOLDOWN_MS, claimAvatarFanout, drainAvatarFanouts } from '../../lib/profileFanout.js';

after(closeClients);

test('content reads: costly modes stop at the per-user budget, other modes and users are not counted', () => {
  const limiter = new WindowLimiter(CONTENT_READ_LIMIT, 60_000);
  const user = randomUUID(), other = randomUUID(), now = 1_000;
  for (let i = 0; i < CONTENT_READ_LIMIT; i += 1) checkContentReadRate(i % 2 ? 'profile' : 'discover', user, limiter, true, now);
  assert.throws(() => checkContentReadRate('single', user, limiter, true, now),
    error => error.code === 'resource-exhausted' && error.details?.reason === 'rate_limited');
  for (const mode of ['comments', 'nearby', 'saved', 'blocked', 'map_group']) {
    assert.doesNotThrow(() => checkContentReadRate(mode, user, limiter, true, now), `${mode} has its own limit`);
  }
  assert.doesNotThrow(() => checkContentReadRate('creator', other, limiter, true, now), 'another user keeps a full budget');
  assert.doesNotThrow(() => checkContentReadRate('creator', user, limiter, true, now + 60_000), 'a new minute starts over');
  assert.doesNotThrow(() => checkContentReadRate('profile', user, new WindowLimiter(0, 60_000), false, now), 'off when limits are disabled');
});

test('avatar fan-out: one rewrite per cooldown, later changes wait and the drain applies the newest avatar once', async () => {
  const luid = randomUUID(), start = Date.now();
  await adminDb.collection('profiles').doc(luid).set({ id: luid, handle: `fan${luid.slice(0, 8)}`, avatar_preset: 'star' });
  const posts = [randomUUID(), randomUUID()];
  for (const id of posts) await adminDb.collection('posts').doc(id).set({ id, creator_id: luid, creator_avatar_url: 'avatar-preset:old', is_anonymous: false });
  const anonymous = randomUUID();
  await adminDb.collection('posts').doc(anonymous).set({ id: anonymous, creator_id: luid, creator_avatar_url: null, is_anonymous: true });

  assert.equal(await claimAvatarFanout(luid, start), true, 'the first change rewrites at once');
  assert.equal(await claimAvatarFanout(luid, start + 1_000), false, 'a change inside the cooldown waits');
  const record = adminDb.collection('profile_fanouts').doc(luid);
  assert.equal((await record.get()).get('pending'), true);

  const early = await drainAvatarFanouts(start + 2_000);
  assert.ok(early.waiting >= 1, 'still inside the cooldown');
  assert.equal((await record.get()).get('pending'), true);

  const later = start + AVATAR_FANOUT_COOLDOWN_MS + 1;
  const drained = await drainAvatarFanouts(later);
  assert.ok(drained.applied >= 1 && drained.failed === 0);
  for (const id of posts) {
    assert.equal((await adminDb.collection('posts').doc(id).get()).get('creator_avatar_url'), 'avatar-preset:star');
  }
  assert.equal((await adminDb.collection('posts').doc(anonymous).get()).get('creator_avatar_url'), null, 'anonymous notes never get an avatar');
  const after = await record.get();
  assert.equal(after.get('pending'), false);
  assert.equal(after.get('last_at').toMillis(), Timestamp.fromMillis(later).toMillis());
  assert.equal(await claimAvatarFanout(luid, later + 1_000), false, 'the drain starts a new cooldown');
});

test('map-group pages: the durable ledger stops a user at the hourly budget, across instances, and expires', async () => {
  const user = randomUUID(), other = randomUUID();
  // Start at the beginning of an hour so the run cannot cross a window boundary.
  const now = Math.floor(Date.now() / 3_600_000) * 3_600_000 + 1_000;
  const ledger = adminDb.collection('map_read_quota').doc(user);
  await ledger.set({ owner_luid: user, hour: { window: Math.floor(now / 3_600_000), count: MAP_GROUP_PAGE_LIMITS.hour.max - 2 },
    day: { window: Math.floor(now / 86_400_000), count: MAP_GROUP_PAGE_LIMITS.hour.max - 2 } });
  assert.equal(await chargeMapGroupPage(user, now), true);
  assert.equal(await chargeMapGroupPage(user, now), true);
  assert.equal(await chargeMapGroupPage(user, now), false, 'the hour budget is used');
  const stored = await ledger.get();
  assert.equal(stored.get('hour.count'), MAP_GROUP_PAGE_LIMITS.hour.max, 'a refused page is not counted');
  assert.equal(stored.get('owner_luid'), user);
  assert.ok(stored.get('expires_at').toMillis() > now, 'the ledger carries a TTL');
  assert.equal(await chargeMapGroupPage(other, now), true, 'another user keeps a full budget');
  assert.equal(await chargeMapGroupPage(user, now + 3_600_000), true, 'the next hour opens again');
});
