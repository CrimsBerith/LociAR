import { chunks, forEachSequential, readPages } from './async';
import { scalarText } from './values';
import { onCall } from 'firebase-functions/v2/https';
import { db, requireCaller, HttpsError, ENFORCE_APP_CHECK, MAP_READ_MAX_INSTANCES, READ_MEMORY, Timestamp, FieldValue, isUUID } from './core';
import { isPublicActive } from './counters';
import { distanceMeters, geohashCoverPrefixes } from './geo';
import { info } from 'firebase-functions/logger';
import { requireActiveAccount, requireActiveAccountNow } from './profileGuard';
import { createHash, randomUUID } from 'node:crypto';
import { rankForDiscover } from './discoverRanking';
import { anonymousGeometry, anonymousIdentity, publicEditData } from './anonymous';
import { campaignOffer, ownCampaignOffers } from './campaigns';
import { denseLocks, spotSettings } from './denseSpots';
import { mapNoteGroups, withLocationCounts } from './mapNoteGroups';
import { validCoordinates, UNLOCK_TTL_MS, SPOT_JOIN_RADIUS_M, SPOT_MEMBERSHIP_VERSION, type Fix } from './placeNoteRules';
import { postHiddenByBlocks, type BlockSets } from './visibility';
import { MEMORY_LIMITS_ENABLED, WindowLimiter } from './memoryLimits';
import { reasonError } from './errors';
import { nextMapGroupQuota, type MapGroupQuota } from './limits';
import { warn } from 'firebase-functions/logger';
import { geohashIndexReady, mapCellCandidates, mapCellsAuthorFenced, mapCellsEnabled, MAP_CELL_MAX_RADIUS_M } from './mapCells';

/**
 * The app asks for 120 m (AR) and 1 km (map). Larger areas are clamped and each request scans a
 * bounded number of rows, so a scripted client cannot turn one call into thousands of billed reads.
 */
export const MAX_NEARBY_RADIUS_M = 5_000;
export const MAX_NEARBY_SCAN = 5_000;
const nearbyLimiter = new WindowLimiter(30, 60_000);
const edgePageLimiter = new WindowLimiter(60, 60_000);
/** Profile, single-note and feed reads: each costs the block lists plus up to ~150 documents. Generous for
 * browsing; checked before any read so a refused call costs nothing. */
export const CONTENT_READ_LIMIT = 120;
const contentReadLimiter = new WindowLimiter(CONTENT_READ_LIMIT, 60_000);
const CONTENT_READ_MODES = new Set(['profile', 'single', 'discover', 'creator']);

/** Throws `rate_limited` once a user passes the per-minute budget for the costly read modes. Other modes have their own limits. */
export function checkContentReadRate(mode: string, luid: string, limiter: WindowLimiter = contentReadLimiter, enabled = MEMORY_LIMITS_ENABLED, now = Date.now()): void {
  if (enabled && CONTENT_READ_MODES.has(mode) && !limiter.allow(luid, now)) {
    throw reasonError('resource-exhausted', 'Too many content requests; try again shortly', 'rate_limited');
  }
}

/** Identity blocks work in both directions; an anonymous mute only for the viewer who set it.
 * Projected to the one id field each query needs; not cached, so a new block applies to the next read. */
