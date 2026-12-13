import { chunks, forEachSequential } from './async';
import { onCall } from 'firebase-functions/v2/https';
import { onDocumentWritten } from 'firebase-functions/v2/firestore';
import { db, FieldValue, Timestamp, requireCaller, HttpsError, ENFORCE_APP_CHECK, MAP_READ_MAX_INSTANCES, READ_MEMORY, logger } from './core';
import { isPublicActive } from './counters';
import { repairSpotCount, syncSpotMembership } from './denseSpots';
import { refreshArea } from './campaignJourneys';
import { requireActiveAccountNow } from './profileGuard';
import { densityCells, densityQueryPrefixes, geohashBounds, validBox, validCoordinates, DENSITY_PRECISIONS } from './placeNoteRules';
import { MEMORY_LIMITS_ENABLED, WindowLimiter } from './memoryLimits';
import { reasonError } from './errors';
import { mapCellChanged, syncMapCell } from './mapCells';

/** Map pans call readNoteDensity; this bounds a scripted client without writing a quota document. */
const densityLimiter = new WindowLimiter(60, 60_000);

/**
 * Map heat data: one server-only counter per geohash cell at precisions 4-7. Each post keeps a
 * member record of the cells it was counted in, so replays and out-of-order events converge on
 * the post's live state instead of double counting.
 */
const cellRef = (cell: string) => db.collection('note_density').doc(cell);
const memberRef = (postId: string) => db.collection('note_density_members').doc(postId);
const publicRef = (cell: string) => db.collection('public_density').doc(cell);

/**
 * `public_density/{precision}_{cell}`: what readNoteDensity returns for a cell and nothing else, so the app
 * (1.0.2+) reads heat straight from Firestore with its disk cache instead of a callable (owner decision,
 * 9 Dec 2026). Coarse cells (precision <= 6) carry their centre: one member's exact position must not leak
 * through shared heat. Precision 7 carries the members' mean, as readNoteDensity always did. Sums, member
 * counts and post ids stay in the server-only `note_density` row. Rules: signed-in list, no writes.
 */
export function publicDensityRow(row: { precision: number; cell: string; count: number; lat: number; lng: number }) {
  if (!Number.isFinite(row.count) || row.count <= 0 || !(DENSITY_PRECISIONS as readonly number[]).includes(row.precision)) return null;
  const center = row.precision <= 6 ? geohashBounds(row.cell) : { lat: row.lat, lng: row.lng };
  if (!validCoordinates(center.lat, center.lng)) return null;
  return { precision: row.precision, cell: row.cell, count: row.count, lat: center.lat, lng: center.lng };
}

type DensityWriter = {
  set(ref: FirebaseFirestore.DocumentReference, data: FirebaseFirestore.DocumentData): unknown;
  delete(ref: FirebaseFirestore.DocumentReference): unknown;
};

function writePublicDensity(tx: DensityWriter, id: string,
  row: { precision: number; cell: string; count: number; lat: number; lng: number }) {
  const projected = publicDensityRow(row);
  if (projected) tx.set(publicRef(id), projected);
  else tx.delete(publicRef(id));
}

export async function syncNoteDensity(postId: string) {
  await db.runTransaction(async tx => {
    const [post, member] = await tx.getAll(db.collection('posts').doc(postId), memberRef(postId));
    const data = post.data();
    const desired = data && isPublicActive(data) && validCoordinates(data.lat, data.lng) ? densityCells(data.lat, data.lng) : [];
    const previous: string[] = Array.isArray(member.get('cells')) ? member.get('cells') : [];
    const previousLat = member.get('lat'), previousLng = member.get('lng');
    const positioned = validCoordinates(previousLat, previousLng);
    if (sameDensityMembership(desired, previous, member, data)) return;
    const cells = [...new Set([...previous, ...desired])];
    const snapshots = cells.length ? await tx.getAll(...cells.map(cellRef)) : [];
    for (const [index, cell] of cells.entries()) {
      const was = previous.includes(cell);
      const prior = was && positioned ? { lat: previousLat, lng: previousLng } : undefined;
      const current = desired.includes(cell) ? { lat: data!.lat, lng: data!.lng } : undefined;
      const change = densityCellChange(cell, snapshots[index], was, prior, current);
      tx.set(cellRef(cell), change, { merge: true });
      writePublicDensity(tx, cell, change);
    }
    if (desired.length) tx.set(member.ref, { cells: desired, lat: data!.lat, lng: data!.lng, updated_at: FieldValue.serverTimestamp() });
    else tx.delete(member.ref);
  });
}

