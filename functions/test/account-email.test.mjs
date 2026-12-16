import test from 'node:test';
import assert from 'node:assert/strict';
import { ACCOUNT_EMAIL_LIMITS, accountEmail, accountLink, emailLanguage, EMAIL_LANGUAGES, nextEmailQuota, normalizeEmail } from '../lib/accountEmailTemplate.js';

const firebase = 'https://lociar-2f38c.firebaseapp.com/__/auth/action?mode=resetPassword&oobCode=ABC-123_x&apiKey=AIzaIOS&lang=tr';

test('account links go to locidrop.com/account with only mode, code and language', () => {
  const link = new URL(accountLink(firebase, 'tr'));
  assert.equal(link.origin + link.pathname, 'https://locidrop.com/account/');
  assert.equal(link.searchParams.get('mode'), 'resetPassword');
  assert.equal(link.searchParams.get('oobCode'), 'ABC-123_x');
  assert.equal(link.searchParams.get('lang'), 'tr');
  assert.equal(link.searchParams.get('apiKey'), null, 'the iOS key never reaches the page');
  assert.throws(() => accountLink('https://lociar-2f38c.firebaseapp.com/__/auth/action?mode=signIn&oobCode=x', 'en'));
  assert.throws(() => accountLink('https://lociar-2f38c.firebaseapp.com/__/auth/action?mode=resetPassword', 'en'));
});

test('every language renders both emails; text is escaped and Arabic is right-to-left', () => {
  for (const language of EMAIL_LANGUAGES) {
    for (const kind of ['password_reset', 'verify_email']) {
      const mail = accountEmail(kind, language, 'https://locidrop.com/account/?mode=verifyEmail&oobCode=a&lang=en');
      assert.ok(mail.subject.length > 5 && mail.html.includes('LociDrop') && mail.text.includes('https://locidrop.com/account/'), `${language} ${kind}`);
      assert.ok(!/<script/i.test(mail.html));
    }
  }
  assert.match(accountEmail('verify_email', 'ar', 'https://locidrop.com/account/').html, /dir="rtl"/);
  assert.match(accountEmail('password_reset', 'en', 'https://locidrop.com/account/?a=1&b="x"').html, /a=1&amp;b=&quot;x&quot;/);
  assert.equal(emailLanguage('zh-Hant-TW'), 'zh-Hans');
  assert.equal(emailLanguage('pt-BR'), 'pt');
  assert.equal(emailLanguage('xx'), 'en');
  assert.equal(emailLanguage(undefined), 'en');
});

test('email addresses are normalised and limits refuse without counting', () => {
  assert.equal(normalizeEmail('  Kans@Example.COM '), 'kans@example.com');
  assert.equal(normalizeEmail('no-at-sign'), null);
  assert.equal(normalizeEmail(`${'a'.repeat(250)}@b.co`), null);
  const now = 10 * 86_400_000;
  let state;
  for (let i = 0; i < ACCOUNT_EMAIL_LIMITS.address[0].max; i += 1) {
    const step = nextEmailQuota(state, ACCOUNT_EMAIL_LIMITS.address, now);
    assert.equal(step.allowed, true);
    state = step.next;
  }
  assert.equal(nextEmailQuota(state, ACCOUNT_EMAIL_LIMITS.address, now).allowed, false);
  assert.equal(nextEmailQuota(state, ACCOUNT_EMAIL_LIMITS.address, now + 3_600_000).allowed, true, 'a new hour opens again');
});