async function exclusions(luid:string):Promise<BlockSets>{
  const [blocking,blockedBy,muted]=await Promise.all([db.collection('user_blocks').where('blocker_id','==',luid).select('blocked_id').get(),
   db.collection('user_blocks').where('blocked_id','==',luid).select('blocker_id').get(),db.collection('anonymous_blocks').where('blocker_id','==',luid).select('blocked_id').get()]);
  return {identity:new Set([...blocking.docs.map(d=>String(d.get('blocked_id'))),...blockedBy.docs.map(d=>String(d.get('blocker_id')))]),
   muted:new Set(muted.docs.map(d=>String(d.get('blocked_id'))))};
}
async function visibleAuthors(ids:string[],blocked:ReadonlySet<string>){
  const unique=[...new Set(ids)].filter(id=>/^[0-9a-f-]{36}$/.test(id)&&!blocked.has(id));if(!unique.length){ return new Set<string>(); }
  const visible = new Set<string>();
  // Deduplicate across the entire request, then bound RPC batches by unique authors.
  // No authorization result survives this request or hides a later suspension/deletion.
  await forEachSequential(chunks(unique, 100), async batch => {
    const docs=await db.getAll(...batch.flatMap(id=>[db.collection('profiles').doc(id),db.collection('account_deletion_jobs').doc(id)]));
    batch.forEach((id,i)=>{if(docs[i*2].exists&&!docs[i*2].get('deleted_at')&&!docs[i*2].get('suspended')&&!docs[i*2+1].exists) visible.add(id);});
  });
  return visible;
}
/** Account fences for every post, then the block rule that matches the post's kind (visibility.ts). */
async function visiblePosts<T extends FirebaseFirestore.DocumentSnapshot>(docs:T[],blocks:BlockSets,viewer:string):Promise<T[]>{
  const authors=await visibleAuthors(docs.map(d=>String(d.get('creator_id'))),new Set());
  return docs.filter(d=>{const author=String(d.get('creator_id'));return authors.has(author)&&!postHiddenByBlocks(viewer,author,d.get('is_anonymous')===true,blocks);});
}
function json(value:unknown):unknown{
  if(value instanceof Timestamp){ return value.toDate().toISOString(); }if(Array.isArray(value)){ return value.map(json); }
  if(value&&typeof value==='object'){ return Object.fromEntries(Object.entries(value).map(([k,v])=>[k,json(v)])); }return value??null;
}
function embedded(value:unknown){try{return typeof value==='string'?JSON.parse(value):value??null;}catch{return null;}}
/** Public post bodies are readable anywhere; map summaries still omit bodies until opened. */
function row(doc:FirebaseFirestore.DocumentSnapshot, viewerId:string){
 const p=doc.data()!, anonymous=p.is_anonymous===true;
 const geometry=(value:unknown)=>anonymous?anonymousGeometry(embedded(value),doc.id):embedded(value);
 return json({id:doc.id,...anonymousIdentity(doc.id,p.creator_id,viewerId,anonymous),
 creator_handle:anonymous?null:p.creator_handle??null,creator_avatar_url:anonymous?null:p.creator_avatar_url??null,created_at:p.created_at,
 pose:geometry(p.pose_json),edit_data:publicEditData(embedded(p.edit_data_json)),content_source:null,
 anchor_bundle:geometry(p.anchor_bundle_json),caption:p.caption??'', status:p.status,visibility:p.visibility,
 age_rating:p.age_rating??'all',views_count:p.views_count??0,likes_count:p.likes_count??0,comments_count:p.comments_count??0,note_kind:p.note_kind??null,notify_radius_m:p.notify_radius_m??null,push_state:p.push_state??null,admin_managed:p.admin_managed===true});
}
const rows=async(docs:FirebaseFirestore.DocumentSnapshot[],viewerId:string)=>docs.map(d=>row(d,viewerId));
const fingerprint=(scope:unknown)=>createHash('sha256').update(JSON.stringify(scope)).digest('hex');
function cursor(doc:FirebaseFirestore.QueryDocumentSnapshot,scope:string){const date=doc.get('created_at');if(!(date instanceof Timestamp)){ throw new HttpsError('failed-precondition','Post timestamp unavailable'); }return Buffer.from(JSON.stringify({scope,id:doc.id,seconds:date.seconds,nanos:date.nanoseconds})).toString('base64url');}
function decode(value:unknown,scope:string):{id:string;date:Timestamp}|null{
 if(value==null){ return null; }try{if(typeof value!=='string'||value.length>2048||!/^[A-Za-z0-9_-]+$/.test(value)){ throw new Error('Invalid public-content cursor'); }const c=JSON.parse(Buffer.from(value,'base64url').toString());
 if(c.scope!==scope||typeof c.id!=='string'||!c.id||c.id.includes('/')||!Number.isInteger(c.seconds)||!Number.isInteger(c.nanos)||c.nanos<0||c.nanos>=1e9){ throw new Error('Invalid public-content cursor'); }return{id:c.id,date:new Timestamp(c.seconds,c.nanos)};
 }catch{throw new HttpsError('invalid-argument','Invalid page cursor');}}
/** Public projections apply both block directions, legacy age checks and permanent deletion
 * fences. Incoming block records themselves never become readable by another client. */
export const readPublicContent=onCall({enforceAppCheck:ENFORCE_APP_CHECK,maxInstances:MAP_READ_MAX_INSTANCES,timeoutSeconds:60,memory:READ_MEMORY},async request=>{
 const caller=requireCaller(request);const body=(request.data??{})as Record<string,unknown>,mode=scalarText(body.mode??'discover');
 if (mode === 'own_receipt') return readOwnReceipt(body, caller.luid);
 // eligible_authors and search_profiles were retired on 14 Dec 2026: no app build (1.0.0 build 6 onward)
 // called them, and each read up to 200 documents per call.
 if (!['profile', 'single', 'nearby', 'map_groups', 'map_group', 'saved', 'collection', 'comments', 'discover', 'creator', 'blocked'].includes(mode)) {
   throw new HttpsError('invalid-argument', 'Invalid content mode');
 }
 checkContentReadRate(mode, caller.luid);
 // Read-only fence (no transaction), fetched together with the block lists it gates.
 const active = requireActiveAccountNow(caller.luid);
 if (mode === 'saved' || mode === 'collection') { await active; return readEdgePage(body, caller.luid, mode === 'collection'); }
 if (mode === 'blocked') { await active; return readBlockedProfiles(caller.luid); }
 const [fence, lists] = await Promise.allSettled([active, exclusions(caller.luid)]);
 if (fence.status === 'rejected') throw fence.reason; // an inactive account's error wins
 if (lists.status === 'rejected') throw lists.reason;
 const blocked = lists.value;
 switch (mode) {
 case 'profile': return readProfile(body, blocked);
 case 'comments': return readComments(body, caller.luid, blocked);
 case 'single': return readSinglePost(body, caller.luid, blocked);
 case 'nearby': return readNearbyPosts(body, caller.luid, blocked);
 case 'map_groups': return readMapGroups(body, caller.luid, blocked);
 case 'map_group': return readMapGroup(body, caller.luid, blocked);
 default: return readFeed(body, caller.luid, blocked, mode);
 }
});

function campaignRow(p:FirebaseFirestore.DocumentData){return json({id:p.id,creator_id:p.creator_id,creator_handle:p.creator_handle,
 created_at:p.created_at,pose:embedded(p.pose_json),edit_data:embedded(p.edit_data_json),content_source:null,
 anchor_bundle:embedded(p.anchor_bundle_json),caption:p.caption,status:'active',visibility:'private',age_rating:'all',
 views_count:p.views_count,likes_count:0,comments_count:0,is_anonymous:false,sponsorship:p.sponsorship});}


async function readOwnReceipt(body: Record<string, unknown>, luid: string) {
const id=scalarText(body.postId??'');if(!/^[0-9a-f-]{36}$/.test(id)){ throw new HttpsError('invalid-argument','Invalid post ID'); }
  return await db.runTransaction(async tx=>{
   await requireActiveAccount(tx,luid);const post=await tx.get(db.collection('posts').doc(id));
   return {receipt:post.exists&&post.get('creator_id')===luid?{postID:id,status:post.get('status'),placementState:post.get('placement_state')??null,idempotentReplay:true}:null};
  });
}