function sameDensityMembership(desired: string[], previous: string[], member: FirebaseFirestore.DocumentSnapshot,
  data: FirebaseFirestore.DocumentData | undefined) {
  const sameCells = desired.length === previous.length && desired.every(cell => previous.includes(cell));
  if (!sameCells) return false;
  return !desired.length || (validCoordinates(member.get('lat'), member.get('lng'))
    && member.get('lat') === data?.lat && member.get('lng') === data?.lng);
}

type DensityPoint = { lat: number; lng: number };
function densityCellChange(cell: string, old: FirebaseFirestore.DocumentSnapshot, was: boolean,
  prior: DensityPoint | undefined, current: DensityPoint | undefined) {
  const [precision, hash] = cell.split('_');
  const center = geohashBounds(hash);
  const count = Number(old.get('count') ?? 0) + Number(Boolean(current)) - Number(was);
  const coordinateCount = Number(old.get('coordinate_count') ?? 0) + Number(Boolean(current)) - Number(Boolean(prior));
  const sumLat = Number(old.get('sum_lat') ?? 0) + (current?.lat ?? 0) - (prior?.lat ?? 0);
  const sumLng = Number(old.get('sum_lng') ?? 0) + (current?.lng ?? 0) - (prior?.lng ?? 0);
  // Legacy rows keep a cell centre until all their members have real coordinate sums.
  const complete = coordinateCount > 0 && coordinateCount === count;
  return { precision: Number(precision), cell: hash, lat: center.lat, lng: center.lng,
    count, coordinate_count: coordinateCount, sum_lat: sumLat, sum_lng: sumLng,
    ...(complete ? { lat: sumLat / coordinateCount, lng: sumLng / coordinateCount } : {}),
    updated_at: FieldValue.serverTimestamp() };
}

export const onPostDensityWritten = onDocumentWritten({ document: 'posts/{postId}', retry: true, maxInstances: 10 }, async event => {
  const before = event.data?.before.data(), after = event.data?.after.data();
  const counted = (d: FirebaseFirestore.DocumentData | undefined) => d && isPublicActive(d) ? `${d.lat},${d.lng}` : null;
  if (counted(before) !== counted(after)) {
    await syncNoteDensity(event.params.postId);
    await syncSpotMembership(event.params.postId);
    // Old posts may predate the persistent member record. Recounting is redelivery-safe.
    if (typeof before?.spot_id === 'string') await repairSpotCount(before.spot_id);
  }
  // The map index holds public posts' positions; map opening reads it instead of scanning posts.
  if (mapCellChanged(before, after)) await syncMapCell(event.params.postId);
  // Phones nearby refresh their regions when a note starts notifying.
  if (after?.push_state === 'approved' && before?.push_state !== 'approved' && typeof after.lat === 'number') await refreshArea(after.lat, after.lng, 3_000);
  // Like creation indexes its current edge before checking notification approval. A post
  // counter event has no edge identity and can race the final concurrent index update.
});

/**
 * Self-healing pass over every post; also seeds counters for posts older than this feature. Triggers
 * keep counts current, so a daily pass of 500 posts is enough and keeps reads well inside the free
 * daily quota (an hourly pass alone could read more than 50,000 documents a day). Runs from
 * dailyMaintenance (schedules.ts).
 */
