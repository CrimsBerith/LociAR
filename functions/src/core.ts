import { forEachSequential } from './async';
import { scalarText } from './values';
import { initializeApp, getApps } from 'firebase-admin/app';
import { getAuth } from 'firebase-admin/auth';
import { getFirestore, FieldValue, Timestamp } from 'firebase-admin/firestore';
import { getStorage } from 'firebase-admin/storage';
import { setGlobalOptions } from 'firebase-functions/v2';
import { HttpsError, type CallableRequest } from 'firebase-functions/v2/https';
import * as logger from 'firebase-functions/logger';
import { reasonError } from './errors';
import { v5 as uuidv5, validate as uuidValidate } from 'uuid';
import { deletePagedStorageFiles, STORAGE_DELETE_PAGE_SIZE } from './storagePaging';

if (getApps().length === 0) initializeApp();

/** Functions region. Must match LOCIAR_FIREBASE_FUNCTIONS_REGION in the iOS build settings. */
export const REGION = process.env.LOCIAR_FUNCTIONS_REGION || 'us-central1';
// Quota budget: the project's Cloud Run CPU quota in us-central1 is 20 vCPU (increase to 100 was not
// granted, Oct and 9 Nov 2026). At 1 vCPU per instance only ~20 distinct functions could be warm at
// once; the next cold start returned 503 (reproduced 9 Nov 2026). 'gcf_gen1' sizes CPU by memory like
// 1st gen (256MiB -> 0.167 vCPU, 512MiB -> 0.333) with concurrency 1, so ~120 instances fit the quota.
// Event triggers keep maxInstances:1 unless set; callables use CALLABLE_MAX_INSTANCES.
setGlobalOptions({ region: REGION, maxInstances: 1, minInstances: 0, cpu: 'gcf_gen1' });

/** Concurrency is 1 under fractional CPU, so user-facing callables get a few parallel instances. */
export const CALLABLE_MAX_INSTANCES = 4;

/**
 * Map reads (readPublicContent, readNoteDensity) run on every map pan and note open, so a launch burst
 * queued behind 4 concurrency-1 instances first. 10 x 0.167 vCPU stays far inside the 20 vCPU quota and
 * idle cost is unchanged (minInstances 0). Owner decision, 25 Nov 2026.
 */
export const MAP_READ_MAX_INSTANCES = 10;

/**
 * createPost and createPlaceNote are the waits an author feels. Under 'gcf_gen1' CPU follows memory:
 * 1GiB gives 0.583 vCPU (256MiB gave createPlaceNote 0.167), so module loading and the admission run
 * about 2-3x faster. Billed only while a request runs (minInstances 0); 4 instances use 2.3 of the 20 vCPU.
 */
export const PUBLISH_MEMORY = '1GiB' as const;

/**
 * Reads the app waits on at launch and on every map pan (map, density, activity, nearby regions).
 * Under 'gcf_gen1' 512MiB gives 0.333 vCPU (256MiB gave 0.167): module loading and request work take
 * about half as long, so the billed CPU and memory seconds per request stay about the same. Idle cost
 * is unchanged (minInstances 0); 10 map-read instances use 3.3 of the 20 vCPU. Owner decision, 9 Dec 2026.
 */
export const READ_MEMORY = '512MiB' as const;

/**
 * Social Firestore triggers (likes, comments, saves, follows, post/profile writes, activity push).
 * Every handler is idempotent and re-reads current state inside a transaction, so parallel
 * instances cannot double-count or apply stale order. One instance queued a launch burst
 * (e.g. 50 likes + the post counter writes they cause) behind a 3-5 s cold start.
 * Idle cost is unchanged (minInstances 0).
 */
export const TRIGGER_MAX_INSTANCES = 3;

/**
 * Callables reject requests without a valid App Check token in production. v2 callables are not
 * covered by the console's enforcement switch, so this has to be set per function. The emulator
 * suite (local E2E) has no attestation provider, so enforcement is off there.
 */