/** Upper bound of the caller's own block list served to the Blocked accounts screen. */
export const BLOCKED_LIST_LIMIT = 200;

/**
 * The caller's own identity blocks with the minimum needed to recognise them: handle and preset avatar.
 * Rules hide a blocked profile from the client, so the list is projected here. Blocks against the caller
 * and anonymous mutes are never listed; photos, bios and counters are not returned.
 */
async function readBlockedProfiles(luid: string) {
  const blocks = await db.collection('user_blocks').where('blocker_id', '==', luid).limit(BLOCKED_LIST_LIMIT).get();
  const ids = [...new Set(blocks.docs.map(doc => String(doc.get('blocked_id') ?? '').toLowerCase()).filter(isUUID))];
  const profiles = ids.length ? await db.getAll(...ids.map(id => db.collection('profiles').doc(id))) : [];
  return { profiles: profiles.map((profile, i) => {
    const live = profile.exists && !profile.get('deleted_at');
    const handle = live ? profile.get('handle') : null;
    const preset = live ? profile.get('avatar_preset') : null;
    return { id: ids[i], handle: typeof handle === 'string' && handle ? handle : null, avatar_preset: typeof preset === 'string' ? preset : null };
  }) };
}

async function readProfile(body: Record<string, unknown>, blocked: BlockSets) {
const id=scalarText(body.creatorId??'');if(!/^[0-9a-f-]{36}$/.test(id)||blocked.identity.has(id)){ return{profile:null}; }
  // The same fence as visibleAuthors, with the profile read once.
  const [doc,deleting]=await db.getAll(db.collection('profiles').doc(id),db.collection('account_deletion_jobs').doc(id));
  if(!doc.exists||doc.get('deleted_at')||doc.get('suspended')||deleting.exists){ return{profile:null}; }const p=doc.data()!;
  return{profile:json({id,handle:p.handle,avatar_url:p.avatar_url??null,avatar_preset:p.avatar_preset??null,bio:p.bio??null,public_post_count:p.public_post_count??0,follower_count:p.follower_count??0,following_count:p.following_count??0})};
}

/** Comment bodies are filtered before crossing the network. Identity blocks apply to
 * commenters; anonymous mutes never change this attributed-comment surface.
 */
async function readComments(body: Record<string, unknown>, luid: string, blocked: BlockSets) {
  if (MEMORY_LIMITS_ENABLED && !edgePageLimiter.allow(luid)) throw reasonError('resource-exhausted', 'Too many list requests', 'rate_limited');
  const postId = scalarText(body.postId ?? '');
  if (!isUUID(postId)) throw new HttpsError('invalid-argument', 'Invalid post ID');
  await requireCommentPostAccess(postId, luid, blocked.identity);
  const query = await commentPageQuery(postId, luid, body.cursor);
  const page = await query.limit(16).get(), raw = page.docs.slice(0, 15);
  const eligible = await visibleAuthors(raw.map(doc => String(doc.get('user_id'))), blocked.identity);
  const comments = raw.filter(doc => isUUID(doc.id) && eligible.has(String(doc.get('user_id')))
    && typeof doc.get('text') === 'string' && doc.get('created_at') instanceof Timestamp).map(doc => ({
    id: doc.id, post_id: postId, user_id: doc.get('user_id'), username: doc.get('username') ?? 'loci',
    text: doc.get('text'), created_at: doc.get('created_at').toDate().toISOString(),
  }));
  let next: string | null = null;
  const last = raw.at(-1);
  if (page.size > 15 && last) {
    // A random server-side cursor advances even through fully hidden pages without
    // exposing a blocked comment's ID/text in a decodable client cursor.
    next = randomUUID();
    await db.collection('dense_spot_unlocks').doc(`${luid}_comments_${next}`).set({
      kind: 'comment_page', owner_luid: luid, post_id: postId, comment_id: last.id,
      created_at_cursor: last.get('created_at'), expires_at: Timestamp.fromMillis(Date.now() + 30 * 60_000),
    });
  }
  return { comments, next };
}

async function requireCommentPostAccess(postId: string, luid: string, blocked: ReadonlySet<string>) {
  const post = await db.collection('posts').doc(postId).get();
  const author = post.get('creator_id');
  if (!post.exists || !isPublicActive(post.data()) || !(await visibleAuthors([author], new Set())).has(author)
    || post.get('is_anonymous') !== true && blocked.has(author)) throw new HttpsError('permission-denied', 'Comments unavailable');
  if (post.get('note_kind') === 'location' && author !== luid) {
    const grant = await db.collection('dense_spot_unlocks').doc(`${luid}_note_${postId}`).get();
    if (grant.get('kind') !== 'note_read' || !(grant.get('expires_at') instanceof Timestamp)
      || grant.get('expires_at').toMillis() <= Date.now()) throw new HttpsError('permission-denied', 'Comments unavailable');
  }
}

async function commentPageQuery(postId: string, luid: string, cursor: unknown) {
  let query = db.collection('comments').where('post_id', '==', postId).orderBy('created_at', 'desc').orderBy('__name__', 'desc');
  if (cursor != null) {
    if (!isUUID(cursor)) throw new HttpsError('invalid-argument', 'Invalid comment cursor');
    const position = await db.collection('dense_spot_unlocks').doc(`${luid}_comments_${cursor}`).get();
    if (position.get('kind') !== 'comment_page' || position.get('owner_luid') !== luid || position.get('post_id') !== postId
      || !(position.get('expires_at') instanceof Timestamp) || position.get('expires_at').toMillis() <= Date.now()
      || !(position.get('created_at_cursor') instanceof Timestamp) || typeof position.get('comment_id') !== 'string') {
      throw new HttpsError('invalid-argument', 'Invalid comment cursor');
    }
    query = query.startAfter(position.get('created_at_cursor'), position.get('comment_id'));
  }
  return query;
}