export async function reconcileNoteDensity() {
  const state = db.collection('system').doc('note_density_reconcile');
  const cursor = (await state.get()).get('cursor');
  let query = db.collection('posts').orderBy('__name__').limit(500);
  if (typeof cursor === 'string' && cursor) query = query.startAfter(cursor);
  const page = await query.get();
  await forEachSequential(page.docs, async (post) => { await syncNoteDensity(post.id); await syncSpotMembership(post.id); });
  const spotCursor = (await state.get()).get('spot_cursor');
  const base = db.collection('note_spots').orderBy('__name__');
  const spotPage = await (typeof spotCursor === 'string' ? base.startAfter(spotCursor) : base).limit(100).get();
  await forEachSequential(spotPage.docs, async (spot) => { await repairSpotCount(spot.id); });
  const publicCells = await reconcilePublicDensity((await state.get()).get('public_cursor'));
  await state.set({ cursor: page.size === 500 ? page.docs.at(-1)!.id : null,
    spot_cursor: spotPage.size === 100 ? spotPage.docs.at(-1)!.id : null,
    public_cursor: publicCells.next, ...(publicCells.next === null ? { public_pass_at: FieldValue.serverTimestamp() } : {}),
    updated_at: FieldValue.serverTimestamp() });
  logger.info('note density reconcile', { checked: page.size, publicCells: publicCells.checked });
  return { posts: page.size, spots: spotPage.size, publicCells: publicCells.checked };
}

/**
 * Seeds and repairs `public_density` from the server rows, 1,000 cells per run (each row read once,
 * one write each). Projections for cells that no longer exist are removed by walking the projection too.
 */
export async function reconcilePublicDensity(cursor: unknown, pageSize = 1_000): Promise<{ checked: number; next: string | null }> {
  let query = db.collection('note_density').orderBy('__name__').limit(pageSize);
  if (typeof cursor === 'string' && cursor) query = query.startAfter(cursor);
  const page = await query.get();
  const live = new Set(page.docs.map(doc => doc.id));
  // Orphan projections in the same id range (their server row is gone).
  let orphans = db.collection('public_density').orderBy('__name__').limit(pageSize);
  if (typeof cursor === 'string' && cursor) orphans = orphans.startAfter(cursor);
  if (page.size === pageSize) orphans = orphans.endAt(page.docs.at(-1)!.id);
  const projected = await orphans.get();
  type Op = (batch: FirebaseFirestore.WriteBatch) => void;
  const ops: Op[] = [
    ...page.docs.map(doc => (batch: FirebaseFirestore.WriteBatch) => writePublicDensity(batch, doc.id, {
      precision: Number(doc.get('precision')), cell: String(doc.get('cell')),
      count: Number(doc.get('count')), lat: Number(doc.get('lat')), lng: Number(doc.get('lng')) })),
    ...projected.docs.filter(doc => !live.has(doc.id)).map(doc => (batch: FirebaseFirestore.WriteBatch) => { batch.delete(doc.ref); }),
  ];
  // A batch holds at most 500 writes.
  await forEachSequential(chunks(ops, 400), async group => {
    const batch = db.batch();
    group.forEach(op => op(batch));
    await batch.commit();
  });
  return { checked: page.size, next: page.size === pageSize ? page.docs.at(-1)!.id : null };
}

export const DENSITY_READ_BUDGET = 3000;
/** Rows read per prefix query, so all prefixes together stay near DENSITY_READ_BUDGET. */
export const densityPerPrefixLimit = (prefixCount: number) =>
  Math.min(500, Math.max(100, Math.ceil(DENSITY_READ_BUDGET / Math.max(1, prefixCount))));

/**
 * Heat cells for the visible map box. The app draws heat from precision 4-7 (about one finer than
 * the view, merged on screen) and the count bubbles from 7.
 * Only non-empty cells are read through a bounded set of prefix range queries.
 */
