import test, { after } from 'node:test';
import assert from 'node:assert/strict';
import { deleteApp, getApp } from 'firebase-admin/app';
process.env.GCLOUD_PROJECT = 'demo-lociar';
const { db } = await import('../../lib/core.js');
const { syncNoteDensity, reconcilePublicDensity } = await import('../../lib/noteDensity.js');
after(async () => deleteApp(getApp()));

const post = { creator_id: '00000000-0000-4000-8000-000000000031', status: 'active', visibility: 'public', age_rating: 'all', lat: -66.5, lng: 153.25 };
const projections = async () => Object.fromEntries((await db.collection('public_density').get()).docs
  .filter(d => d.get('lat') < -60).map(d => [d.id, d.data()]));

test('publishing, moving and removing a post keeps the heat projection equal to the server rows', async () => {
  const id = '00000000-0000-4000-8000-000000000032';
  await db.collection('posts').doc(id).set(post);
  await syncNoteDensity(id);
  const first = await projections();
  assert.equal(Object.keys(first).length, 4, 'one projection per precision 4-7');
  for (const [cellId, row] of Object.entries(first)) {
    const server = (await db.collection('note_density').doc(cellId).get()).data();
    assert.deepEqual(Object.keys(row).sort(), ['cell', 'count', 'lat', 'lng', 'precision']);
    assert.equal(row.count, server.count);
    assert.equal(row.cell, server.cell);
    if (row.precision === 7) assert.deepEqual([row.lat, row.lng], [post.lat, post.lng]);
    else assert.notDeepEqual([row.lat, row.lng], [post.lat, post.lng], 'coarse cells show their centre');
  }
  await db.collection('posts').doc(id).update({ status: 'removed' });
  await syncNoteDensity(id);
  assert.deepEqual(await projections(), {}, 'an emptied cell leaves the projection');
});

test('the nightly pass seeds missing projections and removes orphans', async () => {
  const id = '00000000-0000-4000-8000-000000000033';
  await db.collection('posts').doc(id).set({ ...post, lat: -65.5 });
  await syncNoteDensity(id);
  const seeded = await projections();
  for (const cellId of Object.keys(seeded)) await db.collection('public_density').doc(cellId).delete();
  await db.collection('public_density').doc('7_zzzzzzz').set({ precision: 7, cell: 'zzzzzzz', count: 5, lat: -61, lng: 0 });
  let cursor = null, rounds = 0;
  do { ({ next: cursor } = await reconcilePublicDensity(cursor, 2)); rounds++; } while (cursor && rounds < 1_000);
  assert.deepEqual(await projections(), seeded);
});
