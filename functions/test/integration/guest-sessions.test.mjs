import test, { after } from 'node:test';
import assert from 'node:assert/strict';
import { adminDb, closeClients, expectFailure, newAnonymousUser, newUser } from './_harness.mjs';

after(closeClients);

test('system/flags.guest_sessions_closed refuses guest profiles and leaves members alone', async () => {
  const guest = await newAnonymousUser();
  const flags = adminDb.collection('system').doc('flags');
  try {
    await flags.set({ guest_sessions_closed: true }, { merge: true });
    const refused = await expectFailure(guest.call('ensureProfile', { termsVersion: '2026-10-04' }));
    assert.equal(refused.code, 'functions/permission-denied');
    assert.equal(refused.details?.reason, 'identity_unverified');
    const member = await newUser();
    assert.ok(member.luid, 'a verified account still opens');
  } finally {
    await flags.set({ guest_sessions_closed: false }, { merge: true });
  }
  await guest.call('ensureProfile', { termsVersion: '2026-10-04' });
});