async function readSinglePost(body: Record<string, unknown>, luid: string, blocked: BlockSets) {
const id=scalarText(body.postId??'');if(!/^[0-9a-f-]{36}$/.test(id)){ throw new HttpsError('invalid-argument','Invalid post ID'); }const p=await db.collection('posts').doc(id).get();
  if(!p.exists){const offer=await db.runTransaction(tx=>campaignOffer(tx,luid,id));return{posts:offer?[campaignRow(offer)]:[],next:null};}
  if(!isPublicActive(p.data())||!(await visiblePosts([p],blocked,luid)).length){ return{posts:[],next:null}; }
  // Map groups hand out note IDs; reading those notes one by one must cost the same per-user budget as a
  // map-group page, or the hourly/daily ledger would not limit bulk reading of note text.
  if(singleReadUsesMapQuota(p.data(),luid)&&!await chargeMapGroupPage(luid)){
    throw reasonError('resource-exhausted','Too many map group reads; try again later','rate_limited');
  }
  return{posts:await rows([p],luid),next:null};
}

/** Page the raw owned edges, then batch the same public projection used by single-post reads.
 * Cursors advance even when every row was removed/blocked/locked; no N-callable fan-out.
 */
async function readEdgePage(body: Record<string, unknown>, luid: string, collection: boolean) {
  if (MEMORY_LIMITS_ENABLED && !edgePageLimiter.allow(luid)) throw reasonError('resource-exhausted', 'Too many list requests', 'rate_limited');
  const collectionId = collection ? scalarText(body.collectionId ?? '') : null;
  if (collection && !isUUID(collectionId)) throw new HttpsError('invalid-argument', 'Invalid collection ID');
  const empty = { posts: [], next: null, edgePageVersion: 1 };
  if (collection) {
    const owned = await db.collection('collections').doc(collectionId!).get();
    if (!owned.exists || owned.get('owner_id') !== luid) return empty;
  }
  const scope = fingerprint({ version: 1, luid, collectionId, mode: collection ? 'collection' : 'saved' });
  let position: { id: string; sort?: number } | null = null;
  if (body.cursor != null) {
    try {
      if (typeof body.cursor !== 'string' || body.cursor.length > 2048 || !/^[\w-]+$/.test(body.cursor)) throw new Error();
      const decoded = JSON.parse(Buffer.from(body.cursor, 'base64url').toString());
      if (decoded.scope !== scope || typeof decoded.id !== 'string' || !decoded.id || decoded.id.includes('/')
        || collection && !Number.isFinite(decoded.sort)) throw new Error();
      position = decoded;
    } catch { throw new HttpsError('invalid-argument', 'Invalid edge cursor'); }
  }
  let query = collection
    ? db.collection('collection_items').where('collection_id', '==', collectionId).where('owner_id', '==', luid).orderBy('sort_order').orderBy('__name__')
    : db.collection('post_saves').where('user_id', '==', luid).orderBy('__name__');
  if (position) query = collection ? query.startAfter(position.sort, position.id) : query.startAfter(position.id);
  const page = await query.limit(16).get(), edges = page.docs.slice(0, 15);
  const ids = [...new Set(edges.map(edge => edge.get('post_id')).filter((id): id is string => isUUID(id)))];
  const documents = ids.length ? await db.getAll(...ids.map(id => db.collection('posts').doc(id))) : [];
  const active = documents.filter(doc => doc.exists && isPublicActive(doc.data()));
  const readable = active.length ? await visiblePosts(active, await exclusions(luid), luid) : [];
  const last = edges.at(-1);
  const next = page.size > 15 && last ? Buffer.from(JSON.stringify({ scope, id: last.id,
    ...(collection ? { sort: last.get('sort_order') } : {}) })).toString('base64url') : null;
  return { posts: await rows(readable, luid), next, edgePageVersion: 1 };
}

type SearchArea = { lat: number; lng: number; radius: number };

/** Validates the requested circle and charges the per-user map limit. */
function searchArea(body: Record<string, unknown>, luid: string, chargeLimit = true): SearchArea {
  const lat=body.latitude,lng=body.longitude,requested=body.radiusMeters;
  if(typeof lat!=='number'||!Number.isFinite(lat)||Math.abs(lat)>90||typeof lng!=='number'||!Number.isFinite(lng)||Math.abs(lng)>180||typeof requested!=='number'||!Number.isFinite(requested)||requested<1||requested>20_000_000){ throw new HttpsError('invalid-argument','Invalid search area'); }
  if(chargeLimit&&MEMORY_LIMITS_ENABLED&&!nearbyLimiter.allow(luid)){ throw reasonError('resource-exhausted','Too many map requests; try again shortly','rate_limited'); }
  return { lat, lng, radius: Math.min(requested, MAX_NEARBY_RADIUS_M) };
}

async function nearbyDocuments(body: Record<string, unknown>, luid: string, blocked: BlockSets, chargeLimit = true) {
  return scanNearby(searchArea(body, luid, chargeLimit), luid, blocked);
}

