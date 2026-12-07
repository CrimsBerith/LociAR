import { onCall } from 'firebase-functions/v2/https';
import { requireCaller, isUUID, isWarmup, HttpsError, ENFORCE_APP_CHECK, CALLABLE_MAX_INSTANCES, PUBLISH_MEMORY } from './core';
import { createPostHandler, warmPublishing, type LocationNoteMetadata } from './posts';
import { anyBlocked, containsURL } from './moderation';
import { distanceMeters } from './geo';
import { reasonError } from './errors';
import { MAX_CAPTION_UTF16_LENGTH } from './contentPolicy';
import { defaultNotifyRadius, validCoordinates, MAX_CREATE_ACCURACY_M, MAX_PIN_DRAG_M, type FixSource } from './placeNoteRules';

/*
 * createPlaceNote lives apart from the note reading callables (placeNotes.ts) so its cold start
 * loads only the createPost admission, not the map, spot and anonymous-access modules.
 */
const options = { enforceAppCheck: ENFORCE_APP_CHECK, maxInstances: CALLABLE_MAX_INSTANCES, timeoutSeconds: 60, memory: PUBLISH_MEMORY };
const SOURCES = new Set<FixSource>(['geospatial', 'gps', 'manual']);

function plain(value: unknown, max: number): string {
  if (typeof value !== 'string') throw reasonError('invalid-argument', 'Invalid caption', 'invalid_caption');
  // Count the stored (trimmed) text so the limit matches the native composer's trimmed UTF-16 count.
  const text = value.trim();
  if (!text || text.length > max || /[\u0000-\u0008\u000b-\u001f]/.test(text)) {
    throw reasonError('invalid-argument', 'Invalid caption', 'invalid_caption');
  }
  if (anyBlocked([text])) throw reasonError('invalid-argument', 'Content not allowed', 'content_not_allowed');
  if (containsURL(text)) throw reasonError('invalid-argument', 'Links are not allowed', 'links_not_allowed');
  return text;
}

/**
 * A location note is written where the author stands. GPS and Geospatial pins must be the
 * measured position; a pin moved by hand is `manual`, at most 12 m from the measurement.
 */
export const createPlaceNote = onCall(options, async request => {
  const caller = requireCaller(request), b = request.data;
  if (isWarmup(request)) return warmPublishing();
  if (b?.userId !== caller.luid || !isUUID(b?.clientMutationId) || !validCoordinates(b?.lat, b?.lng)) throw new HttpsError('invalid-argument', 'Invalid location');
  const source = b.source as FixSource, accuracy = b.accuracy;
  if (!SOURCES.has(source) || typeof accuracy !== 'number' || !Number.isFinite(accuracy) || accuracy < 0) throw new HttpsError('invalid-argument', 'Invalid location source');
  if (accuracy > MAX_CREATE_ACCURACY_M) throw reasonError('failed-precondition', 'Location is too uncertain', 'location_inaccurate');
  if (source !== 'manual' && accuracy > 15) throw new HttpsError('invalid-argument', 'Confirm an uncertain location by placing the pin');
  let drag = 0;
  if (source === 'manual') {
    if (!validCoordinates(b.measuredLat, b.measuredLng)) throw new HttpsError('invalid-argument', 'Measured position is required');
    drag = distanceMeters(b.measuredLat, b.measuredLng, b.lat, b.lng);
    if (drag > MAX_PIN_DRAG_M) throw new HttpsError('invalid-argument', 'The pin is too far from your position');
  }
  const note: LocationNoteMetadata = { source, accuracy_m: Math.round(accuracy * 10) / 10, pin_drag_m: Math.round(drag * 10) / 10, notify_radius_m: defaultNotifyRadius(source, accuracy) };
  const text = plain(b.text, MAX_CAPTION_UTF16_LENGTH);
  const data = { userId: caller.luid, clientMutationId: b.clientMutationId, caption: text, anonymous: b.anonymous, ageRating: 'all' as const, visibility: 'public' as const,
    pose: { latitude: b.lat, longitude: b.lng, heading: 0, anchor: { coordinateSpace: 'camera_free_space' as const,
      provider: 'native_ios_map', x: 0, y: 0, z: -2, yaw: 0, pitch: 0, roll: 0, capturedAt: new Date().toISOString() } },
    refImageUri: 'native-ar-reference://none', editData: { version: 1, layers: [{ id: b.clientMutationId, type: 'text', text }] } };
  // Same admission, invite, protected-zone, anonymous, rate/density and moderation gates as AR posts.
  return createPostHandler({ ...request, data }, note);
});
