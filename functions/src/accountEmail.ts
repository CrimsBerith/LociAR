import { createHash, randomUUID } from 'node:crypto';
import { onCall, type CallableRequest } from 'firebase-functions/v2/https';
import { defineSecret } from 'firebase-functions/params';
import { auth, CALLABLE_MAX_INSTANCES, db, ENFORCE_APP_CHECK, FieldValue, HttpsError, logger, requireCaller, Timestamp } from './core';
import { reasonError } from './errors';
import { ACCOUNT_EMAIL_LIMITS, accountEmail, accountLink, emailLanguage, nextEmailQuota, normalizeEmail, type AccountEmailKind, type EmailQuota } from './accountEmailTemplate';

/**
 * Branded password-reset and verification emails from no-reply@locidrop.com (Resend, the domain the
 * admin code emails already use) with links to locidrop.com/account, replacing Firebase's own template
 * and firebaseapp.com handler (Firebase does not allow template changes for this project).
 *
 * Password reset needs no session and never says whether an address has an account: unknown, disabled
 * and Apple-only addresses get the same answer and count toward the same limits.
 */
const RESEND_KEY = defineSecret('ADMIN_EMAIL_API_KEY');
const FROM = 'LociDrop <no-reply@locidrop.com>';
const options = { enforceAppCheck: ENFORCE_APP_CHECK, maxInstances: CALLABLE_MAX_INSTANCES, secrets: [RESEND_KEY] };

const hash = (value: string) => createHash('sha256').update(value).digest('hex');

function clientIp(request: CallableRequest<unknown>): string {
  const forwarded = request.rawRequest?.headers?.['x-forwarded-for'];
  const first = (Array.isArray(forwarded) ? forwarded[0] : forwarded)?.split(',')[0]?.trim();
  return first || request.rawRequest?.ip || 'unknown';
}

async function takeQuota(kind: AccountEmailKind, email: string, ip: string, nowMs = Date.now()) {
  const refs = [
    { ref: db.collection('account_email_quota').doc(hash(`${kind}:${email}`)), limits: ACCOUNT_EMAIL_LIMITS.address },
    { ref: db.collection('account_email_quota').doc(`ip_${hash(ip)}`), limits: ACCOUNT_EMAIL_LIMITS.ip },
  ];
  await db.runTransaction(async tx => {
    const snaps = await tx.getAll(...refs.map(r => r.ref));
    const steps = refs.map((r, i) => nextEmailQuota(snaps[i].data() as EmailQuota | undefined, r.limits, nowMs));
    if (steps.some(step => !step.allowed)) throw reasonError('resource-exhausted', 'Too many emails', 'rate_limited');
    refs.forEach((r, i) => tx.set(r.ref, { ...steps[i].next, updated_at: FieldValue.serverTimestamp(),
      expires_at: Timestamp.fromMillis(nowMs + 2 * 86_400_000) }));
  });
}

async function send(to: string, kind: AccountEmailKind, language: ReturnType<typeof emailLanguage>, firebaseLink: string) {
  const message = accountEmail(kind, language, accountLink(firebaseLink, language));
  const response = await fetch('https://api.resend.com/emails', {
    method: 'POST', signal: AbortSignal.timeout(12_000),
    headers: { Authorization: `Bearer ${RESEND_KEY.value()}`, 'Content-Type': 'application/json', 'Idempotency-Key': randomUUID() },
    body: JSON.stringify({ from: FROM, to: [to], subject: message.subject, html: message.html, text: message.text,
      reply_to: 'support@locidrop.com', headers: { 'X-Entity-Ref-ID': randomUUID() } }),
  });
  // Never log the provider response: it can contain the recipient or the link.
  if (!response.ok) throw new Error(`resend_${response.status}`);
}

async function userForEmail(email: string) {
  try { return await auth.getUserByEmail(email); } catch (error) {
    if ((error as { code?: string }).code === 'auth/user-not-found') return null;
    throw error;
  }
}

export const sendAccountEmail = onCall(options, async request => {
  const data = (request.data ?? {}) as { kind?: unknown; email?: unknown; lang?: unknown };
  const language = emailLanguage(data.lang);
  if (data.kind === 'password_reset') {
    const email = normalizeEmail(data.email);
    if (!email) throw new HttpsError('invalid-argument', 'Valid email required');
    await takeQuota('password_reset', email, clientIp(request));
    try {
      const user = await userForEmail(email);
      // Only password accounts can reset a password; the answer is the same either way.
      if (user && !user.disabled && user.providerData.some(p => p.providerId === 'password')) {
        await send(email, 'password_reset', language, await auth.generatePasswordResetLink(email));
      }
    } catch (error) {
      logger.error('account_email_failed', { kind: 'password_reset', error: (error as Error).message?.slice(0, 80) });
    }
    return { ok: true };
  }
  if (data.kind === 'verify_email') {
    const caller = requireCaller(request);
    const user = await auth.getUser(caller.uid);
    const email = normalizeEmail(user.email);
    if (!email) throw new HttpsError('failed-precondition', 'Account has no email');
    if (user.emailVerified) return { ok: true, alreadyVerified: true };
    await takeQuota('verify_email', email, clientIp(request));
    try {
      await send(email, 'verify_email', language, await auth.generateEmailVerificationLink(email));
    } catch (error) {
      logger.error('account_email_failed', { kind: 'verify_email', error: (error as Error).message?.slice(0, 80) });
      throw reasonError('unavailable', 'Email could not be sent', 'email_unavailable');
    }
    return { ok: true };
  }
  throw new HttpsError('invalid-argument', 'Unknown email kind');
});