/** Bounded range scan over posts: areas the map index does not serve, and the fallback until it is complete. */
async function scanNearby({ lat, lng, radius }: SearchArea, luid: string, blocked: BlockSets) {
const started=Date.now();
  // Turned on only after every legacy coordinate has been backfilled and verified.
  // Polar/whole-Earth searches retain the complete latitude-range fallback.
  // Cached per instance for a minute, like the map-cell flags in the same document.
  const migrated=await geohashIndexReady();
  const prefixes=migrated?geohashCoverPrefixes(lat,lng,radius):[];
  const delta=radius/6_371_008.8*180/Math.PI;
  const queries=prefixes.length?prefixes.map(prefix=>db.collection('posts').orderBy('geohash').orderBy('__name__').startAt(prefix).endAt(prefix+'\uf8ff'))
   :[db.collection('posts').where('lat','>=',Math.max(-90,lat-delta)).where('lat','<=',Math.min(90,lat+delta)).orderBy('lat').orderBy('__name__')];
  let scanned=0;const candidates=new Map<string,FirebaseFirestore.QueryDocumentSnapshot>();
  await forEachSequential(queries, async (base) => {
   const pages = readPages(async (last: FirebaseFirestore.QueryDocumentSnapshot | undefined) => {
    if (scanned >= MAX_NEARBY_SCAN) {
     info('nearby_query', { strategy: prefixes.length ? 'geohash' : 'latitude', scanned, elapsedMs: Date.now() - started, complete: false });
     throw new HttpsError('resource-exhausted', 'Search area is too dense; reduce the radius');
    }
    const limit = Math.min(250, MAX_NEARBY_SCAN - scanned);
    const page = await (last ? base.startAfter(last) : base).limit(limit).get();
    scanned += page.size;
    return { value: page, next: page.size < limit ? undefined : page.docs.at(-1) };
   });
   for await (const page of pages) {
    for (const doc of page.docs) {
     if (nearbyCandidate(doc, luid, lat, lng, radius)) candidates.set(doc.id, doc);
    }
   }
  });
  const found=[...candidates.values()];
  const matches=await visiblePosts(found, blocked, luid);
  // Distance selects the nearby set; popularity orders notes at a place in the native panel.
  matches.sort((a,b)=>distanceMeters(lat,lng,a.get('lat'),a.get('lng'))-distanceMeters(lat,lng,b.get('lat'),b.get('lng'))||Number(b.get('likes_count')??0)-Number(a.get('likes_count')??0)||a.id.localeCompare(b.id));
  info('nearby_query',{strategy:prefixes.length?'geohash':'latitude',scanned,matches:matches.length,elapsedMs:Date.now()-started,complete:true});
  return { matches, physical: found, lat, lng, radius };
}

/**
 * Public posts in the circle from the map cell index (mapCells.ts), after account fences and the block
 * rule for each post's kind. Null when the index is not complete yet, the area is too large or a cell
 * overflowed; the caller then scans posts.
 */
/**
 * `recheck`: the caller re-reads and re-fences every row it returns (nearby bodies), so the per-author
 * profile reads here would be spent twice. Map summaries return no bodies; they rely on the index's own
 * author fence once a full pass has built it (mapCellsAuthorFenced), and fence here until then.
 */
async function indexedNearby({ lat, lng, radius }: SearchArea, luid: string, blocked: BlockSets, recheck = false) {
  if (!(await mapCellsEnabled())) return null;
  const found = await mapCellCandidates(lat, lng, radius);
  if (!found || found.overflow.length) return null;
  const fenceHere = !recheck && !(await mapCellsAuthorFenced());
  const authors = fenceHere ? await visibleAuthors(found.candidates.map(c => c.creatorId), new Set()) : null;
  const visible = found.candidates.filter(c => (!authors || authors.has(c.creatorId)) && !postHiddenByBlocks(luid, c.creatorId, c.anonymous, blocked));
  info('nearby_query', { strategy: 'map_cells', candidates: found.candidates.length, matches: visible.length, authorReads: authors ? 2 * new Set(found.candidates.map(c => c.creatorId)).size : 0 });
  return visible;
}

/** The viewer's own posts that are not public and active (in review, flagged, friends-only, private). */
async function ownUnlistedNearby({ lat, lng, radius }: SearchArea, luid: string) {
  const posts = db.collection('posts').where('creator_id', '==', luid);
  const [review, unlisted] = await Promise.all([
    posts.where('status', 'in', ['pending_review', 'flagged']).orderBy('created_at', 'desc').limit(500).get(),
    posts.where('status', '==', 'active').where('visibility', 'in', ['friends', 'private']).orderBy('created_at', 'desc').limit(500).get()]);
  return [...review.docs, ...unlisted.docs].filter(doc => nearbyCandidate(doc, luid, lat, lng, radius));
}

const byDistanceThenLikes = (lat: number, lng: number) => (a: FirebaseFirestore.DocumentSnapshot, b: FirebaseFirestore.DocumentSnapshot) =>
  distanceMeters(lat, lng, a.get('lat'), a.get('lng')) - distanceMeters(lat, lng, b.get('lat'), b.get('lng'))
  || Number(b.get('likes_count') ?? 0) - Number(a.get('likes_count') ?? 0) || a.id.localeCompare(b.id);

const NEARBY_PAGE = 100;

function selectNearbyPage(matches: FirebaseFirestore.DocumentSnapshot[], luid: string, includeOwnNearby: boolean) {
  const selected = new Map(matches.slice(0, NEARBY_PAGE).map(post => [post.id, post]));
  if (includeOwnNearby) {
    const own = matches.filter(post => post.get('creator_id') === luid).sort((a, b) =>
      Number(b.get('created_at')?.toMillis?.() ?? 0) - Number(a.get('created_at')?.toMillis?.() ?? 0) || a.id.localeCompare(b.id));
    own.slice(0, 50).forEach(post => selected.set(post.id, post));
  }
  return [...selected.values()];
}

/**
 * The nearest 100 posts. With the index only those rows (and posts tied with the 100th on distance,
 * which popularity then orders) are read, then re-checked live before their bodies are returned.
 */
