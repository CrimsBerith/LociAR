/** Pure helpers shared by triggers, handle changes and avatar uploads (unit-tested). */

export const HANDLE_COOLDOWN_MS = 30 * 24 * 3_600_000;

/** Returns the remaining cooldown in ms (0 when the handle may change now). */
export function handleCooldownRemaining(changedAtMs: number | null | undefined, nowMs: number): number {
  if (!changedAtMs || !Number.isFinite(changedAtMs)) return 0;
  return Math.max(0, changedAtMs + HANDLE_COOLDOWN_MS - nowMs);
}

/** Counter value after applying `delta`, never below zero. */
export function clampedNext(current: unknown, delta: number): number {
  const base = typeof current === 'number' && Number.isFinite(current) ? current : 0;
  return Math.max(0, base + delta);
}

export type WindowState = { window: number; count: number };

/** Fixed-window counter: returns whether one more event is allowed and the next state. */
export function bumpWindow(state: Partial<WindowState> | undefined, nowMs: number, windowMs: number, limit: number): { allowed: boolean; next: WindowState } {
  const window = Math.floor(nowMs / windowMs);
  const stored = state?.window === window ? Number(state.count ?? 0) : 0;
  // A corrupted counter (NaN, negative) fails closed instead of comparing false and allowing forever.
  if (!Number.isFinite(stored) || stored < 0) return { allowed: false, next: { window, count: limit } };
  const count = stored;
  if (count >= limit) return { allowed: false, next: { window, count } };
  return { allowed: true, next: { window, count: count + 1 } };
}

/** Auth token age check for sensitive callables (seconds since the last sign-in). */
export function isRecentAuth(authTimeSeconds: unknown, nowMs: number, maxAgeSeconds = 300): boolean {
  if (typeof authTimeSeconds !== 'number' || !Number.isFinite(authTimeSeconds) || authTimeSeconds <= 0) return false;
  const age = nowMs / 1000 - authTimeSeconds;
  // A sign-in time in the future (beyond small clock skew) is not "recent".
  return age >= -60 && age <= maxAgeSeconds;
}

/** Comments per author: a burst window and a daily ceiling (fixed windows, UTC). */
export const COMMENT_LIMITS = {
  minute: { windowMs: 60_000, max: 10 },
  day: { windowMs: 86_400_000, max: 200 },
} as const;

export type CommentQuota = { minute?: Partial<WindowState>; day?: Partial<WindowState> };

/** Both windows must allow the comment; a refused comment changes neither count. */
export function nextCommentQuota(state: CommentQuota | undefined, nowMs: number): { allowed: boolean; next: { minute: WindowState; day: WindowState } } {
  const minute = bumpWindow(state?.minute, nowMs, COMMENT_LIMITS.minute.windowMs, COMMENT_LIMITS.minute.max);
  const day = bumpWindow(state?.day, nowMs, COMMENT_LIMITS.day.windowMs, COMMENT_LIMITS.day.max);
  if (minute.allowed && day.allowed) return { allowed: true, next: { minute: minute.next, day: day.next } };
  // Undo the window that did allow: a refused comment is not counted anywhere.
  const unchanged = (step: { allowed: boolean; next: WindowState }) =>
    step.allowed ? { window: step.next.window, count: step.next.count - 1 } : step.next;
  return { allowed: false, next: { minute: unchanged(minute), day: unchanged(day) } };
}

/**
 * Map-group note pages per user across every instance (fixed windows, UTC). Since 16 Dec public note text is
 * readable from any distance, so the in-memory per-instance limiter alone let one account page through many
 * thousands of bodies; ordinary use opens far fewer groups than this.
 */
export const MAP_GROUP_PAGE_LIMITS = {
  hour: { windowMs: 3_600_000, max: 120 },
  day: { windowMs: 86_400_000, max: 600 },
} as const;

export type MapGroupQuota = { hour?: Partial<WindowState>; day?: Partial<WindowState> };

/** Both windows must allow the page; a refused page changes neither count. */
export function nextMapGroupQuota(state: MapGroupQuota | undefined, nowMs: number): { allowed: boolean; next: { hour: WindowState; day: WindowState } } {
  const hour = bumpWindow(state?.hour, nowMs, MAP_GROUP_PAGE_LIMITS.hour.windowMs, MAP_GROUP_PAGE_LIMITS.hour.max);
  const day = bumpWindow(state?.day, nowMs, MAP_GROUP_PAGE_LIMITS.day.windowMs, MAP_GROUP_PAGE_LIMITS.day.max);
  if (hour.allowed && day.allowed) return { allowed: true, next: { hour: hour.next, day: day.next } };
  const unchanged = (step: { allowed: boolean; next: WindowState }) =>
    step.allowed ? { window: step.next.window, count: step.next.count - 1 } : step.next;
  return { allowed: false, next: { hour: unchanged(hour), day: unchanged(day) } };
}
