import { randomUUID } from 'node:crypto';
import { onCall, type CallableRequest } from 'firebase-functions/v2/https';
import {
  analyticsEventDoc, bucket, db, CALLABLE_MAX_INSTANCES, ENFORCE_APP_CHECK, FieldValue, HttpsError, isUUID,
  isWarmup, PUBLISH_MEMORY, requireCaller, assertServiceEnabled, Timestamp, warmInstance,
} from './core';
import { encodeGeohash } from './geo';
import { cloudAnchorIdOf, evaluatePlacement, validateCreatePostBody, type CreatePostBody } from './placement';
import { reasonError, withContentionGuard } from './errors';
import { admitPost, anchorBindError, HOURLY_POST_LIMIT, MAX_NOTES_NEARBY, MAX_POSTS_NEARBY, postQuotaRefs } from './anchorAdmission';
import { activeDensity, readDensityLocks, updateDensityLock } from './postAdmission';
import { ensureZonesMeta, protectedZoneAt } from './protectedZones';
import { postAvatarURL, requireActiveAccount } from './profileGuard';
import { INVITE_REQUIRED, inviteGate } from './invites';
import { placeAt } from './places';
import { resolveGifLayers } from './gifId';
import { mayPublishAnonymously } from './anonymous';

async function storageObjectExists(path: string | null): Promise<boolean> {
  if (!path) return false;
  const [exists] = await bucket().file(path).exists();
  return exists;
}

function serializePost(id: string, data: FirebaseFirestore.DocumentData) {
  return { id, placement_state: data.placement_state ?? null, status: data.status };
}

/** How a location note's position was measured; see placeNoteRules.ts. */
export type LocationNoteMetadata = { source: 'geospatial' | 'gps' | 'manual'; accuracy_m: number; pin_drag_m: number; notify_radius_m: number };

function assertPublishingRequest(body: CreatePostBody, caller: ReturnType<typeof requireCaller>) {
  if (body?.userId !== caller.luid) throw reasonError('permission-denied', 'Publishing session changed', 'session_changed');
  const validationError = validateCreatePostBody(body, caller.luid);
  if (validationError === 'Invalid GIF') throw reasonError('invalid-argument', validationError, 'gif_invalid');
  if (validationError) throw new HttpsError('invalid-argument', validationError);
  if (!mayPublishAnonymously(caller)) {
    throw reasonError('permission-denied', 'A verified Apple or email identity is required', 'identity_unverified');
  }
}

async function requirePublishInvite(luid: string) {
  // Closed-beta gate: browsing stays open, publishing needs a redeemed invite.
  if (!INVITE_REQUIRED) return;
  const priv = await db.collection('users_private').doc(luid).get();
  if (inviteGate(priv.data(), true)) throw reasonError('permission-denied', 'An invite code is required to publish', 'invite_required');
}

function replayPost(existing: FirebaseFirestore.DocumentSnapshot, luid: string, body: CreatePostBody, locationNote?: LocationNoteMetadata) {
  const data = existing.data()!;
  if (data.creator_id !== luid) throw new HttpsError('already-exists', 'Post ID is already in use');
  if ((data.is_anonymous === true) !== (body.anonymous !== false)) {
    throw reasonError('already-exists', 'Publishing identity cannot change for an existing mutation', 'identity_changed');
  }
  if (locationNote && (data.note_kind !== 'location' || data.caption !== body.caption.trim())) throw new HttpsError('already-exists', 'Mutation ID was reused');
  return { post: serializePost(existing.id, data), publishStatus: data.status };
}

/** The value of a settled read, or its error rethrown: keeps the old check order over parallel reads. */
function settled<T>(result: PromiseSettledResult<T>): T {
  if (result.status === 'rejected') throw result.reason;
  return result.value;
}

/**
 * Composer warm-up (see warmInstance). Once per instance it also caches what the admission transaction
 * would otherwise load on the publish tap: the zone version document and the active zone list.
 */
let publishingPrimed: Promise<void> | null = null;
export async function warmPublishing(): Promise<{ warm: true }> {
  publishingPrimed ??= (async () => {
    await ensureZonesMeta();
    await db.runTransaction(tx => protectedZoneAt(0, 0, tx), { readOnly: true });
  })().catch(() => { publishingPrimed = null; });
  const [result] = await Promise.all([warmInstance(), publishingPrimed]);
  return result;
}