async function nearbyPage(area: SearchArea, luid: string, blocked: BlockSets, includeOwnNearby: boolean) {
  const indexed = await indexedNearby(area, luid, blocked, true);
  if (!indexed) {
    const { matches } = await scanNearby(area, luid, blocked);
    return { page: selectNearbyPage(matches, luid, includeOwnNearby), total: matches.length };
  }
  const own = await ownUnlistedNearby(area, luid);
  const ownIds = new Set(own.map(doc => doc.id));
  type Ranked = { id: string; distance: number; doc?: FirebaseFirestore.QueryDocumentSnapshot };
  const ranked: Ranked[] = [...indexed.filter(c => !ownIds.has(c.id)).map(c => ({ id: c.id, distance: distanceMeters(area.lat, area.lng, c.lat, c.lng) })),
    ...own.map(doc => ({ id: doc.id, distance: distanceMeters(area.lat, area.lng, doc.get('lat'), doc.get('lng')), doc }))]
    .sort((a, b) => a.distance - b.distance || a.id.localeCompare(b.id));
  const cutoff = ranked[NEARBY_PAGE - 1]?.distance ?? Infinity;
  const ownCandidateIds = new Set([...ownIds, ...indexed.filter(c => c.creatorId === luid).map(c => c.id)]);
  const chosen = ranked.filter((entry, index) => index < NEARBY_PAGE || entry.distance === cutoff || includeOwnNearby && ownCandidateIds.has(entry.id));
  const fetched: FirebaseFirestore.DocumentSnapshot[] = [];
  await forEachSequential(chunks(chosen.filter(entry => !entry.doc), 100), async batch => {
    fetched.push(...await db.getAll(...batch.map(entry => db.collection('posts').doc(entry.id))));
  });
  const live = [...fetched.filter(doc => doc.exists && isPublicActive(doc.data()) && validCoordinates(doc.get('lat'), doc.get('lng'))
    && distanceMeters(area.lat, area.lng, doc.get('lat'), doc.get('lng')) <= area.radius),
    ...chosen.flatMap(entry => entry.doc ? [entry.doc] : [])];
  const matches = (await visiblePosts(live, blocked, luid)).sort(byDistanceThenLikes(area.lat, area.lng));
  const page = selectNearbyPage(matches, luid, includeOwnNearby);
  return { page, total: ranked.length };
}

async function readNearbyPosts(body: Record<string, unknown>, luid: string, blocked: BlockSets) {
  const area = searchArea(body, luid);
  const { page, total } = await nearbyPage(area, luid, blocked, body.includeOwnNearby === true);
  const offers = await ownCampaignOffers(luid, area.lat, area.lng, area.radius);
  return { posts: [...await rows(page, luid), ...offers.map(campaignRow)], next: null, total: total + offers.length };
}

async function readMapGroups(body: Record<string, unknown>, luid: string, blocked: BlockSets) {
  const area = searchArea({ ...body, radiusMeters: Math.min(Number(body.radiusMeters), MAP_CELL_MAX_RADIUS_M) }, luid);
  // The index answers from a few cell documents; the scan fallback reads every post in range.
  const indexed = await indexedNearby(area, luid, blocked);
  const points = indexed ? indexed.map(c => ({ id: c.id, lat: c.lat, lng: c.lng, spotId: c.spotId ?? undefined, locationNote: c.locationNote }))
    : (await scanNearby(area, luid, blocked)).matches.filter(d => isPublicActive(d.data())).map(d => ({ id: d.id, lat: d.get('lat'), lng: d.get('lng'), spotId: d.get('spot_id'), locationNote: d.get('note_kind') === 'location' }));
  // Per-group location-note count lets the map's AR / location filter work on summaries.
  const groups = withLocationCounts(mapNoteGroups(points), points);
  const { unlockRadius } = await spotSettings();
  // No caption, media, author or likes are returned by the map-summary surface.
  return { groups, unlockRadius, summaryVersion: 1, complete: true,
    coverage: { latitude: area.lat, longitude: area.lng, radiusMeters: area.radius } };
}

const MAP_GROUP_ID = /^(spot|post):([0-9a-f-]{36})$/;
const POST_ID = /^[0-9a-f-]{36}$/;
const MAP_GROUP_MEMBERSHIP_VERSION = SPOT_MEMBERSHIP_VERSION;

/** Resolve a stale small-group identity through its current anchor membership. */
export async function visibleMapDocuments(docs: FirebaseFirestore.DocumentSnapshot[], luid: string, blocked: BlockSets) {
  return visiblePosts(docs.filter(d => d.exists && isPublicActive(d.data())
    && validCoordinates(d.get('lat'), d.get('lng'))), blocked, luid);
}

async function visibleMapAnchor(id: string, hints: string[], luid: string, blocked: BlockSets) {
  const anchor = await db.collection('posts').doc(id).get();
  // Geometry is physical, not viewer-dependent. A block may remove a returned row, never
  // choose a new centre that grants access to someone else's anonymous note.
  if (anchor.exists && isPublicActive(anchor.data()) && validCoordinates(anchor.get('lat'), anchor.get('lng'))) return anchor;
  // Hints choose an eligible replacement only; all membership is still server-derived.
  const replacements: FirebaseFirestore.DocumentSnapshot[] = [];
  await forEachSequential(chunks(hints.filter(value => value !== id), 100), async ids => {
    replacements.push(...await db.getAll(...ids.map(value => db.collection('posts').doc(value))));
  });
  const visible = await visibleMapDocuments(replacements, luid, blocked);
  visible.sort((a, b) => a.id.localeCompare(b.id, 'en'));
  return visible[0];
}

