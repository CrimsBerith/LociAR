import { NextResponse } from 'next/server';
import { apiError, enforceRateLimit, requireSameOrigin, unauthorized } from '../../../../../../lib/api';
import { requireAdminApi } from '../../../../../../lib/admin';
import { APP_VERSION_PATTERN, setMinimumAppVersion } from '../../../../../../lib/ops';
import { idempotencyKey, parseJson, requiredString } from '../../../../../../lib/validation';

/** Lowest iOS version allowed to run (`app_config/ios.min_version`); an empty value clears it. */
export async function POST(request: Request) {
  const originError = requireSameOrigin(request);
  if (originError) return originError;
  const access = await requireAdminApi('system.kill_switch');
  if (!access.ok) return unauthorized(access);
  try {
    const rateLimitError = await enforceRateLimit(access.context.user.id, 'system.min_version', 10);
    if (rateLimitError) return rateLimitError;
    const body = await parseJson(request);
    const raw = typeof body.version === 'string' ? body.version.trim() : '';
    if (raw && !APP_VERSION_PATTERN.test(raw)) return NextResponse.json({ error: 'version must look like 1.0.2' }, { status: 400 });
    const reason = requiredString(body.reason, 'reason', 8, 1000);
    const after = await setMinimumAppVersion(raw || null, access.context.user.id, reason, idempotencyKey(request));
    return NextResponse.json({ config: after });
  } catch (error) {
    return apiError(error);
  }
}