function worldMapPathFor(body: CreatePostBody): string | null {
  const mapURI = body.pose.anchor?.persistence?.kind === 'arkit_world_map' ? body.pose.anchor.persistence.assetURI ?? body.pose.anchor.persistence.assetUri ?? body.pose.anchor.persistence.storagePath : null;
  return typeof mapURI === 'string' && mapURI.startsWith('storage://') ? mapURI.slice(10) : null;
}

export async function createPostHandler(request: CallableRequest<CreatePostBody>, locationNote?: LocationNoteMetadata) {
  const caller = requireCaller(request);
  if (isWarmup(request)) return warmPublishing();
  await assertServiceEnabled('create_post');
  const body = request.data as CreatePostBody;
  assertPublishingRequest(body, caller);

  const postId = body.clientMutationId!.toLowerCase();
  const postRef = db.collection('posts').doc(postId);
  const { latitude: lat, longitude: lng } = body.pose;
  // The invite gate, the replay probe, the Storage check of the world map and the landmark lookup are
  // independent: start them together (one round trip instead of four) and evaluate them in the old
  // order. None writes or consumes quota, so a failure of one cannot leak an admission slot.
  const [invite, probe, placementRead, placeRead] = await Promise.allSettled([
    requirePublishInvite(caller.luid),
    postRef.get(),
    evaluatePlacement(body, caller.luid, storageObjectExists),
    // Landmark layer (growth plan 2.5): computed here, never trusted from the client; null on failure.
    placeAt(lat, lng),
  ]);
  settled(invite);
  // A committed mutation is replayable even when its old draft assets have since expired.
  // Re-check both the account fence and the document in a transaction before returning it.
  if (settled(probe).exists) {
    const replay = await db.runTransaction(async (tx) => {
      await requireActiveAccount(tx, caller.luid);
      const existing = await tx.get(postRef);
      if (!existing.exists) return null;
      return { ...replayPost(existing, caller.luid, body, locationNote), idempotentReplay: true };
    });
    if (replay) return replay;
  }
  const placement = settled(placementRead);
  resolveGifLayers(body.editData as { layers?: unknown[] });
  // Posts passing automated content, placement, protected-zone, age and rate/density checks go live at once.
  const publishStatus = 'active';
  const place = settled(placeRead);
  const worldMapPath = worldMapPathFor(body);
  const document = {
    world_map_path: worldMapPath,
    id: postId,
    creator_id: caller.luid,
    creator_handle: '',
    is_anonymous: body.anonymous !== false,
    lat,
    lng,
    geohash: encodeGeohash(lat, lng, 10),
    place_id: place?.id ?? null,
    ...(locationNote ? { note_kind: 'location', location_note: { source: locationNote.source, accuracy_m: locationNote.accuracy_m, pin_drag_m: locationNote.pin_drag_m },
      notify_radius_m: locationNote.notify_radius_m, push_state: 'none' } : {}),
    pose_json: JSON.stringify(body.pose),
    ref_image_url: body.refImageUri,
    edit_data_json: JSON.stringify(body.editData),
    content_source_json: body.contentSource ? JSON.stringify(body.contentSource) : null,
    anchor_bundle_json: body.anchorBundle ? JSON.stringify(body.anchorBundle) : null,
    calibration_json: JSON.stringify(placement.calibration),
    caption: body.caption.trim(),
    age_rating: body.ageRating,
    visibility: body.visibility,
    status: publishStatus,
    placement_state: placement.placementState,
    placement_quality: placement.placementQuality,
    resolver_strategy: placement.resolverStrategy,
    native_provider: placement.nativeProvider,
    multi_user_ready: placement.hasPersistentResolver,
    cloud_anchor_id: cloudAnchorIdOf(body),
    geospatial: body.pose.anchor?.geospatial ? true : false,
    views_count: 0,
    likes_count: 0,
    comments_count: 0,
    saves_count: 0,
    engagement_score: 0,
    client_mutation_id: postId,
    deleted_at: null,
    created_at: FieldValue.serverTimestamp(),
    updated_at: FieldValue.serverTimestamp(),
  };
  const anchorId = cloudAnchorIdOf(body);
  const anchorRef = anchorId ? db.collection('cloud_anchors').doc(anchorId) : null;
  const outcome = await withContentionGuard(() => db.runTransaction(async (tx) => {
    const now = Date.now();
    const { hourRef, dayRef } = postQuotaRefs(caller.luid, now);
    // Every point read of the admission in one parallel batch: account fence, the post, its map draft,
    // the zone version (plus the zone list only when the version changed), the anchor record and both
    // quota documents. Results are still evaluated in the order the checks always had.
    const [account, docs, zoneRead, anchorRead] = await Promise.allSettled([
      requireActiveAccount(tx, caller.luid),
      tx.getAll(postRef, db.collection('storage_reclamations').doc(postId), hourRef, dayRef),
      // The zone scan is deliberately fresh on every transaction attempt. It is not a cached
      // safety decision, so newly activated zones and records after the first page participate.
      protectedZoneAt(lat, lng, tx),
      anchorRef ? tx.get(anchorRef) : Promise.resolve(null),
    ]);
    const profile = settled(account);
    const [existing, reclamation, hourQuota, dayQuota] = settled(docs);
    if (existing.exists) {
      return { kind: 'replay' as const, ...replayPost(existing, caller.luid, body, locationNote) };
    }
    if (reclamation.exists && reclamation.get('state') !== 'draft') throw reasonError('failed-precondition', 'World map draft expired; create a new draft', 'draft_expired');

    const zone = settled(zoneRead);
    if (zone) {
      tx.create(db.collection('analytics_events').doc(randomUUID()), analyticsEventDoc({
        userId: caller.luid, name: 'protected_zone_blocked', properties: { zone: zone.name }, lat, lng,
      }));
      return { kind: 'protected' as const, zoneName: zone.name };
    }
    const anchor = settled(anchorRead);
    if (anchor) {
      const bindError = anchorBindError(anchor.data(), caller.luid);
      if (bindError) throw new HttpsError('invalid-argument', bindError);
    }
    let densityLock: FirebaseFirestore.DocumentReference | undefined;
    const nearbyLimit = locationNote ? MAX_NOTES_NEARBY : MAX_POSTS_NEARBY;
    const admission = await admitPost(tx, caller.luid, now, async () => {
      // The hour/day rejection is cheaper than reading 27 spatial fences. Allowed admissions
      // still acquire every fence (read in parallel with the exact density query) before any
      // quota/post write; both are reads of this transaction, so their order does not matter.
      const [lock, density] = await Promise.all([readDensityLocks(tx, lat, lng), activeDensity(lat, lng, tx, nearbyLimit)]);
      densityLock = lock;
      return density;
    }, nearbyLimit, [hourQuota, dayQuota]);
    if (!admission.ok) {
      if (admission.flag) tx.create(db.collection('moderation_flags').doc(randomUUID()), {
        post_id: null, user_id: caller.luid, reason: 'rate_or_density_limit', status: 'open',
        metadata: { hourly: admission.hourly, daily: admission.daily, density: admission.density, limit: admission.reason },
        created_at: FieldValue.serverTimestamp(),
      });
      return { kind: 'limited' as const };
    }
    if (!densityLock) throw new Error('Missing density admission fence');
    updateDensityLock(tx, densityLock, now);
    if (anchorRef) tx.update(anchorRef, { post_id: postId, bound_at: FieldValue.serverTimestamp(), expires_at: FieldValue.delete() });
    tx.set(db.collection('storage_reclamations').doc(postId), { post_id: postId, creator_id: caller.luid, state: 'committed', is_anonymous: body.anonymous !== false, world_map_path: worldMapPath, public_readable: publishStatus === 'active' && body.visibility === 'public', claimed_at: FieldValue.serverTimestamp() });
    tx.create(postRef, { ...document, creator_handle: String(profile.handle ?? ''), creator_avatar_url: postAvatarURL(profile) });
    tx.create(db.collection('analytics_events').doc(randomUUID()), analyticsEventDoc({
      userId: caller.luid, postId,
      name: 'post_published_active',
      properties: {
        layerCount: (body.editData as { layers: unknown[] }).layers.length,
        placementState: placement.placementState,
        placementQuality: placement.placementQuality,
        nativeProvider: placement.nativeProvider,
        publishStatus,
        multiUserReady: placement.hasPersistentResolver,
      }, lat, lng,
    }));
    return { kind: 'created' as const };
  }, { maxAttempts: 10 }));
  if (outcome.kind === 'replay') return { post: outcome.post, publishStatus: outcome.publishStatus, idempotentReplay: true };
  if (outcome.kind === 'protected') throw reasonError('permission-denied', `Creation is blocked in protected zone: ${outcome.zoneName}`, 'protected_zone');
  if (outcome.kind === 'limited') throw reasonError('resource-exhausted', 'Creation limit reached for this area or account', 'rate_limited');

  // Unused map drafts are pruned by onPostWritten (triggers.ts), off the publish response path.
  return { post: serializePost(postId, document), publishStatus, idempotentReplay: false };
}

