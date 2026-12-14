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