export const ENFORCE_APP_CHECK = process.env.FUNCTIONS_EMULATOR !== 'true';

export const db = getFirestore();
export const auth = getAuth();
export const bucket = () => getStorage().bucket();
export { FieldValue, Timestamp, HttpsError, logger };

/**
 * LociAR uses UUIDs as user identifiers everywhere (posts, storage paths, social rows).
 * Firebase UIDs are mapped deterministically to a UUIDv5 ("luid"). The iOS client computes
 * the same value (FirebaseIdentity.swift); Security Rules read it from the `luid` custom claim.
 */
export const LUID_NAMESPACE = '6f1c6d0e-3b8a-5c7e-9f21-4c0a7d2e9b13';
export function luidForUid(uid: string): string {
  return uuidv5(uid, LUID_NAMESPACE).toLowerCase();
}

/** Storage "buckets" from the Supabase era are top-level folders in the single Firebase bucket. */
export const STORAGE_FOLDERS = [
  'post-layer-assets',
  'post-video-assets',
  'post-world-maps',
  'post-reference-images',
  'post-surface-textures',
  'avatars',
] as const;

export type Caller = {
  uid: string;
  luid: string;
  email: string | null;
  emailVerified: boolean;
  provider: string;
  isAppleUser: boolean;
  isAnonymous: boolean;
  adminRole: string | null;
};

export function requireCaller(request: CallableRequest<unknown>): Caller {
  const token = request.auth?.token;
  if (!request.auth || !token) throw new HttpsError('unauthenticated', 'Authentication required');
  const expectedUserId = (request.data as { userId?: unknown } | null)?.userId;
  if (expectedUserId !== undefined && expectedUserId !== luidForUid(request.auth.uid)) {
    throw reasonError('permission-denied', 'Account session changed', 'session_changed');
  }
  const provider = String(token.firebase?.sign_in_provider ?? 'unknown');
  const identities = (token.firebase?.identities ?? {}) as Record<string, unknown>;
  return {
    uid: request.auth.uid,
    luid: luidForUid(request.auth.uid),
    email: typeof token.email === 'string' ? token.email : null,
    emailVerified: token.email_verified === true,
    provider,
    isAnonymous: provider === 'anonymous' && Object.keys(identities).length === 0,
    isAppleUser: provider === 'apple.com' || Object.prototype.hasOwnProperty.call(identities, 'apple.com'),
    adminRole: typeof token.admin_role === 'string' ? token.admin_role : null,
  };
}

/** Apple accounts are verified by Apple; password accounts need a verified email. */
export function identityVerified(caller: Caller): boolean {
  return caller.isAppleUser || caller.emailVerified;
}

export function isUUID(value: unknown): value is string {
  return typeof value === 'string' && uuidValidate(value);
}

export type AnalyticsEvent = {
  userId?: string | null;
  postId?: string | null;
  name: string;
  properties?: Record<string, unknown>;
  lat?: number;
  lng?: number;
};

/** Document body for analytics_events; used by logEvent and by transactions that need a fixed id. */
export function analyticsEventDoc(event: AnalyticsEvent) {
  return {
    user_id: event.userId ?? null,
    post_id: event.postId ?? null,
    event_name: event.name,
    properties: event.properties ?? {},
    lat: event.lat ?? null,
    lng: event.lng ?? null,
    created_at: FieldValue.serverTimestamp(),
    // TTL policy on analytics_events.expires_at deletes events (incl. coarse location) after 180 days.
    expires_at: Timestamp.fromMillis(Date.now() + ANALYTICS_RETENTION_DAYS * 86_400_000),
  };
}

export async function logEvent(event: AnalyticsEvent): Promise<void> {
  await db.collection('analytics_events').add(analyticsEventDoc(event));
}

export const ANALYTICS_RETENTION_DAYS = 180;

/**
 * Storage deletion prefixes are always an account (`<luid>/`) or one of its posts (`<luid>/<postId>/`).
 * Anything else — an empty string above all, which would match every object of a folder — is a bug.
 */
