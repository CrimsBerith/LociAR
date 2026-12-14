import { scalarText } from './values';
import 'server-only';
import { FieldValue, Timestamp, type Transaction } from 'firebase-admin/firestore';
import { adminAuth, adminDb } from './firebase-admin';
import { luidForUid } from './account-lifecycle';
import { permissionsFor } from './rbac';
import { anyBlocked, containsURL, handleIsBlocked, isReservedHandle } from './content-moderation';
import { distanceMeters, encodeGeohash } from './geo';
import { isEmailAddress, requiredString, uuid, ValidationError } from './validation';
import { checkReceipt, ConflictError, derivedKey, mutationHash, requireActorAccountActive, requireTargetAccountActive, writeAudit } from './ops';

import type { ContentInput } from './content-models';
export type { ContentInput } from './content-models';
function number(value: unknown, field: string, min: number, max: number): number {
  if (typeof value !== 'number' || !Number.isFinite(value) || value < min || value > max) throw new ValidationError(`${field} must be ${min}–${max}`);
  return value;
}
/** Launch seed batch id (`admin/scripts/seed-notes.mjs`); posts made in the panel carry none. */
function seedBatchValue(value: unknown): string | undefined {
  if (value == null || value === '') return undefined;
  const batch = scalarText(value);
  if (!/^[a-z0-9-]{3,48}$/.test(batch)) throw new ValidationError('invalid_seed_batch');
  return batch;
}
export function parseContentInput(body: Record<string, unknown>): ContentInput {
  if (['anonymous','isAnonymous','is_anonymous','authorVisibility'].some(key => Object.hasOwn(body,key))) throw new ValidationError('use_author_attribution');
  if (body.authorAttribution !== undefined && body.authorAttribution !== 'named' && body.authorAttribution !== 'anonymous') throw new ValidationError('invalid_author_attribution');
  const caption = requiredString(body.caption, 'caption', 1, 220);
  const text = typeof body.text === 'string' ? body.text.trim() : caption;
  if (text.length > 2000 || anyBlocked([caption, text])) throw new ValidationError('content_not_allowed');
  if ([caption, text].some(containsURL)) throw new ValidationError('links_not_allowed');
  const platform = scalarText(body.platform ?? 'text'); const url = typeof body.url === 'string' ? body.url.trim() : '';
  // Posts are text only: social media links were removed from LociAR on 9 Oct 2026 (createPost refuses them too).
  if (platform !== 'text' || url) throw new ValidationError('links_not_allowed');
  if (!['all','13_plus','16_plus'].includes(scalarText(body.ageRating ?? 'all'))) throw new ValidationError('18+ content is disabled');
  if (!['public','friends','private'].includes(scalarText(body.visibility ?? 'public'))) throw new ValidationError('invalid_visibility');
  if (!['active','pending_review'].includes(scalarText(body.status ?? 'active'))) throw new ValidationError('invalid_status');
  const color = scalarText(body.color ?? '#FFFFFF'), background = scalarText(body.background ?? '#111827');
  if (![color,background].every(c => /^#[0-9A-Fa-f]{6}$/.test(c))) throw new ValidationError('invalid_color');
  const zoneExceptionReason = typeof body.zoneExceptionReason === 'string' ? body.zoneExceptionReason.trim() : '';
  if (zoneExceptionReason && (zoneExceptionReason.length < 8 || zoneExceptionReason.length > 1000)) throw new ValidationError('zone exception requires 8–1000 characters');
  const seedBatch = seedBatchValue(body.seedBatch);
  if (body.expectedUpdateTime !== undefined && (typeof body.expectedUpdateTime !== 'string' || !/^\d{1,12}:\d{1,9}$/.test(body.expectedUpdateTime))) throw new ValidationError('invalid_update_precondition');
  return {
    authorId: uuid(body.authorId,'authorId').toLowerCase(), caption, text, platform, url,
    lat: number(body.lat,'latitude',-90,90), lng: number(body.lng,'longitude',-180,180),
    altitude: number(body.altitude ?? 0,'altitude',-500,10000), heading: number(body.heading ?? 0,'heading',0,360),
    width: number(body.width ?? 0.45,'width',0.15,20), height: number(body.height ?? 0.51,'height',0.15,20),
    opacity: number(body.opacity ?? 1,'opacity',0.05,1), scale: number(body.scale ?? 1,'scale',0.1,5), rotation: number(body.rotation ?? 0,'rotation',-360,360),
    color, background, visibility: (body.visibility ?? 'public') as ContentInput['visibility'], ageRating: (body.ageRating ?? 'all') as ContentInput['ageRating'],
    status: (body.status ?? 'active') as ContentInput['status'], zoneExceptionReason, replacePlacement: body.replacePlacement === true,
    locationNote: body.locationNote === true, notifyRadius: Math.round(number(body.notifyRadius ?? 20,'notification radius',15,100)),
    approveNotifications: body.locationNote === true && body.approveNotifications === true,
    ...(body.authorAttribution !== undefined ? {authorAttribution:body.authorAttribution as ContentInput['authorAttribution']} : {}),
    ...(seedBatch ? { seedBatch } : {}),
    ...(body.expectedUpdateTime !== undefined ? { expectedUpdateTime: body.expectedUpdateTime as string } : {}),
  };
}
async function requirePermission(tx: Transaction, actorId: string, permission: string) {
  await requireActorAccountActive(tx, actorId);
  const roles = await tx.get(adminDb().collection('admin_role_assignments').where('user_id','==',actorId).where('revoked_at','==',null));
  if (!permissionsFor(roles.docs.map(d => String(d.get('role_key')))).has(permission)) throw new ConflictError('permission_revoked');
}
async function activeAuthor(tx: Transaction, id: string) {
  await requireTargetAccountActive(tx,id);
  const snap = await tx.get(adminDb().collection('profiles').doc(id));
  if (!snap.exists || snap.get('deleted_at') || snap.get('suspended')) throw new ConflictError('author_unavailable');
  return snap;
}
export function placement(input: ContentInput, postId: string) {
  const capturedAt = new Date().toISOString(); const yaw = input.heading * Math.PI / 180;
  const transform = [Math.cos(yaw),0,-Math.sin(yaw),0, 0,1,0,0, Math.sin(yaw),0,Math.cos(yaw),0, 0,0,-1.5,1];
  const geoPose = { latitude: input.lat, longitude: input.lng, altitude: input.altitude, heading: input.heading, accuracy: null };
  const rect = { width: input.width, height: input.height };
  const anchor = { id: derivedKey(postId,'anchor'), pinQuality: 'freeSpaceApproximate', hitSource: 'frontOfCamera', surfaceAlignment: 'free_space',
    trackingQuality: 'unknown', worldMappingStatus: 'notAvailable', physicalRectMeters: rect, transform, geoPose, capturedAt };
  return {
    pose_json: JSON.stringify({ ...geoPose, anchor: { coordinateSpace: 'admin_geo_estimate', provider: 'admin', x: 0,y:0,z:-1.5,pitch:0,roll:0,
      nativeAnchorId: anchor.id, trackingQuality:'unknown',surfaceAlignment:'free_space',physicalRectMeters:rect, yaw, capturedAt } }),
    anchor_bundle_json: JSON.stringify({ schemaVersion:2, provider:'admin', coordinateSpace:'admin_geo_estimate', anchor }),
    placement_state:'free_space_approximate', placement_quality:0, native_provider:'admin', multi_user_ready:false,
    resolver_strategy:['aim_guided_reveal'], cloud_anchor_id:null, geospatial:false, world_map_path:null,
    calibration_json: JSON.stringify({ state:'admin_geo_estimate', physicalRectMeters:rect }),
  };
}
async function validatePostEdit(tx: Transaction, before: FirebaseFirestore.DocumentSnapshot, input: ContentInput, editingId: string | undefined, actorId: string) {
  if (editingId && !before.exists) throw new ValidationError('post_not_found');
  if (input.expectedUpdateTime !== undefined) {
    if (!editingId) throw new ValidationError('precondition_requires_edit');
    const version = before.updateTime;
    if (!version || `${version.seconds}:${version.nanoseconds}` !== input.expectedUpdateTime) throw new ConflictError('post_changed_since_review');
  }
  if (before.get('media_purge_state') === 'purging') throw new ConflictError('post_media_cleanup_in_progress');
  // Approval is a moderation decision; keeping an existing approval while editing is not.
  if (input.approveNotifications && before.get('push_state') !== 'approved') {
    await requirePermission(tx,actorId,'posts.moderate');
    if (input.status !== 'active' || input.visibility !== 'public') throw new ValidationError('notifications need an active public note');
  }
  if (before.get('deleted_at')) throw new ConflictError('restore_post_before_editing');
  // Switching kinds would leave note-only fields (spot membership, notification state) on an AR post or
  // miss them on a note; create a new post instead.
  if (before.exists && (before.get('note_kind') === 'location') !== input.locationNote) throw new ConflictError('post_kind_cannot_be_changed');
  const author = await activeAuthor(tx,input.authorId);
  if (before.exists && before.get('creator_id') !== input.authorId) throw new ConflictError('post_author_cannot_be_changed');
  if (before.exists && input.authorAttribution !== undefined && (before.get('is_anonymous') === true) !== (input.authorAttribution === 'anonymous')) throw new ConflictError('post_attribution_cannot_be_changed');
  if (!before.exists && input.authorAttribution === 'anonymous' && author.get('admin_managed') !== true) throw new ValidationError('anonymous_requires_managed_author');
  return author;
}

async function postZoneExceptions(tx: Transaction, input: ContentInput, actorId: string) {
  const db = adminDb();
  const zones = await tx.get(db.collection('protected_zones').where('active','==',true));
  const blockedZones = zones.docs.filter(z => z.get('policy') === 'hard_block' && distanceMeters(input.lat,input.lng,Number(z.get('lat')),Number(z.get('lng'))) <= Number(z.get('radius_meters')));
  if (blockedZones.length) {
    if (!input.zoneExceptionReason) throw new ConflictError('protected_zone: a reasoned admin exception is required');
    await requirePermission(tx,actorId,'zones.override');
  }
  return blockedZones;
}

function placementChange(before: FirebaseFirestore.DocumentSnapshot, input: ContentInput) {
  const oldPose = before.exists ? JSON.parse(String(before.get('pose_json') || '{}')) : {};
  const oldRect = oldPose.anchor?.physicalRectMeters;
  const moved = before.exists && (before.get('lat') !== input.lat || before.get('lng') !== input.lng || oldPose.heading !== input.heading
    || (oldPose.altitude ?? 0) !== input.altitude || oldRect?.width !== input.width || oldRect?.height !== input.height);
  return { oldPose, moved };
}

/**
 * The form edits the first text layer only (that is what the editor loads). Every other layer of
 * an existing post (KLIPY GIFs, images, drawings, further text) and its canvas are kept as they are.
 */
export function adminEditData(before: FirebaseFirestore.DocumentSnapshot, input: ContentInput, id: string) {
  const text = { type:'text', text:input.text, color:input.color, opacity:input.opacity, scale:input.scale, rotation:input.rotation };
  const fresh = { version:1, canvas:{width:1080,height:1920}, backgroundColor:input.background,
    layers:[{ id:derivedKey(id,'text'), ...text, x:0, y:0, zIndex:0, fontSize:32 }] };
  if (!before.exists) return fresh;
  let old: unknown;
  try { old = JSON.parse(String(before.get('edit_data_json') || 'null')); } catch { old = null; }
  const layers = (old as { layers?: unknown } | null)?.layers;
  if (!old || typeof old !== 'object' || !Array.isArray(layers)) return fresh;
  const index = layers.findIndex(layer => (layer as { type?: unknown } | null)?.type === 'text');
  const kept = layers.slice();
  if (index >= 0) kept[index] = { ...(layers[index] as object), ...text };
  else kept.push(fresh.layers[0]);
  return { ...(old as object), backgroundColor:input.background, layers:kept };
}

function postChanges(input: ContentInput, id: string, actorId: string, before: FirebaseFirestore.DocumentSnapshot,
  blockedZones: FirebaseFirestore.QueryDocumentSnapshot[], moved: boolean) {
  const editData = adminEditData(before, input, id);
  const contentSource = {platform:'other',title:input.text};
  const changed = {
    caption:input.caption,edit_data_json:JSON.stringify(editData),content_source_json:JSON.stringify(contentSource),
    lat:input.lat,lng:input.lng,geohash:encodeGeohash(input.lat,input.lng,10),visibility:input.visibility,age_rating:input.ageRating,status:input.status,
    ...(!before.exists || moved ? placement(input,id) : {}),
    ...(input.locationNote ? { note_kind:'location', notify_radius_m:input.notifyRadius,
      ...(before.get('note_kind') === 'location' ? {} : { location_note:{ source:'admin', accuracy_m:null, pin_drag_m:0 } }),
      push_state: input.approveNotifications || before.get('push_state') === 'approved' ? 'approved' : (before.get('push_state') ?? 'none'),
      ...(input.approveNotifications && before.get('push_state') !== 'approved' ? { push_approved_by:actorId, push_approved_at:FieldValue.serverTimestamp() } : {}) } : {}),
    ...(input.seedBatch ? { seed_batch: input.seedBatch } : {}),
    protected_zone_name:blockedZones.length ? blockedZones.map(z => String(z.get('name'))).join(', ') : null,
    admin_zone_exception:blockedZones.length ? {reason:input.zoneExceptionReason,actor_id:actorId,zone_ids:blockedZones.map(z=>z.id)} : null,
    updated_at:FieldValue.serverTimestamp(),updated_by_admin:actorId,
  };
  return changed;
}

function postStorageClaim(before: FirebaseFirestore.DocumentSnapshot, input: ContentInput, id: string, moved: boolean) {
  return { state: 'committed', creator_id: input.authorId, post_id: id, is_anonymous: before.exists ? before.get('is_anonymous') === true : input.authorAttribution === 'anonymous',
    world_map_path: before.exists && !moved ? before.get('world_map_path') ?? null : null, public_readable: input.status === 'active' && input.visibility === 'public' };
}

/** A read-version guard is retry metadata, not a different requested content mutation. */
export function adminPostRequestHash(actorId: string, action: 'admin_post_create' | 'admin_post_edit', id: string, input: ContentInput, reason: string) {
  const content = { ...input };
  delete content.expectedUpdateTime;
  return mutationHash(actorId,action,id,{input:content,reason});
}

export async function saveAdminPost(input: ContentInput, actorId: string, reason: string, key: string, editingId?: string) {
  const db = adminDb(); const id = editingId ?? derivedKey(key,'post');
  const action = editingId ? 'admin_post_edit' : 'admin_post_create';
  const hash = adminPostRequestHash(actorId,action,id,input,reason);
  return await db.runTransaction(async tx => {
    await requirePermission(tx,actorId,editingId ? 'posts.edit' : 'posts.create');
    if (input.status === 'active') await requirePermission(tx,actorId,'posts.moderate');
    const [audit, before] = await tx.getAll(db.collection('admin_audit_log').doc(key),db.collection('posts').doc(id));
    if (checkReceipt(audit,hash)) return { id };
    const author = await validatePostEdit(tx, before, input, editingId, actorId);
    const blockedZones = await postZoneExceptions(tx, input, actorId);
    const { oldPose, moved } = placementChange(before, input);
    const oldCloudId = before.get('cloud_anchor_id');
    const anchor = moved && typeof oldCloudId === 'string' ? await tx.get(db.collection('cloud_anchors').doc(oldCloudId)) : null;
    const physical = before.exists && oldPose.anchor?.coordinateSpace !== 'admin_geo_estimate' && oldPose.anchor?.coordinateSpace !== 'camera_free_space';
    if (moved && physical && !input.replacePlacement) throw new ConflictError('confirm_approximate_replacement');
    const changed = { ...postChanges(input, id, actorId, before, blockedZones, moved),
      ...(!before.exists ? {is_anonymous:input.authorAttribution === 'anonymous'} : {}),
      admin_managed: author.get('admin_managed') === true };
    tx.delete(db.collection('media_purge_queue').doc(id));
    if (anchor?.exists && anchor.get('post_id') === id) {
      tx.update(anchor.ref,{state:'deleting',expires_at:FieldValue.delete()});
      tx.set(db.collection('cloud_anchor_deletions').doc(anchor.id),{next_at:Timestamp.now(),attempts:0,created_at:FieldValue.serverTimestamp()});
    }
    if (before.exists) tx.update(before.ref,changed);
    else tx.create(before.ref,{...changed,id,creator_id:input.authorId,creator_handle:String(author.get('handle')),ref_image_url:'native-ar-reference://none',
      views_count:0,likes_count:0,comments_count:0,saves_count:0,engagement_score:0,client_mutation_id:id,deleted_at:null,created_at:FieldValue.serverTimestamp(),created_by_admin:actorId});
    tx.set(db.collection('storage_reclamations').doc(id),postStorageClaim(before, input, id, moved));
    writeAudit(tx,key,{requestHash:hash,actorId,action,resourceType:'post',resourceId:id,before:before.data(),after:{...changed,creator_id:input.authorId},reason,
      permissionKey:editingId ? 'posts.edit':'posts.create',riskLevel:'sensitive'});
    return { id };
  });
}
export async function saveAdminComment(postId: string, authorId: string, text: string, actorId: string, reason: string, key: string, editingId?: string) {
  text = requiredString(text,'text',1,500);
  if (anyBlocked([text])) throw new ValidationError('content_not_allowed');
  const db=adminDb(), id=editingId ?? derivedKey(key,'comment');
  const hash=mutationHash(actorId,editingId?'comment_edit':'comment_create',id,{postId,authorId,text,reason});
  return await db.runTransaction(async tx=>{
    await requirePermission(tx,actorId,'comments.write');
    const [audit,post,comment] = await tx.getAll(db.collection('admin_audit_log').doc(key),db.collection('posts').doc(postId),db.collection('comments').doc(id));
    if(checkReceipt(audit,hash)) return {id};
    if(!post.exists||post.get('deleted_at')||post.get('age_rating')==='18_plus'||post.get('status')!=='active') throw new ConflictError('post_unavailable');
    const author=await activeAuthor(tx,authorId);
    await activeAuthor(tx,post.get('creator_id'));
    const [blockA,blockB]=await tx.getAll(db.collection('user_blocks').doc(`${authorId}_${post.get('creator_id')}`),db.collection('user_blocks').doc(`${post.get('creator_id')}_${authorId}`));
    if(blockA.exists||blockB.exists) throw new ConflictError('users_blocked');
    if(editingId && (!comment.exists||comment.get('post_id')!==postId||comment.get('user_id')!==authorId)) throw new ConflictError('comment_target_changed');
    // Signed-in users can read a comment document, so the acting admin is kept in the audit log only.
    const data={post_id:postId,user_id:authorId,text,username:String(author.get('handle')),admin_restored:true,updated_at:FieldValue.serverTimestamp()};
    if(editingId) tx.update(comment.ref,{...data,updated_by_admin:FieldValue.delete(),created_by_admin:FieldValue.delete()}); else tx.create(comment.ref,{...data,id,created_at:FieldValue.serverTimestamp()});
    writeAudit(tx,key,{requestHash:hash,actorId,action:editingId?'comment_edit':'comment_create',resourceType:'comment',resourceId:id,before:comment.data(),after:data,reason,permissionKey:'comments.write',riskLevel:'sensitive'});
    return {id};
  });
}
export async function removeAdminComment(postId:string,commentId:string,actorId:string,reason:string,key:string){
  const db=adminDb(),hash=mutationHash(actorId,'comment_delete',commentId,{postId,reason});
  return await db.runTransaction(async tx=>{
    await requirePermission(tx,actorId,'comments.write');
    const [audit,comment]=await tx.getAll(db.collection('admin_audit_log').doc(key),db.collection('comments').doc(commentId));
    if(checkReceipt(audit,hash))return {id:commentId};
    if(!comment.exists||comment.get('post_id')!==postId)throw new ConflictError('comment_not_found');
    tx.delete(comment.ref);
    writeAudit(tx,key,{requestHash:hash,actorId,action:'comment_delete',resourceType:'comment',resourceId:commentId,before:comment.data(),reason,permissionKey:'comments.write',riskLevel:'sensitive'});
    return {id:commentId};
  });
}

type ManagedAuthInput = { uid: string; email: string; displayName: string; job: FirebaseFirestore.DocumentReference; handle: string; key: string };

async function releaseFailedIdentity(input: ManagedAuthInput, error: unknown) {
  // Definite Auth validation/collision failures created no identity. Ambiguous failures keep
  // the reservation so retries reconcile the same UID rather than create another identity.
  if (!['auth/email-already-exists', 'auth/invalid-email', 'auth/invalid-display-name'].includes((error as { code?: string }).code ?? '')) return;
  const { job, handle, key } = input, db = adminDb();
  await db.runTransaction(async tx => {
    const [pending, reservation] = await tx.getAll(job, db.collection('handles').doc(handle));
    if (pending.get('status') === 'reserved' && reservation.get('creation_job') === key) { tx.delete(reservation.ref); tx.delete(job); }
  });
}

async function createManagedAuth(input: ManagedAuthInput) {
  const { uid, email, displayName } = input;
  try { return await adminAuth().createUser({ uid, ...(email ? { email } : {}), displayName, disabled: true, emailVerified: false }); }
  catch (error) {
    if ((error as { code?: string }).code === 'auth/uid-already-exists') return await adminAuth().getUser(uid);
    await releaseFailedIdentity(input, error);
    throw error;
  }
}

async function getManagedAuth(input: ManagedAuthInput) {
  try { return await adminAuth().getUser(input.uid); }
  catch (error) {
    if ((error as { code?: string }).code !== 'auth/user-not-found') throw error;
    return await createManagedAuth(input);
  }
}

/** Create a disabled Auth identity, not a verified login or an admin role. Two external systems
 * use a durable reservation; retries reconcile the same UID and finish one profile/audit. */
export const MANAGED_AVATAR_PRESETS = ['hare','tortoise','cat','dog','bear','bird','fish','leaf','star','moon','sun','bolt'] as const;

export function normalizeManagedUser(input:{handle:unknown;displayName:unknown;email?:unknown;bio?:unknown;avatarPreset?:unknown}){
  const handle=requiredString(input.handle,'handle',3,30).toLowerCase();
  if(!/^[a-z0-9_.]{3,30}$/.test(handle)||isReservedHandle(handle)||handleIsBlocked(handle))throw new ValidationError('invalid_handle');
  const displayName=requiredString(input.displayName,'displayName',1,60);
  if(anyBlocked([displayName]))throw new ValidationError('display_name_not_allowed');
  const email=typeof input.email==='string'?input.email.trim().toLowerCase():'';
  if(email && !isEmailAddress(email))throw new ValidationError('invalid_email');
  const bio=typeof input.bio==='string'?input.bio.trim():'';
  if(bio.length>300||anyBlocked([bio]))throw new ValidationError('invalid_bio');
  const avatarPreset=input.avatarPreset==null||input.avatarPreset===''?null:requiredString(input.avatarPreset,'avatarPreset',1,20);
  if(avatarPreset&&!MANAGED_AVATAR_PRESETS.includes(avatarPreset as typeof MANAGED_AVATAR_PRESETS[number]))throw new ValidationError('invalid_avatar_preset');
  return {handle,displayName,email,bio:bio||null,avatarPreset};
}

export function normalizeManagedProfileUpdate(input:Record<string,unknown>) {
  const allowed = new Set(['luid','displayName','display_name','bio','avatarPreset','avatar_preset']);
  if (Object.keys(input).some(key => !allowed.has(key))) throw new ValidationError('unsupported_managed_profile_field');
  const patch: Record<string,unknown> = {};
  const displayName = Object.hasOwn(input,'displayName') ? input.displayName : input.display_name;
  if (Object.hasOwn(input,'displayName') || Object.hasOwn(input,'display_name')) {
    const value = requiredString(displayName,'displayName',1,60);
    if (anyBlocked([value])) throw new ValidationError('display_name_not_allowed');
    patch.display_name = value;
  }
  if (Object.hasOwn(input,'bio')) {
    if (typeof input.bio !== 'string') throw new ValidationError('bio must be a string');
    const value = input.bio.trim();
    if (value.length > 300 || anyBlocked([value])) throw new ValidationError('invalid_bio');
    patch.bio = value || null;
  }
  const avatarPreset = Object.hasOwn(input,'avatarPreset') ? input.avatarPreset : input.avatar_preset;
  if (Object.hasOwn(input,'avatarPreset') || Object.hasOwn(input,'avatar_preset')) {
    if (avatarPreset == null || avatarPreset === '') patch.avatar_preset = null;
    else {
      const value = requiredString(avatarPreset,'avatarPreset',1,20);
      if (!MANAGED_AVATAR_PRESETS.includes(value as typeof MANAGED_AVATAR_PRESETS[number])) throw new ValidationError('invalid_avatar_preset');
      patch.avatar_preset = value;
      patch.avatar_url = null;
    }
  }
  if (!Object.keys(patch).length) throw new ValidationError('managed_profile_update_has_no_fields');
  return patch;
}

export async function updateManagedProfile(luid:string, patch:Record<string,unknown>, actorId:string, reason:string, key:string) {
  const db=adminDb(),profileRef=db.collection('profiles').doc(luid),auditRef=db.collection('admin_audit_log').doc(key);
  const hash=mutationHash(actorId,'managed_profile_update',luid,{patch,reason});
  await db.runTransaction(async tx=>{
    await requirePermission(tx,actorId,'users.managed_profiles.write');
    await requireTargetAccountActive(tx,luid);
    const [audit,profile]=await tx.getAll(auditRef,profileRef);
    if(checkReceipt(audit,hash))return;
    if(!profile.exists||profile.get('deleted_at'))throw new ConflictError('managed_profile_unavailable');
    if(profile.get('admin_managed')!==true)throw new ConflictError('target_not_admin_managed');
    const before=Object.fromEntries(Object.keys(patch).filter(field=>field!=='avatar_url').map(field=>[field,profile.get(field)]));
    const after={...patch};
    const oldAvatar=profile.get('avatar_url');
    if(patch.avatar_url===null&&typeof oldAvatar==='string'&&oldAvatar.startsWith('storage://avatars/')){
      const path=oldAvatar.slice('storage://'.length),match=/^avatars\/([0-9a-f-]{36})\/(current|pending)\/([0-9a-f-]{36})\.jpg$/.exec(path);
      if(match&&match[1]===luid)tx.set(db.collection('avatar_deletions').doc(`${match[3]}_${match[2]}`),{luid,path,next_at:Timestamp.now(),attempts:0});
    }
    tx.update(profileRef,{...patch,updated_at:FieldValue.serverTimestamp()});
    writeAudit(tx,key,{requestHash:hash,actorId,action:'managed_profile_update',resourceType:'user',resourceId:luid,
      before,after,reason,permissionKey:'users.managed_profiles.write',riskLevel:'sensitive'});
  });
}

export async function createManagedUser(input:{handle:string;displayName:string;email?:string;bio?:string|null;avatarPreset?:string|null},actorId:string,reason:string,key:string){
  const normalized=normalizeManagedUser(input),{handle,displayName,email,bio,avatarPreset}=normalized;
  const db=adminDb(),uid='admin-managed-'+derivedKey(key,'identity'),luid=luidForUid(uid);
  const hash=mutationHash(actorId,'managed_user_create',luid,{...normalized,reason});
  const job=db.collection('admin_user_creations').doc(key);
  await db.runTransaction(async tx=>{
    await requirePermission(tx,actorId,'users.create');
    const [existing,reservation,deletion]=await tx.getAll(job,db.collection('handles').doc(handle),db.collection('account_deletion_jobs').doc(luid));
    if(deletion.exists)throw new ConflictError('account_deleting');
    if(checkReceipt(existing,hash))return;
    if(reservation.exists&&reservation.get('luid')!==luid)throw new ConflictError('handle_taken');
    tx.create(job,{request_hash:hash,uid,luid,handle,status:'reserved',actor_id:actorId,created_at:FieldValue.serverTimestamp()});
    tx.set(reservation.ref,{luid,creation_job:key,created_at:FieldValue.serverTimestamp()});
  });
  const completed = await db.collection('admin_audit_log').doc(key).get();
  if (checkReceipt(completed, hash)) return {id:luid,handle};
  const user = await getManagedAuth({ uid, email, displayName, job, handle, key });
  if(!user.disabled || user.emailVerified)throw new ConflictError('managed_identity_changed');
  await adminAuth().setCustomUserClaims(uid,{...user.customClaims,luid});
  await db.runTransaction(async tx=>{
    await requirePermission(tx,actorId,'users.create');
    const [audit,profile,deletion,reservation]=await tx.getAll(db.collection('admin_audit_log').doc(key),db.collection('profiles').doc(luid),db.collection('account_deletion_jobs').doc(luid),db.collection('handles').doc(handle));
    if(checkReceipt(audit,hash))return;
    if(deletion.exists||reservation.get('luid')!==luid)throw new ConflictError('identity_reservation_changed');
    if(profile.exists)throw new ConflictError('profile_already_exists');
    const data={id:luid,handle,display_name:displayName,avatar_url:null,avatar_preset:avatarPreset,bio,follower_count:0,following_count:0,public_post_count:0,
      suspended:false,deleted_at:null,admin_managed:true,created_at:FieldValue.serverTimestamp(),updated_at:FieldValue.serverTimestamp()};
    tx.create(profile.ref,data);tx.set(db.collection('account_access').doc(luid),{state:'active'});
    // Profiles are readable by every signed-in user; which admin made the identity stays server-only.
    tx.set(db.collection('users_private').doc(luid),{uid,email:email||null,auth_provider:'admin_managed',identity_verified:false,created_by_admin:actorId});
    tx.update(job,{status:'completed'});
    writeAudit(tx,key,{requestHash:hash,actorId,action:'managed_user_create',resourceType:'user',resourceId:luid,after:{handle,admin_managed:true},reason,permissionKey:'users.create',riskLevel:'critical'});
  });
  return {id:luid,handle};
}
