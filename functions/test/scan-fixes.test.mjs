import test from 'node:test';
import assert from 'node:assert/strict';
process.env.GCLOUD_PROJECT = 'demo-lociar';
const { densityPerPrefixLimit, DENSITY_READ_BUDGET } = await import('../lib/noteDensity.js');
const { HOURLY_MAP_DRAFT_LIMIT, mapDraftQuotaRef } = await import('../lib/posts.js');

test('a map density request shares one read budget across all prefixes', () => {
  assert.equal(densityPerPrefixLimit(1), 500);
  assert.equal(densityPerPrefixLimit(12), 250);
  assert.equal(densityPerPrefixLimit(32), 100);
  for (const count of [1, 4, 12, 32]) assert.ok(count * densityPerPrefixLimit(count) <= Math.max(DENSITY_READ_BUDGET + 200, 500));
});

test('world map drafts are counted per account and hour', () => {
  assert.ok(HOURLY_MAP_DRAFT_LIMIT > 0);
  const hour = 3_600_000 * 500_000;
  assert.equal(mapDraftQuotaRef('u1', hour).path, mapDraftQuotaRef('u1', hour + 3_599_999).path);
  assert.notEqual(mapDraftQuotaRef('u1', hour).path, mapDraftQuotaRef('u1', hour + 3_600_000).path);
  assert.match(mapDraftQuotaRef('u1', hour).path, /^post_quota\/u1_m\d+$/);
});
