import test from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { AMBIGUOUS_TLDS, BLOCKED_TERMS, containsBlockedTerm, containsURL, LINK_TLDS } from '../lib/moderation.js';

// The iOS composer mirrors the text filter and link ban (LociAR/Domain/PostTextPolicy.swift) so
// a refused note is caught before the editor closes. LociARTests/BackendAndPolicyTests runs the same cases.
const swift = readFileSync(new URL('../../LociAR/Domain/PostTextPolicy.swift', import.meta.url), 'utf8');
const cases = JSON.parse(readFileSync(new URL('./fixtures/text-policy-cases.json', import.meta.url), 'utf8'));

function swiftStrings(declaration) {
  const start = swift.indexOf(declaration);
  assert.ok(start >= 0, `${declaration} missing in PostTextPolicy.swift`);
  const from = start + declaration.length;
  const body = swift.slice(from, swift.indexOf(']', from));
  return [...body.matchAll(/"([^"]*)"/g)].map(match => match[1]);
}

test('the shared text policy cases still describe the server filter', () => {
  for (const { text, blocked, link } of cases) {
    assert.equal(containsBlockedTerm(text), blocked, `blocked: ${text}`);
    assert.equal(containsURL(text), link, `link: ${text}`);
  }
});

test('the iOS composer uses the server term list and only TLDs the server always refuses', () => {
  assert.deepEqual(swiftStrings('static let blockedTerms: [String] = ['), BLOCKED_TERMS);
  for (const tld of swiftStrings('static let linkTLDs: Set<String> = [')) assert.ok(LINK_TLDS.has(tld), tld);
  assert.deepEqual(swiftStrings('if [').sort(), [...AMBIGUOUS_TLDS].sort());
});