async function mapGroupDocuments(groupId: string, hints: string[], luid: string, blocked: BlockSets) {
  const group = MAP_GROUP_ID.exec(groupId)!;
  let canonicalId = groupId;
  let anchorId: string | undefined;
  let found: FirebaseFirestore.DocumentSnapshot[] = [];
  if (group[1] === 'post') {
    const anchor = await visibleMapAnchor(group[2], hints, luid, blocked);
    if (!anchor) return { canonicalId, allowed: [], candidateCount: 0, summary: null };
    anchorId = anchor.id;
    canonicalId = `post:${anchor.id}`;
    const spot = anchor.get('spot_id');
    if (typeof spot === 'string' && POST_ID.test(spot)) canonicalId = `spot:${spot}`;
    else {
      // Membership is server-derived. A side-panel singleton or an outdated client member
      // list cannot silently omit the other notes belonging to this real place.
      const { physical } = await nearbyDocuments({ latitude: anchor.get('lat'), longitude: anchor.get('lng'),
        radiusMeters: SPOT_JOIN_RADIUS_M }, luid, blocked, false);
      const assigned = physical.find(d => d.id === anchor.id)?.get('spot_id');
      if (typeof assigned === 'string' && POST_ID.test(assigned)) canonicalId = `spot:${assigned}`;
      else found = physical.filter(d => !d.get('spot_id'));
    }
  }
  if (canonicalId.startsWith('spot:')) {
    const snapshot = await db.collection('posts').where('spot_id', '==', canonicalId.slice(5)).limit(MAX_NEARBY_SCAN + 1).get();
    if (snapshot.size > MAX_NEARBY_SCAN) throw new HttpsError('resource-exhausted', 'Map group is too large');
    found = snapshot.docs;
  }
  // Split old broad spots in memory only. Reading a map never migrates persisted membership.
  // Partition before visibility: profile blocks cannot move an anonymous group's access circle.
  const physical = found.filter(d => d.exists && isPublicActive(d.data()) && validCoordinates(d.get('lat'), d.get('lng')));
  const groups = mapNoteGroups(physical.map(d => ({ id: d.id, lat: d.get('lat'), lng: d.get('lng'), spotId: d.get('spot_id') })));
  const canonical = groups.find(g => anchorId ? g.post_ids.includes(anchorId) : g.id === canonicalId) ?? null;
  canonicalId = canonical?.id ?? canonicalId;
  const members = new Set(canonical?.post_ids ?? []);
  const allowed = await visibleMapDocuments(physical.filter(d => members.has(d.id)), luid, blocked);
  const summary = canonical && allowed.length ? { ...canonical, count: allowed.length, post_ids: allowed.map(d => d.id) } : null;
  return { canonicalId, allowed, candidateCount: found.length, summary };
}

function mapGroupPageInput(body: Record<string, unknown>) {
  const requestedId = body.groupId;
  const offset = body.offset ?? 0, token = body.pageToken, hints = body.postIds ?? [], pageSize = body.pageSize ?? 50;
  if (typeof requestedId !== 'string' || !MAP_GROUP_ID.test(requestedId)
    || !Number.isSafeInteger(offset) || Number(offset) < 0 || Number(offset) > MAX_NEARBY_SCAN
    || (token != null && (typeof token !== 'string' || !POST_ID.test(token))) || (Number(offset) > 0 && !token)
    || !Number.isSafeInteger(pageSize) || Number(pageSize) < 1 || Number(pageSize) > 50
    || !Array.isArray(hints) || hints.length > MAX_NEARBY_SCAN || hints.some(id => typeof id !== 'string' || !POST_ID.test(id))) {
    throw new HttpsError('invalid-argument', 'Invalid map group page');
  }
  return { requestedId, offset: Number(offset), token: typeof token === 'string' ? token : undefined, hints, pageSize: Number(pageSize) };
}

async function mapGroupSession(luid: string, requestedId: string, token: string | undefined) {
  if (!token) return undefined;
  const session = await db.collection('map_group_sessions').doc(token).get();
  if (!session.exists || session.get('owner_luid') !== luid
    || session.get('membership_version') !== MAP_GROUP_MEMBERSHIP_VERSION
    || ![session.get('requested_group_id'), session.get('group_id')].includes(requestedId)
    || !(session.get('expires_at') instanceof Timestamp) || session.get('expires_at').toMillis() <= Date.now()) {
    throw new HttpsError('failed-precondition', 'Map group page expired; refresh the group');
  }
  return session;
}

/**
 * Counts one map-group page in the user's server-only ledger (`map_read_quota/{luid}`, TTL) and returns false once
 * the hour or day budget is used. A ledger error fails open: the per-instance limiter still applies.
 */
/** A location note someone else wrote: what the map-group ledger budgets. Own notes and AR posts are not charged. */
export function singleReadUsesMapQuota(post: FirebaseFirestore.DocumentData | undefined, luid: string): boolean {
  return post?.note_kind === 'location' && post.creator_id !== luid;
}

export async function chargeMapGroupPage(luid: string, nowMs = Date.now()): Promise<boolean> {
  const ref = db.collection('map_read_quota').doc(luid);
  try {
    return await db.runTransaction(async tx => {
      const quota = await tx.get(ref);
      const step = nextMapGroupQuota(quota.data() as MapGroupQuota | undefined, nowMs);
      if (step.allowed) {
        tx.set(ref, { owner_luid: luid, ...step.next, expires_at: Timestamp.fromMillis(nowMs + 2 * 86_400_000) });
      }
      return step.allowed;
    });
  } catch (error) {
    warn('map_read_quota_failed', { code: (error as { code?: unknown })?.code ?? null });
    return true;
  }
}