export function assertOwnerPrefix(prefix: string): void {
  const parts = typeof prefix === 'string' && prefix.endsWith('/') ? prefix.slice(0, -1).split('/') : [];
  if (parts.length < 1 || parts.length > 2 || !parts.every(isUUID)) throw new Error('Invalid Storage deletion prefix');
}

/** Deletes every object under `<folder>/<prefix>` for each LociAR storage folder. */
export async function deleteStoragePrefix(prefix: string): Promise<number> {
  assertOwnerPrefix(prefix);
  let removed = 0;
  await forEachSequential(STORAGE_FOLDERS, async (folder) => {
    removed += await deletePagedStorageFiles(async pageToken => {
      const [files, next] = await bucket().getFiles({ prefix: `${folder}/${prefix}`, autoPaginate: false,
        maxResults: STORAGE_DELETE_PAGE_SIZE, ...(pageToken ? { pageToken } : {}) });
      return { files, nextPageToken: next?.pageToken };
    });
  });
  return removed;
}

/**
 * Emergency switches in `system/flags`, cached per instance for a few seconds:
 * - `kill_switch: true` (`kill_reason?`; admin panel → Sistem, permission system.kill_switch, or the budget
 *   alert): the admission paths listed below refuse with `unavailable` / reason `service_paused`; reads,
 *   reports, blocks and account deletion keep working.
 */
export type KillableFeature = 'create_post' | 'arcore_token' | 'register_anchor' | 'avatar_upload' | 'push_register';
type SystemFlags = { killSwitch: boolean };
// No caching in the emulator so tests (and local E2E) see a flag flip immediately.
const FLAGS_TTL_MS = process.env.FUNCTIONS_EMULATOR === 'true' ? 0 : 15_000;
let flagsCache: { at: number; flags: SystemFlags } | null = null;

async function systemFlags(now: number): Promise<SystemFlags> {
  if (flagsCache && now - flagsCache.at < FLAGS_TTL_MS) return flagsCache.flags;
  let flags: SystemFlags;
  try {
    const data = (await db.collection('system').doc('flags').get()).data();
    flags = { killSwitch: data?.kill_switch === true };
  } catch (error) {
    logger.error('kill_switch_read_failed', { code: safeErrorCode(error) });
    throw reasonError('unavailable', 'Service configuration is temporarily unavailable', 'busy_retry');
  }
  flagsCache = { at: now, flags };
  return flags;
}

export async function killSwitchOn(now = Date.now()): Promise<boolean> {
  return (await systemFlags(now)).killSwitch;
}

/**
 * The app pings the publish callables with `{ warmup: true }` when a composer opens, so the
 * minutes spent writing absorb the cold start instead of the publish tap (minInstances stays 0).
 * Auth and App Check still apply. The ping opens the Firestore channel with the cached flags
 * read (at most one read per instance per TTL) and changes nothing.
 */
export function isWarmup(request: CallableRequest<unknown>): boolean {
  return (request.data as { warmup?: unknown } | null)?.warmup === true;
}

export async function warmInstance(): Promise<{ warm: true }> {
  await systemFlags(Date.now()).catch(() => undefined);
  return { warm: true };
}

/** Test hook: forget the cached flags so the next call reads Firestore again. */
export function resetKillSwitchCache(): void {
  flagsCache = null;
}

export async function assertServiceEnabled(feature: KillableFeature): Promise<void> {
  if (await killSwitchOn()) {
    logger.warn('kill_switch_refused', { feature });
    throw reasonError('unavailable', 'LociDrop is temporarily paused', 'service_paused');
  }
}

/** Provider messages may include request details; only bounded codes belong in logs. */
export function safeErrorCode(error: unknown): string {
  const code = scalarText((error as { code?: unknown; response?: { status?: unknown } } | null)?.code
    ?? (error as { response?: { status?: unknown } } | null)?.response?.status ?? 'unknown');
  return /^[a-z0-9_/-]{1,64}$/i.test(code) ? code : 'unknown';
}