export const readNoteDensity = onCall({ enforceAppCheck: ENFORCE_APP_CHECK, maxInstances: MAP_READ_MAX_INSTANCES, timeoutSeconds: 30, memory: READ_MEMORY }, async request => {
  const started = Date.now();
  const caller = requireCaller(request), b = request.data as Record<string, unknown>;
  const box = b?.box, precision = b?.precision;
  if (!validBox(box) || typeof precision !== 'number' || !(DENSITY_PRECISIONS as readonly number[]).includes(precision)) throw new HttpsError('invalid-argument', 'Invalid map area');
  if (MEMORY_LIMITS_ENABLED && !densityLimiter.allow(caller.luid)) throw reasonError('resource-exhausted', 'Too many map requests; try again shortly', 'rate_limited');
  // A read-only fence: a transaction here only added round trips and lock contention per map pan.
  await requireActiveAccountNow(caller.luid);
  const prefixes = densityQueryPrefixes(box, precision);
  // One shared read budget for the whole box: a world-scale box falls back to up to 32 prefixes,
  // and 500 per prefix let one pan cost 16,000 reads for at most 1,500 returned cells.
  const perPrefix = densityPerPrefixLimit(prefixes.length);
  const pages = await Promise.all(prefixes.map(prefix => db.collection('note_density').where('precision', '==', precision)
    .orderBy('cell').startAt(prefix).endAt(prefix + '\uf8ff').limit(perPrefix).get()));
  const cells = pages.flatMap(page => page.docs).map(d => d.data())
    .filter(c => {
      if (!Number.isFinite(Number(c.count)) || Number(c.count) <= 0 || typeof c.cell !== 'string') return false;
      // Coarse cells are far larger than a zoomed-in box, so test overlap rather than the centre.
      const b = geohashBounds(c.cell);
      return b.latMax >= box.minLat && b.latMin <= box.maxLat && b.lngMax >= box.minLng && b.lngMin <= box.maxLng;
    })
    .map(c => {
      // Public coarse heat must never disclose the mean coordinate: one member would expose
      // its exact location. Keep fine on-map positioning separate from shared heat metadata.
      const center = precision <= 6 ? geohashBounds(String(c.cell)) : { lat: Number(c.lat), lng: Number(c.lng) };
      return { cell: String(c.cell), lat: center.lat, lng: center.lng, count: Number(c.count) };
    });
  const returned = cells.slice(0, 1500), truncated = cells.length > 1500 || pages.some(page => page.size === perPrefix);
  // Counts only: never log a viewport, cell ID, fix, author or note content.
  // Query minima exclude account checks and any billable index-entry reads.
  logger.info('map_density_query', { precision, queries: pages.length,
    sourceDocuments: pages.reduce((sum, page) => sum + page.size, 0),
    minimumQueryReadOperations: pages.reduce((sum, page) => sum + Math.max(1, page.size), 0),
    returnedCells: returned.length, truncated, elapsedMs: Date.now() - started });
  return { precision, summaryVersion: 1, cells: returned, truncated };
});

/**
 * Notes never expire on their own. An administrator may set `ends_at`; this removes the note
 * like a moderator soft delete once that time passes.
 */
export async function expireDueNotes() {
  const due = await db.collection('posts').where('ends_at', '<=', Timestamp.now()).limit(200).get();
  await forEachSequential(due.docs, async (doc) => {
    await db.runTransaction(async tx => {
      const post = await tx.get(doc.ref), data = post.data();
      if (!data || !(data.ends_at instanceof Timestamp) || data.ends_at.toMillis() > Date.now()) return;
      // Clearing ends_at keeps already-handled posts out of the next due query.
      if (data.deleted_at || !['active', 'pending_review', 'flagged'].includes(data.status)) {
        tx.update(doc.ref, { ends_at: FieldValue.delete(), ended_at: data.ends_at });
        return;
      }
      tx.update(doc.ref, { status: 'removed', deleted_at: FieldValue.serverTimestamp(), deleted_by: 'system:scheduled_end',
        deletion_reason: 'scheduled_end', ends_at: FieldValue.delete(), ended_at: data.ends_at, updated_at: FieldValue.serverTimestamp() });
      if (typeof data.creator_id === 'string') tx.set(db.collection('storage_reclamations').doc(doc.id),
        { creator_id: data.creator_id, state: 'removed', public_readable: false }, { merge: true });
    });
  });
  return due.size;
}