async function readMapGroup(body: Record<string, unknown>, luid: string, blocked: BlockSets) {
  const started = Date.now();
  const { requestedId, offset, token, hints, pageSize } = mapGroupPageInput(body);
  if (MEMORY_LIMITS_ENABLED && !nearbyLimiter.allow(luid)) throw reasonError('resource-exhausted', 'Too many map requests; try again shortly', 'rate_limited');
  if (!await chargeMapGroupPage(luid)) throw reasonError('resource-exhausted', 'Too many map group reads; try again later', 'rate_limited');
  const session = await mapGroupSession(luid, requestedId, token);
  const { canonicalId, allowed, candidateCount, summary: group } = await mapGroupDocuments(session?.get('group_id') ?? requestedId,
    session?.get('post_ids') ?? [...new Set(hints)], luid, blocked);
  if (session && session.get('group_id') !== canonicalId) await session.ref.update({ group_id: canonicalId });
  allowed.sort((a, b) => Number(b.get('likes_count') ?? 0) - Number(a.get('likes_count') ?? 0)
    || (b.get('created_at')?.toMillis?.() ?? 0) - (a.get('created_at')?.toMillis?.() ?? 0) || a.id.localeCompare(b.id, 'en'));
  // Transient post groups can be repartitioned when read from another anchor.
  // Only a persistent spot may supply a shared access area; otherwise each note
  // requires proximity to its own point, independently of the requested group.
  const area = group && canonicalId.startsWith('spot:')
    ? { ...group, id: canonicalId.slice(5), groupId: canonicalId } : undefined;
  // Freeze the ordered IDs, never text or an access grant. Later pages recheck current
  // membership, blocks and account fences before serializing bodies.
  const order: string[] = session ? session.get('post_ids') : allowed.map(d => d.id);
  const byId = new Map(allowed.map(d => [d.id, d]));
  const start = Number(offset), end = start + pageSize;
  const page = order.slice(start, end).flatMap(id => byId.has(id) ? [byId.get(id)!] : []);
  const posts = await rows(page, luid);
  const nextOffset = end < order.length ? end : null;
  let pageToken: string | null = typeof token === 'string' ? token : null;
  if (nextOffset != null && !pageToken) {
    pageToken = randomUUID();
    await db.collection('map_group_sessions').doc(pageToken).set({ owner_luid: luid,
      membership_version: MAP_GROUP_MEMBERSHIP_VERSION,
      requested_group_id: requestedId, group_id: canonicalId, post_ids: order,
      created_at: FieldValue.serverTimestamp(), expires_at: Timestamp.fromMillis(Date.now() + UNLOCK_TTL_MS) });
  }
  // Public reading is location-free. Keep the separate on-site receipt used by comments and
  // eligible note actions: a remote map read must not grant an on-site interaction session.
  const freshFix = body.location as Fix | undefined;
  const locks = await denseLocks(page, luid, freshFix, area);
  const notes = page.filter(post => post.get('note_kind') === 'location' && !locks.has(post.id));
  if (notes.length) {
    const batch = db.batch();
    for (const post of notes) batch.set(db.collection('dense_spot_unlocks').doc(`${luid}_note_${post.id}`), {
      owner_luid: luid, post_id: post.id, kind: 'note_read', created_at: FieldValue.serverTimestamp(),
      expires_at: Timestamp.fromMillis(Date.now() + UNLOCK_TTL_MS),
    });
    await batch.commit();
  }
  info('map_group_page', { candidatePosts: candidateCount, visiblePosts: allowed.length,
    pagePosts: page.length, pageSize, continuation: !!session, elapsedMs: Date.now() - started });
  return { posts, nextOffset, pageToken, total: order.filter(id => byId.has(id)).length, group };
}

async function readFeed(body: Record<string, unknown>, luid: string, blocked: BlockSets, mode: string) {
if(!['discover','creator'].includes(mode)){ throw new HttpsError('invalid-argument','Invalid content mode'); }const creator=mode==='creator'?scalarText(body.creatorId??''):null;
 if(creator&&!(await visibleAuthors([creator],blocked.identity)).has(creator)){ return{posts:[],next:null}; }const scope=fingerprint([luid,mode,creator]),continuation=decode(body.cursor,scope);
 const otherCreator=creator!=null&&creator!==luid;
 let query=db.collection('posts').where('status','==','active').where('visibility','==','public');if(creator){ query=query.where('creator_id','==',creator); }
 if(otherCreator){ query=query.where('is_anonymous','==',false); }
 let ordered=query.orderBy('created_at','desc').orderBy('__name__','desc');if(continuation){ ordered=ordered.startAfter(continuation.date,continuation.id); }
 const page=await ordered.limit(51).get(),documents=page.docs.slice(0,50),allowed=new Set((await visiblePosts(documents,blocked,luid)).map(d=>d.id));
 const visible=documents.filter(d=>isPublicActive(d.data())&&allowed.has(d.id)&&(!otherCreator||d.get('is_anonymous')!==true));
 const raw=documents.at(-1);
 const anchor=visible.at(-1)??(page.size>50&&raw&&(!otherCreator||raw.get('is_anonymous')!==true)?raw:undefined);
 const next=page.size>50&&anchor?cursor(anchor,scope):null;
 const ordering=mode==='discover'&&!continuation?rankForDiscover(visible,d=>({engagement:d.get('engagement_score'),createdAtMs:d.get('created_at') instanceof Timestamp?d.get('created_at').toMillis():null}),Date.now()):visible;
 return{posts:await rows(ordering,luid),next};
}

function nearbyCandidate(doc: FirebaseFirestore.QueryDocumentSnapshot, luid: string, lat: number, lng: number, radius: number): boolean {
 const ownerVisible = doc.get('creator_id') === luid && ['active', 'pending_review', 'flagged'].includes(doc.get('status'))
  && !doc.get('deleted_at') && doc.get('age_rating') !== '18_plus';
 return (isPublicActive(doc.data()) || ownerVisible)
  && distanceMeters(lat, lng, Number(doc.get('lat')), Number(doc.get('lng'))) <= radius;
}