export const createPost = onCall({ memory: PUBLISH_MEMORY, timeoutSeconds: 60, enforceAppCheck: ENFORCE_APP_CHECK, maxInstances: CALLABLE_MAX_INSTANCES }, request => createPostHandler(request));

/** New map drafts per account and hour. Three times the hourly post limit leaves room for retries
 * and abandoned composers while bounding how many 20 MB map uploads one account can open. */
export const HOURLY_MAP_DRAFT_LIMIT = 3 * HOURLY_POST_LIMIT;

/** Hourly new-draft counter. Shares `post_quota` so its TTL and account deletion already cover it. */
export const mapDraftQuotaRef = (luid: string, nowMs: number) =>
  db.collection('post_quota').doc(`${luid}_m${Math.floor(nowMs / 3_600_000)}`);

/** A map draft has one immutable locator and one owner. It never consumes a post quota; opening a
 * new draft, or binding it to a new anchor, counts against HOURLY_MAP_DRAFT_LIMIT. Expired/reclaimed/committed drafts cannot be
 * reopened by a stale upload attempt. */
export const beginWorldMapUpload = onCall({ enforceAppCheck: ENFORCE_APP_CHECK, maxInstances: CALLABLE_MAX_INSTANCES }, async request => {
  const caller = requireCaller(request);
  if (isWarmup(request)) return warmInstance();
  const { postId, anchorId } = (request.data ?? {}) as { postId?: unknown; anchorId?: unknown };
  if (!isUUID(postId)) throw new HttpsError('invalid-argument', 'Invalid post ID');
  // Builds before anchor binding send no anchorId; storage.rules keeps their old one-folder rule.
  if (anchorId !== undefined && anchorId !== null && !isUUID(anchorId)) throw new HttpsError('invalid-argument', 'Invalid anchor ID');
  const anchor = typeof anchorId === 'string' ? anchorId.toLowerCase() : null;
  // Same identity gate as createPost: an account that cannot publish has no use for a map draft.
  if (!mayPublishAnonymously(caller)) {
    throw reasonError('permission-denied', 'A verified Apple or email identity is required', 'identity_unverified');
  }
  const id = postId.toLowerCase();
  await assertServiceEnabled('create_post');
  return db.runTransaction(async tx => {
    await requireActiveAccount(tx, caller.luid);
    const nowMs = Date.now();
    const quotaRef = mapDraftQuotaRef(caller.luid, nowMs);
    const [claim, post, quota, flags] = await tx.getAll(db.collection('storage_reclamations').doc(id), db.collection('posts').doc(id), quotaRef,
      ...(anchor === null ? [db.collection('system').doc('flags')] : []));
    // Unbound drafts accept a map file under any anchor id (storage.rules), so the hourly draft limit does
    // not bound their files. `system/flags.map_draft_anchor_required` refuses them once builds that send
    // anchorId (1.0.2+) are widespread; it stays off for 1.0.1 and older, which never send one.
    if (flags?.get('map_draft_anchor_required') === true) {
      throw reasonError('failed-precondition', 'Update the app to place this post', 'app_update_required');
    }
    if (post.exists || claim.exists && (claim.get('state') !== 'draft' || claim.get('creator_id') !== caller.luid)) throw reasonError('failed-precondition', 'Map draft is no longer writable', 'draft_expired');
    // Storage accepts only `<anchor_id>.lociarmap` under a bound draft, so each opened slot is one file.
    // Opening a draft or moving it to a new anchor (a re-pin) counts; a retry of the same slot is free.
    const opensSlot = !claim.exists || anchor !== null && claim.get('anchor_id') !== anchor;
    if (opensSlot) {
      const count = Number(quota.get('count') ?? 0);
      if (!Number.isFinite(count) || count >= HOURLY_MAP_DRAFT_LIMIT) {
        throw reasonError('resource-exhausted', 'Map draft limit reached for this account', 'rate_limited');
      }
      tx.set(quotaRef, { owner_luid: caller.luid, count: count + 1, expires_at: Timestamp.fromMillis(nowMs + 2 * 3_600_000) }, { merge: true });
    }
    if (!claim.exists) {
      tx.create(claim.ref, { post_id: id, creator_id: caller.luid, state: 'draft', created_at: FieldValue.serverTimestamp(), ...(anchor ? { anchor_id: anchor } : {}) });
    } else if (opensSlot) {
      tx.update(claim.ref, { anchor_id: anchor });
    }
    return { admitted: true };
  });
});
