import test, { after } from 'node:test';
import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import { initializeApp as initClient } from 'firebase/app';
import { getFunctions, connectFunctionsEmulator, httpsCallable } from 'firebase/functions';
import { adminAuth, closeClients, expectFailure, newUser, PROJECT } from './_harness.mjs';
import { ACCOUNT_EMAIL_LIMITS } from '../../lib/accountEmailTemplate.js';

after(closeClients);

function signedOutCall() {
  const app = initClient({ apiKey: 'fake-api-key', projectId: PROJECT }, `signed-out-${randomUUID()}`);
  const fns = getFunctions(app, 'us-central1');
  connectFunctionsEmulator(fns, '127.0.0.1', 5001);
  return async data => (await httpsCallable(fns, 'sendAccountEmail')(data)).data;
}

test('password reset answers the same for known and unknown addresses, then rate limits', async () => {
  const call = signedOutCall();
  const known = `${randomUUID()}@example.test`;
  const phrase = ['correct', 'horse', 'battery'].join('-');
  await adminAuth.createUser({ email: known, password: phrase });
  const unknown = `${randomUUID()}@example.test`;
  for (const email of [known, unknown]) {
    for (let i = 0; i < ACCOUNT_EMAIL_LIMITS.address[0].max; i += 1) {
      assert.deepEqual(await call({ kind: 'password_reset', email, lang: 'tr' }), { ok: true });
    }
    const refused = await expectFailure(call({ kind: 'password_reset', email }));
    assert.equal(refused.code, 'functions/resource-exhausted');
    assert.equal(refused.details?.reason, 'rate_limited');
  }
  assert.equal((await expectFailure(call({ kind: 'password_reset', email: 'not-an-email' }))).code, 'functions/invalid-argument');
});

test('verification email needs a session and is a no-op for verified accounts', async () => {
  const call = signedOutCall();
  assert.equal((await expectFailure(call({ kind: 'verify_email' }))).code, 'functions/unauthenticated');
  const user = await newUser();
  assert.deepEqual(await user.call('sendAccountEmail', { kind: 'verify_email', lang: 'en' }), { ok: true, alreadyVerified: true });
});
