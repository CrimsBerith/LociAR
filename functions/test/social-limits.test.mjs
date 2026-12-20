import test from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';

// The iOS app checks the per-user limits before writing (LociAR/Data/SocialRepository.swift) so it can say
// why instead of letting the server remove the write; both sides must use the same numbers.
const server = readFileSync(new URL('../src/quotas.ts', import.meta.url), 'utf8');
const swift = readFileSync(new URL('../../LociAR/Data/SocialRepository.swift', import.meta.url), 'utf8');
const number = (source, pattern) => {
  const match = source.match(pattern);
  assert.ok(match, `${pattern} not found`);
  return Number(match[1].replace(/_/g, ''));
};

test('the app and the server use the same social limits', () => {
  for (const [ts, sw] of [['MAX_USER_BLOCKS', 'maxBlocks'], ['MAX_COLLECTIONS', 'maxCollections'], ['MAX_COLLECTION_ITEMS', 'maxCollectionItems']]) {
    assert.equal(number(swift, new RegExp(`static let ${sw} = ([\\d_]+)`)), number(server, new RegExp(`export const ${ts} = ([\\d_]+)`)), ts);
  }
});

test('the app checks the same comment limits as the server ledger', async () => {
  const limits = readFileSync(new URL('../src/limits.ts', import.meta.url), 'utf8');
  assert.equal(number(swift, /static let maxCommentsPerMinute = ([\d_]+)/), number(limits, /minute: \{ windowMs: 60_000, max: ([\d_]+) \}/));
  assert.equal(number(swift, /static let maxCommentsPerDay = ([\d_]+)/), number(limits, /day: \{ windowMs: 86_400_000, max: ([\d_]+) \}/));
});

test('a comment ledger refuses past either window without counting the refusal', async () => {
  const { nextCommentQuota, COMMENT_LIMITS } = await import('../lib/limits.js');
  const now = 5 * 86_400_000 + 30_000;
  let state;
  for (let i = 0; i < COMMENT_LIMITS.minute.max; i += 1) {
    const step = nextCommentQuota(state, now);
    assert.equal(step.allowed, true);
    state = step.next;
  }
  const refused = nextCommentQuota(state, now);
  assert.equal(refused.allowed, false);
  assert.equal(refused.next.day.count, COMMENT_LIMITS.minute.max, 'a refused comment adds nothing to the day');
  // The next minute opens again; the day keeps counting.
  const nextMinute = nextCommentQuota(state, now + 60_000);
  assert.equal(nextMinute.allowed, true);
  assert.equal(nextMinute.next.day.count, COMMENT_LIMITS.minute.max + 1);
  const full = { minute: { window: 0, count: 0 }, day: { window: Math.floor(now / 86_400_000), count: COMMENT_LIMITS.day.max } };
  assert.equal(nextCommentQuota(full, now).allowed, false);
  assert.equal(nextCommentQuota(full, now + 86_400_000).allowed, true);
});

test('map-group pages: hour and day budgets, a refused page counts nowhere', async () => {
  const { nextMapGroupQuota, MAP_GROUP_PAGE_LIMITS } = await import('../lib/limits.js');
  const now = 9 * 86_400_000 + 60_000;
  let state;
  for (let i = 0; i < MAP_GROUP_PAGE_LIMITS.hour.max; i += 1) {
    const step = nextMapGroupQuota(state, now);
    assert.equal(step.allowed, true);
    state = step.next;
  }
  const refused = nextMapGroupQuota(state, now);
  assert.equal(refused.allowed, false);
  assert.equal(refused.next.day.count, MAP_GROUP_PAGE_LIMITS.hour.max, 'a refused page adds nothing to the day');
  assert.equal(nextMapGroupQuota(state, now + 3_600_000).allowed, true, 'the next hour opens again');
  const full = { day: { window: Math.floor(now / 86_400_000), count: MAP_GROUP_PAGE_LIMITS.day.max } };
  assert.equal(nextMapGroupQuota(full, now).allowed, false);
  assert.equal(nextMapGroupQuota(full, now + 86_400_000).allowed, true);
  assert.ok(MAP_GROUP_PAGE_LIMITS.day.max >= 5 * MAP_GROUP_PAGE_LIMITS.hour.max, 'a day holds several busy hours');
});
