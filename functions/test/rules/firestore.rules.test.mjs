import test, { before, after, beforeEach } from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { initializeTestEnvironment, assertFails, assertSucceeds } from '@firebase/rules-unit-testing';
import { doc, getDoc, setDoc, deleteDoc, updateDoc, collection, query, where, getDocs, serverTimestamp, Timestamp, orderBy, startAt, endAt, limit } from 'firebase/firestore';

const ALICE = '11111111-1111-5111-8111-111111111111';
const BOB = '22222222-2222-5222-8222-222222222222';
const POST = '33333333-3333-4333-8333-333333333333';
const PENDING = '44444444-4444-4444-8444-444444444444';
const PRIVATE = '55555555-5555-4555-8555-555555555555';
const CAROL = '66666666-6666-5666-8666-666666666666'; // suspended
const DAVE = '77777777-7777-5777-8777-777777777777'; // blocked by BOB
let env;

test('support purchase intents, identities and balances remain server-only even for their owner', async () => {
  for (const name of ['support_intents', 'support_payments', 'support_balances', 'support_reversals', 'support_quota',
    'support_checkout_locks', 'support_refresh_quota']) {
    await env.withSecurityRulesDisabled(ctx => setDoc(doc(ctx.firestore(), name, ALICE), { owner_luid: ALICE, buyer_luid: ALICE, author_luid: BOB }));
    for (const db of [as(ALICE), as(BOB)]) {
      await assertFails(getDoc(doc(db, name, ALICE)));
      await assertFails(getDocs(collection(db, name)));
      await assertFails(setDoc(doc(db, name, ALICE), { writer_share_bps: 10000 }));
      await assertFails(deleteDoc(doc(db, name, ALICE)));
    }
  }
});

before(async () => {
  env = await initializeTestEnvironment({
    projectId: 'demo-lociar',
    firestore: { rules: readFileSync(new URL('../../../firestore.rules', import.meta.url), 'utf8') },
  });
});
after(async () => env?.cleanup());
beforeEach(async () => {
  await env.clearFirestore();
  await env.withSecurityRulesDisabled(async (ctx) => {
    const db = ctx.firestore();
    await setDoc(doc(db, 'posts', POST), { creator_id: BOB, status: 'active', visibility: 'public', age_rating: 'all' });
    await setDoc(doc(db, 'posts', PENDING), { creator_id: BOB, status: 'pending_review', visibility: 'public', age_rating: 'all' });
    await setDoc(doc(db, 'posts', PRIVATE), { creator_id: BOB, status: 'active', visibility: 'private', age_rating: 'all' });
    await setDoc(doc(db, 'profiles', ALICE), { handle: 'alice', avatar_url: null, bio: null, follower_count: 0, suspended: false });
    await setDoc(doc(db, 'profiles', BOB), { handle: 'bob', avatar_url: null, bio: null, follower_count: 0 });
    await setDoc(doc(db, 'profiles', CAROL), { handle: 'carol', avatar_url: null, bio: null, follower_count: 0, suspended: true });
    await setDoc(doc(db, 'profiles', DAVE), { handle: 'dave', avatar_url: null, bio: null, follower_count: 0 });
    await setDoc(doc(db, 'user_blocks', `${BOB}_${DAVE}`), { blocker_id: BOB, blocked_id: DAVE });
    await setDoc(doc(db, 'comments', 'bob-own'), { id: 'bob-own', post_id: POST, user_id: DAVE, text: 'x' });
    await setDoc(doc(db, 'collections', 'c1'), { id: 'c1', owner_id: BOB, title: 'x', visibility: 'private' });
  });
});

// Verified email identity by default; `guest` is a Firebase anonymous-auth installation.
const as = (luid, claims = {}) => env.authenticatedContext(`uid-${luid}`, { luid, email_verified: true, ...claims }).firestore();
const guest = (luid) => env.authenticatedContext(`guest-${luid}`, { luid, firebase: { sign_in_provider: 'anonymous', identities: {} } }).firestore();

test('email login challenges, sessions and rate limits are denied to every client, including claimed admins', async () => {
  for (const name of ['admin_email_challenges', 'admin_email_sessions', 'admin_email_limits']) {
    await env.withSecurityRulesDisabled(ctx => setDoc(doc(ctx.firestore(), name, 'private'), { owner_uid: `uid-${ALICE}` }));
    for (const db of [env.unauthenticatedContext().firestore(), as(ALICE), env.authenticatedContext('claimed-admin', { luid: ALICE, admin: true, role: 'super_admin' }).firestore()]) {
      await assertFails(getDoc(doc(db, name, 'private')));
      await assertFails(setDoc(doc(db, name, 'forged'), { owner_uid: `uid-${ALICE}` }));
    }
  }
});

test('location notes require on-site access for content, comments, likes, saves and collection adds (BUG-197)', async () => {
  const db = as(ALICE);
  await env.withSecurityRulesDisabled(ctx => updateDoc(doc(ctx.firestore(), 'posts', POST), { note_kind: 'location', notify_radius_m: 20, push_state: 'approved' }));
  await assertFails(getDoc(doc(db, 'posts', POST)), 'direct reads cannot bypass the proximity callable');
  await assertSucceeds(getDoc(doc(as(BOB), 'posts', POST)), 'the author retains access');
  await assertFails(getDocs(query(collection(db, 'comments'), where('post_id', '==', POST))), 'comments remain closed before on-site access');
  const like = () => setDoc(doc(db, 'likes', `${POST}_${ALICE}`), { post_id: POST, user_id: ALICE, created_at: serverTimestamp() });
  const save = () => setDoc(doc(db, 'post_saves', `${ALICE}_${POST}`), { post_id: POST, user_id: ALICE, created_at: serverTimestamp() });
  await env.withSecurityRulesDisabled(ctx => setDoc(doc(ctx.firestore(), 'collections', 'alice-note-c'), { id: 'alice-note-c', owner_id: ALICE, title: 'x', visibility: 'private' }));
  const collect = () => setDoc(doc(db, 'collection_items', `alice-note-c_${POST}`), { collection_id: 'alice-note-c', post_id: POST, owner_id: ALICE, sort_order: 1, created_at: serverTimestamp() });
  await assertFails(like(), 'a location note cannot be liked from afar');
  await assertFails(save(), 'a location note cannot be saved from afar');
  await assertFails(collect(), 'a location note cannot be collected from afar');
  await assertFails(setDoc(doc(db, 'dense_spot_unlocks', `${ALICE}_note_${POST}`), { expires_at: new Date(Date.now() + 60_000) }));
  await env.withSecurityRulesDisabled(ctx => setDoc(doc(ctx.firestore(), 'map_group_sessions', 'private'), { owner_luid: ALICE, post_ids: [POST] }));
  await assertFails(getDoc(doc(db, 'map_group_sessions', 'private')));
  await assertFails(setDoc(doc(db, 'map_group_sessions', 'forged'), { owner_luid: ALICE, post_ids: [POST] }));
  await env.withSecurityRulesDisabled(ctx => setDoc(doc(ctx.firestore(), 'dense_spot_unlocks', `${ALICE}_note_${POST}`), { owner_luid: ALICE, kind: 'note_read', expires_at: new Date(Date.now() + 60_000) }));
  await assertSucceeds(getDoc(doc(db, 'comments', 'bob-own')));
  await assertSucceeds(like(), 'an on-site reading session allows a like');
  await assertSucceeds(save(), 'an on-site reading session allows a save');
  await assertSucceeds(collect(), 'an on-site reading session allows a collection add');
  await env.withSecurityRulesDisabled(ctx => updateDoc(doc(ctx.firestore(), 'dense_spot_unlocks', `${ALICE}_note_${POST}`), { expires_at: new Date(Date.now() - 60_000) }));
  await assertFails(getDocs(query(collection(db, 'comments'), where('post_id', '==', POST))), 'expired reading sessions do not expose comments');
  await assertSucceeds(deleteDoc(doc(db, 'likes', `${POST}_${ALICE}`)), 'an earlier like can always be removed');
  await assertSucceeds(deleteDoc(doc(db, 'post_saves', `${ALICE}_${POST}`)), 'an earlier save can always be removed');
  await assertFails(like(), 'an expired reading session does not allow a new like');
  await env.withSecurityRulesDisabled(async ctx => {
    await deleteDoc(doc(ctx.firestore(), 'collection_items', `alice-note-c_${POST}`));
    await deleteDoc(doc(ctx.firestore(), 'collections', 'alice-note-c'));
  });
  await env.withSecurityRulesDisabled(ctx => updateDoc(doc(ctx.firestore(), 'posts', POST), { note_kind: null, notify_radius_m: null, push_state: null }));
});

test('anonymous author and liker identities cannot be fetched directly, even by the post owner', async () => {
  await env.withSecurityRulesDisabled(async ctx => {
    await updateDoc(doc(ctx.firestore(), 'posts', POST), { is_anonymous: true });
    await setDoc(doc(ctx.firestore(), 'likes', `${POST}_${ALICE}`), { post_id: POST, user_id: ALICE });
    await setDoc(doc(ctx.firestore(), 'activity_events', 'opaque-like'), { recipient_id: BOB, actor_id: ALICE, anonymous: true });
  });
  await assertFails(getDoc(doc(as(ALICE), 'posts', POST)), 'only the server projection may expose an anonymous note');
  await assertSucceeds(getDoc(doc(as(BOB), 'posts', POST)), 'the author retains ownership');
  await assertFails(getDoc(doc(as(BOB), 'likes', `${POST}_${ALICE}`)));
  await assertSucceeds(getDocs(query(collection(as(ALICE), 'likes'), where('user_id', '==', ALICE))));
  await assertFails(getDocs(query(collection(as(BOB), 'likes'), where('post_id', '==', POST))));
  await assertFails(getDoc(doc(as(BOB), 'activity_events', 'opaque-like')));
});

// Foreign existence must not be an oracle through a successful missing-document read.
for (const name of ['likes', 'post_saves', 'follows', 'user_blocks', 'activity_events']) {
  test(`${name}: a foreign existing row and absent row both deny; own missing-edge controls remain usable`, async () => {
    const existingId = name === 'likes' ? `${POST}_${BOB}`
      : name === 'post_saves' ? `${BOB}_${POST}`
      : ['follows', 'user_blocks'].includes(name) ? `${BOB}_${DAVE}` : 'foreign-activity';
    const missingId = name === 'likes' ? `${PRIVATE}_${BOB}`
      : name === 'post_saves' ? `${BOB}_${PRIVATE}`
      : ['follows', 'user_blocks'].includes(name) ? `${BOB}_${CAROL}` : 'missing-foreign-activity';
    const row = name === 'follows' ? { follower_id: BOB, following_id: DAVE }
      : name === 'user_blocks' ? { blocker_id: BOB, blocked_id: DAVE }
      : name === 'activity_events' ? { recipient_id: BOB, actor_id: DAVE, anonymous: false }
      : { post_id: POST, user_id: BOB };
    await env.withSecurityRulesDisabled(ctx => setDoc(doc(ctx.firestore(), name, existingId), row));
    async function denied(id) {
      try { await getDoc(doc(as(ALICE), name, id)); assert.fail('foreign read succeeded'); }
      catch (error) { assert.equal(error.code, 'permission-denied'); return error.code; }
    }
    assert.equal(await denied(existingId), await denied(missingId));
    await assertSucceeds(getDoc(doc(as(BOB), name, existingId)), 'an authorized owner can read its existing row');
    if (name !== 'activity_events') {
      const ownMissing = name === 'likes' ? `${PRIVATE}_${ALICE}` : `${ALICE}_${PRIVATE}`;
      const absent = await assertSucceeds(getDoc(doc(as(ALICE), name, ownMissing)));
      assert.equal(absent.exists(), false, 'own nonexistent edges retain the needed toggle check');
    }
  });
}

test('anonymous mutes stay private and never change what rules allow', async () => {
  await env.withSecurityRulesDisabled(async ctx => {
    await setDoc(doc(ctx.firestore(), 'anonymous_blocks', `${ALICE}_${BOB}`), { blocker_id: ALICE, blocked_id: BOB });
  });
  await assertFails(getDoc(doc(as(ALICE), 'anonymous_blocks', `${ALICE}_${BOB}`)));
  await assertFails(setDoc(doc(as(BOB), 'anonymous_blocks', `${ALICE}_${BOB}`), { blocker_id: BOB, blocked_id: ALICE }));
  // Any denial here would let ALICE test candidate accounts against the note she muted.
  await assertSucceeds(setDoc(doc(as(ALICE), 'likes', `${POST}_${ALICE}`), { post_id: POST, user_id: ALICE, created_at: serverTimestamp() }));
  await assertSucceeds(setDoc(doc(as(ALICE), 'follows', `${ALICE}_${BOB}`), { follower_id: ALICE, following_id: BOB, created_at: serverTimestamp() }));
  await assertSucceeds(getDoc(doc(as(ALICE), 'profiles', BOB)));
});

test('identity blocks do not change interactions with anonymous notes', async () => {
  await env.withSecurityRulesDisabled(ctx => updateDoc(doc(ctx.firestore(), 'posts', POST), { is_anonymous: true }));
  // BOB blocked DAVE (beforeEach). Treating BOB's anonymous note differently would name its author.
  const db = as(DAVE);
  await assertSucceeds(setDoc(doc(db, 'likes', `${POST}_${DAVE}`), { post_id: POST, user_id: DAVE, created_at: serverTimestamp() }));
  await assertSucceeds(setDoc(doc(db, 'post_saves', `${DAVE}_${POST}`), { post_id: POST, user_id: DAVE, created_at: serverTimestamp() }));
  await assertSucceeds(setDoc(doc(db, 'comments', 'c-anon'), { id: 'c-anon', post_id: POST, user_id: DAVE, text: 'selam', created_at: serverTimestamp() }));
  await assertSucceeds(getDoc(doc(db, 'comments', 'bob-own')));
  await assertFails(setDoc(doc(db, 'follows', `${DAVE}_${BOB}`), { follower_id: DAVE, following_id: BOB, created_at: serverTimestamp() }), 'the account block itself still applies');
});

test('guests may like but only verified Apple or email identities may comment', async () => {
  const comment = id => ({ id, post_id: POST, user_id: ALICE, text: 'selam', created_at: serverTimestamp() });
  await assertSucceeds(setDoc(doc(guest(ALICE), 'likes', `${POST}_${ALICE}`), { post_id: POST, user_id: ALICE, created_at: serverTimestamp() }));
  await assertFails(setDoc(doc(guest(ALICE), 'comments', 'c-guest'), comment('c-guest')));
  const unverified = env.authenticatedContext('uid-unverified', { luid: ALICE, email_verified: false, firebase: { sign_in_provider: 'password', identities: { email: ['alice@example.test'] } } }).firestore();
  await assertFails(setDoc(doc(unverified, 'comments', 'c-unverified'), comment('c-unverified')));
  const apple = env.authenticatedContext('uid-apple', { luid: ALICE, firebase: { sign_in_provider: 'apple.com', identities: { 'apple.com': ['apple-alice'] } } }).firestore();
  await assertSucceeds(setDoc(doc(apple, 'comments', 'c-apple'), comment('c-apple')));
  await assertSucceeds(setDoc(doc(as(ALICE), 'comments', 'c-email'), comment('c-email')));
});

test('system/flags.guest_sessions_closed stops guest writes and leaves linked and verified accounts alone', async () => {
  const like = (db, luid) => setDoc(doc(db, 'likes', `${POST}_${luid}`), { post_id: POST, user_id: luid, created_at: serverTimestamp() });
  await env.withSecurityRulesDisabled(ctx => setDoc(doc(ctx.firestore(), 'system', 'flags'), { guest_sessions_closed: false }));
  await assertSucceeds(like(guest(ALICE), ALICE), 'the flag off keeps guests as before');
  await env.withSecurityRulesDisabled(async ctx => {
    await deleteDoc(doc(ctx.firestore(), 'likes', `${POST}_${ALICE}`));
    await setDoc(doc(ctx.firestore(), 'system', 'flags'), { guest_sessions_closed: true });
  });
  await assertFails(like(guest(ALICE), ALICE));
  await assertFails(setDoc(doc(guest(ALICE), 'user_blocks', `${ALICE}_${BOB}`), { blocker_id: ALICE, blocked_id: BOB, created_at: serverTimestamp() }));
  await assertSucceeds(getDoc(doc(guest(ALICE), 'profiles', BOB)), 'reads are not affected');
  const linked = env.authenticatedContext('uid-linked', { luid: ALICE, firebase: { sign_in_provider: 'anonymous', identities: { 'apple.com': ['apple-alice'] } } }).firestore();
  await assertSucceeds(like(linked, ALICE), 'a guest that linked Apple is a member');
  await assertSucceeds(like(as(BOB), BOB));
});

test('profiles need a session and follow edges are readable only by the people they involve', async () => {
  await assertFails(getDoc(doc(env.unauthenticatedContext().firestore(), 'profiles', BOB)));
  await assertFails(getDocs(collection(env.unauthenticatedContext().firestore(), 'profiles')));
  await assertSucceeds(getDoc(doc(as(ALICE), 'profiles', BOB)));
  await assertSucceeds(getDoc(doc(guest(ALICE), 'profiles', BOB)));
  await env.withSecurityRulesDisabled(ctx => setDoc(doc(ctx.firestore(), 'follows', `${ALICE}_${BOB}`), { follower_id: ALICE, following_id: BOB }));
  await assertSucceeds(getDoc(doc(as(BOB), 'follows', `${ALICE}_${BOB}`)));
  await assertSucceeds(getDocs(query(collection(as(BOB), 'follows'), where('following_id', '==', BOB))));
  await assertFails(getDoc(doc(as(DAVE), 'follows', `${ALICE}_${BOB}`)));
  await assertFails(getDocs(query(collection(as(DAVE), 'follows'), where('following_id', '==', BOB))));
});

test('only the creator reads a post directly; everyone else goes through the server projection', async () => {
  const anon = env.unauthenticatedContext().firestore();
  await assertFails(getDoc(doc(anon, 'posts', POST)), 'signed-out readers use readPublicContent');
  await assertFails(getDoc(doc(as(ALICE), 'posts', POST)), 'the raw document bypasses the projection and dense-spot lock');
  await assertSucceeds(getDoc(doc(as(BOB), 'posts', POST)));
  await assertFails(getDoc(doc(anon, 'posts', PENDING)));
  await assertFails(getDoc(doc(as(ALICE), 'posts', PENDING)));
  await assertSucceeds(getDoc(doc(as(BOB), 'posts', PENDING)));
  await assertFails(getDocs(query(collection(anon, 'posts'), where('status', '==', 'active'), where('visibility', '==', 'public'))), 'public feeds require server projection');
  await assertFails(getDocs(query(collection(anon, 'posts'), where('status', '==', 'pending_review'))));
  await assertSucceeds(getDocs(query(collection(as(BOB), 'posts'), where('creator_id', '==', BOB))));
  // "Notlarım" (PostRepository.myPostsPage) hides the author's removed posts in the query itself.
  await assertSucceeds(getDocs(query(collection(as(BOB), 'posts'), where('creator_id', '==', BOB),
    where('status', 'in', ['active', 'pending_review', 'flagged', 'draft', 'blocked_protected_zone']))));
  await assertFails(getDocs(query(collection(as(ALICE), 'posts'), where('creator_id', '==', BOB),
    where('status', 'in', ['active', 'pending_review']))), 'another author\'s list stays closed');
});

test('clients can never write posts directly', async () => {
  await assertFails(setDoc(doc(as(BOB), 'posts', 'new'), { creator_id: BOB, status: 'active' }));
  await assertFails(updateDoc(doc(as(BOB), 'posts', PENDING), { status: 'active' }));
});

test('likes: only own identity, correct id, existing post', async () => {
  const db = as(ALICE);
  await assertSucceeds(setDoc(doc(db, 'likes', `${POST}_${ALICE}`), { post_id: POST, user_id: ALICE, created_at: serverTimestamp() }));
  await assertFails(setDoc(doc(db, 'likes', `${POST}_${BOB}`), { post_id: POST, user_id: BOB, created_at: serverTimestamp() }));
  await assertFails(setDoc(doc(db, 'likes', `x_${ALICE}`), { post_id: POST, user_id: ALICE, created_at: serverTimestamp() }));
  await assertFails(deleteDoc(doc(as(BOB), 'likes', `${POST}_${ALICE}`)));
  await assertSucceeds(deleteDoc(doc(db, 'likes', `${POST}_${ALICE}`)));
});

test('notification eligibility hints on likes are server-only and do not prevent an owner unlike', async () => {
  const ref = doc(as(ALICE), 'likes', `${POST}_${ALICE}`);
  const edge = { post_id: POST, user_id: ALICE, created_at: serverTimestamp() };
  await assertFails(setDoc(ref, { ...edge, notification_eligible_at: Timestamp.fromMillis(1) }));
  await assertSucceeds(setDoc(ref, edge));
  await assertFails(updateDoc(ref, { notification_eligible_at: Timestamp.fromMillis(1) }));
  await env.withSecurityRulesDisabled(async ctx => {
    await updateDoc(doc(ctx.firestore(), 'likes', `${POST}_${ALICE}`), { notification_eligible_at: Timestamp.fromMillis(1) });
  });
  await assertSucceeds(deleteDoc(ref));
});

test('comments only on active posts, with caller identity', async () => {
  const db = as(ALICE);
  const c = { id: 'c-1', post_id: POST, user_id: ALICE, text: 'selam', created_at: serverTimestamp() };
  await assertSucceeds(setDoc(doc(db, 'comments', 'c-1'), c));
  await assertFails(setDoc(doc(db, 'comments', 'c-2'), { ...c, id: 'c-2', user_id: BOB }));
  await assertFails(setDoc(doc(db, 'comments', 'c-3'), { ...c, id: 'c-3', post_id: PENDING }));
  await assertFails(setDoc(doc(db, 'comments', 'c-4'), { ...c, id: 'c-4', text: 'x'.repeat(501) }));
});

test('follows and blocks cannot target self or impersonate', async () => {
  const db = as(ALICE);
  await assertSucceeds(setDoc(doc(db, 'follows', `${ALICE}_${BOB}`), { follower_id: ALICE, following_id: BOB, created_at: serverTimestamp() }));
  await assertFails(setDoc(doc(db, 'follows', `${ALICE}_${ALICE}`), { follower_id: ALICE, following_id: ALICE, created_at: serverTimestamp() }));
  await assertSucceeds(setDoc(doc(db, 'user_blocks', `${ALICE}_${BOB}`), { blocker_id: ALICE, blocked_id: BOB, created_at: serverTimestamp() }));
  await assertFails(getDocs(query(collection(as(BOB), 'user_blocks'), where('blocked_id', '==', BOB))));
});

test('profile: owner edits bio/preset only; handle and photo avatar are server-only', async () => {
  const db = as(ALICE);
  await assertSucceeds(updateDoc(doc(db, 'profiles', ALICE), { bio: 'merhaba', updated_at: serverTimestamp() }));
  await assertSucceeds(updateDoc(doc(db, 'profiles', ALICE), { avatar_preset: 'hare', updated_at: serverTimestamp() }));
  await assertFails(updateDoc(doc(db, 'profiles', ALICE), { avatar_preset: 'https://x.example/a.jpg', updated_at: serverTimestamp() }));
  await assertFails(updateDoc(doc(db, 'profiles', ALICE), { handle: 'bob', updated_at: serverTimestamp() }));
  await assertFails(updateDoc(doc(db, 'profiles', ALICE), { avatar_url: 'https://x.example/a.jpg', updated_at: serverTimestamp() }));
  await assertFails(updateDoc(doc(db, 'profiles', ALICE), { suspended: true, updated_at: serverTimestamp() }));
  await assertFails(updateDoc(doc(db, 'profiles', ALICE), { follower_count: 999, updated_at: serverTimestamp() }));
  await assertFails(updateDoc(doc(as(BOB), 'profiles', ALICE), { bio: 'hacked', updated_at: serverTimestamp() }));
  await assertFails(getDoc(doc(db, 'handles', 'alice')));
});

test('profile: text limits count UTF-16 code units, as the app composer does', async () => {
  const db = as(ALICE);
  await assertSucceeds(updateDoc(doc(db, 'profiles', ALICE), { bio: 'ı'.repeat(300), updated_at: serverTimestamp() }));
  await assertSucceeds(updateDoc(doc(db, 'profiles', ALICE), { bio: '😀'.repeat(150), updated_at: serverTimestamp() }));
  await assertFails(updateDoc(doc(db, 'profiles', ALICE), { bio: '😀'.repeat(151), updated_at: serverTimestamp() }));
  await assertFails(updateDoc(doc(db, 'profiles', ALICE), { bio: '👨‍👩‍👧'.repeat(38), updated_at: serverTimestamp() }));
  await assertSucceeds(updateDoc(doc(db, 'profiles', ALICE), { bio: '👨‍👩‍👧'.repeat(37), updated_at: serverTimestamp() }));
});

test('profile: an over-long legacy display_name does not block other edits', async () => {
  await env.withSecurityRulesDisabled(async (ctx) => {
    await setDoc(doc(ctx.firestore(), 'profiles', BOB), { handle: 'bob', avatar_url: null, bio: null, display_name: 'x'.repeat(70), suspended: false });
  });
  const db = env.authenticatedContext('uid-bob', { luid: BOB }).firestore();
  await assertSucceeds(updateDoc(doc(db, 'profiles', BOB), { bio: 'merhaba', updated_at: serverTimestamp() }));
  await assertFails(updateDoc(doc(db, 'profiles', BOB), { display_name: 'y'.repeat(61), updated_at: serverTimestamp() }));
});

test('suspended accounts cannot interact or bypass the server report path', async () => {
  const db = as(CAROL);
  const c = { id: 'c-s', post_id: POST, user_id: CAROL, text: 'selam', created_at: serverTimestamp() };
  await assertFails(setDoc(doc(db, 'comments', 'c-s'), c));
  await assertFails(setDoc(doc(db, 'likes', `${POST}_${CAROL}`), { post_id: POST, user_id: CAROL, created_at: serverTimestamp() }));
  await assertFails(setDoc(doc(db, 'follows', `${CAROL}_${BOB}`), { follower_id: CAROL, following_id: BOB, created_at: serverTimestamp() }));
  await assertFails(setDoc(doc(db, 'moderation_flags', 'r-s'), { post_id: POST, user_id: CAROL, reason: 'spam', status: 'open', metadata: {}, created_at: serverTimestamp() }));
  // Profile text and avatar are public: a suspension freezes them until moderation lifts it.
  await assertFails(updateDoc(doc(db, 'profiles', CAROL), { bio: 'still here', updated_at: serverTimestamp() }));
  await assertFails(updateDoc(doc(db, 'profiles', CAROL), { avatar_preset: 'cat', updated_at: serverTimestamp() }));
  await assertSucceeds(getDoc(doc(db, 'profiles', CAROL)), 'reads stay available');
});

test('blocked users cannot comment, like or follow the blocker', async () => {
  const db = as(DAVE);
  const c = { id: 'c-b', post_id: POST, user_id: DAVE, text: 'selam', created_at: serverTimestamp() };
  await assertFails(setDoc(doc(db, 'comments', 'c-b'), c));
  await assertFails(setDoc(doc(db, 'likes', `${POST}_${DAVE}`), { post_id: POST, user_id: DAVE, created_at: serverTimestamp() }));
  await assertFails(setDoc(doc(db, 'follows', `${DAVE}_${BOB}`), { follower_id: DAVE, following_id: BOB, created_at: serverTimestamp() }));
});

test('comments: not on private posts; author or post owner may delete', async () => {
  const c = { id: 'c-p', post_id: PRIVATE, user_id: ALICE, text: 'selam', created_at: serverTimestamp() };
  await assertFails(setDoc(doc(as(ALICE), 'comments', 'c-p'), c));
  await assertSucceeds(setDoc(doc(as(ALICE), 'comments', 'c-a'), { ...c, id: 'c-a', post_id: POST }));
  await assertFails(deleteDoc(doc(as(DAVE), 'comments', 'c-a')));
  await assertSucceeds(deleteDoc(doc(as(ALICE), 'comments', 'c-a')));
  await assertSucceeds(deleteDoc(doc(as(BOB), 'comments', 'bob-own')));
});

test('collection items only in own collections; reports server-only', async () => {
  const db = as(ALICE);
  await assertFails(setDoc(doc(db, 'collection_items', `c1_${POST}`), { collection_id: 'c1', post_id: POST, owner_id: ALICE, sort_order: 1, created_at: serverTimestamp() }));
  await assertFails(setDoc(doc(db, 'moderation_flags', 'r1'), { post_id: POST, user_id: ALICE, reason: 'spam', status: 'open', metadata: { source: 'native_ios' }, created_at: serverTimestamp() }));
  await assertFails(getDoc(doc(db, 'moderation_flags', 'r1')));
  await assertFails(setDoc(doc(db, 'moderation_flags', 'r2'), { post_id: POST, user_id: ALICE, reason: 'spam', status: 'resolved', metadata: {}, created_at: serverTimestamp() }));
});

test('server-only collections are closed', async () => {
  await assertFails(getDoc(doc(as(ALICE), 'analytics_events', 'x')));
  await assertFails(setDoc(doc(as(ALICE), 'admin_audit_log', 'x'), { a: 1 }));
  await assertFails(getDoc(doc(as(ALICE), 'users_private', BOB)));
});

test('comments/likes/follows are not readable without signing in; removed posts expose no comments', async () => {
  const anon = env.unauthenticatedContext().firestore();
  await env.withSecurityRulesDisabled(async (ctx) => {
    const db = ctx.firestore();
    await setDoc(doc(db, 'posts', 'removed-post'), { creator_id: BOB, status: 'removed', visibility: 'public', age_rating: 'all' });
    await setDoc(doc(db, 'comments', 'c-removed'), { id: 'c-removed', post_id: 'removed-post', user_id: ALICE, text: 'x' });
    await setDoc(doc(db, 'likes', `${POST}_${ALICE}`), { post_id: POST, user_id: ALICE });
    await setDoc(doc(db, 'follows', `${ALICE}_${BOB}`), { follower_id: ALICE, following_id: BOB });
  });
  await assertFails(getDocs(query(collection(anon, 'comments'), where('post_id', '==', POST))));
  await assertFails(getDoc(doc(anon, 'likes', `${POST}_${ALICE}`)));
  await assertFails(getDoc(doc(anon, 'follows', `${ALICE}_${BOB}`)));
  await assertFails(getDocs(query(collection(as(ALICE), 'comments'), where('post_id', '==', POST))));
  await assertSucceeds(getDoc(doc(as(ALICE), 'comments', 'bob-own')));
  await assertFails(getDoc(doc(as(ALICE), 'comments', 'c-removed')));
  await assertFails(getDocs(query(collection(as(ALICE), 'comments'), where('post_id', '==', 'removed-post'))));
  await assertSucceeds(getDoc(doc(as(ALICE), 'likes', `${POST}_${ALICE}`)));
  await assertSucceeds(getDoc(doc(as(ALICE), 'follows', `${ALICE}_${BOB}`)));
});

test('missing likes, saves, follows and blocks do not reveal a foreign edge', async () => {
  const like = `99999999-9999-4999-8999-999999999999_${ALICE}`;
  const foreignLike = `99999999-9999-4999-8999-999999999999_${BOB}`;
  await assertSucceeds(getDoc(doc(as(ALICE), 'likes', like)));
  await assertFails(getDoc(doc(as(BOB), 'likes', like)));
  await assertFails(getDoc(doc(as(ALICE), 'likes', foreignLike)));
  await assertSucceeds(getDoc(doc(as(ALICE), 'post_saves', `${ALICE}_${POST}`)));
  await assertFails(getDoc(doc(as(BOB), 'post_saves', `${ALICE}_${POST}`)));
  await assertSucceeds(getDoc(doc(as(ALICE), 'follows', `${ALICE}_${BOB}`)));
  await assertFails(getDoc(doc(as(BOB), 'follows', `${DAVE}_${BOB}`)));
  await assertSucceeds(getDoc(doc(as(ALICE), 'user_blocks', `${ALICE}_${BOB}`)));
  await assertFails(getDoc(doc(as(BOB), 'user_blocks', `${ALICE}_${BOB}`)));
  await assertSucceeds(deleteDoc(doc(as(ALICE), 'likes', like)));
  await assertFails(deleteDoc(doc(as(BOB), 'likes', like)));
});

test('comments cannot carry a client-written username', async () => {
  const c = { id: 'c-u', post_id: POST, user_id: ALICE, username: 'spoofed', text: 'selam', created_at: serverTimestamp() };
  await assertFails(setDoc(doc(as(ALICE), 'comments', 'c-u'), c));
});

test('post_saves: only public active posts; owner-only reads and deletes', async () => {
  const db = as(ALICE);
  await assertSucceeds(setDoc(doc(db, 'post_saves', `${ALICE}_${POST}`), { post_id: POST, user_id: ALICE, created_at: serverTimestamp() }));
  await assertFails(setDoc(doc(db, 'post_saves', `${ALICE}_${PENDING}`), { post_id: PENDING, user_id: ALICE, created_at: serverTimestamp() }));
  await assertSucceeds(getDoc(doc(db, 'post_saves', `${ALICE}_${POST}`)));
  await assertFails(getDoc(doc(as(BOB), 'post_saves', `${ALICE}_${POST}`)));
  await assertFails(deleteDoc(doc(as(BOB), 'post_saves', `${ALICE}_${POST}`)));
  await assertSucceeds(deleteDoc(doc(db, 'post_saves', `${ALICE}_${POST}`)));
});

test('follows require an existing target profile', async () => {
  await assertFails(setDoc(doc(as(ALICE), 'follows', `${ALICE}_ghost`), { follower_id: ALICE, following_id: 'ghost', created_at: serverTimestamp() }));
});

test('collections: validated create and update, owner-only CRUD', async () => {
  const db = as(ALICE);
  const base = { id: 'c-ok', owner_id: ALICE, title: 'Favoriler', description: 'x', visibility: 'private', created_at: serverTimestamp(), updated_at: serverTimestamp() };
  await assertSucceeds(setDoc(doc(db, 'collections', 'c-ok'), base));
  await assertFails(setDoc(doc(db, 'collections', 'c-long'), { ...base, id: 'c-long', description: 'x'.repeat(501) }));
  await assertFails(setDoc(doc(db, 'collections', 'c-vis'), { ...base, id: 'c-vis', visibility: 'friends' }));
  await assertSucceeds(updateDoc(doc(db, 'collections', 'c-ok'), { title: 'Yeni', updated_at: serverTimestamp() }));
  await assertFails(updateDoc(doc(db, 'collections', 'c-ok'), { title: '', updated_at: serverTimestamp() }));
  await assertFails(updateDoc(doc(db, 'collections', 'c-ok'), { description: 'x'.repeat(501), updated_at: serverTimestamp() }));
  await assertFails(updateDoc(doc(db, 'collections', 'c-ok'), { visibility: 'secret', updated_at: serverTimestamp() }));
  await assertFails(getDoc(doc(as(BOB), 'collections', 'c-ok')));
  await assertFails(deleteDoc(doc(as(BOB), 'collections', 'c-ok')));
  await assertSucceeds(deleteDoc(doc(db, 'collections', 'c-ok')));
});

test('moderation_flags: all client writes are denied regardless of payload', async () => {
  const db = as(ALICE);
  const flag = { post_id: POST, user_id: ALICE, reason: 'spam', status: 'open', metadata: {}, created_at: serverTimestamp() };
  await assertFails(setDoc(doc(db, 'moderation_flags', 'f-ok'), flag));
  await assertFails(setDoc(doc(db, 'moderation_flags', 'f-meta'), { ...flag, metadata: Object.fromEntries(Array.from({ length: 11 }, (_, i) => [`k${i}`, i])) }));
  await assertFails(setDoc(doc(db, 'moderation_flags', 'f-type'), { ...flag, post_id: 12345 }));
  await assertFails(setDoc(doc(db, 'moderation_flags', 'f-user'), { ...flag, user_id: BOB }));
});

test('moderation_flags: metadata cannot bypass server-only writes', async () => {
  const db = as(ALICE);
  const flag = { post_id: POST, user_id: ALICE, reason: 'spam', status: 'open', created_at: serverTimestamp() };
  const comment = { source: 'native_ios', target: 'comment', comment_id: 'c', author_id: BOB, text: 'x'.repeat(500) };
  await assertFails(setDoc(doc(db, 'moderation_flags', 'm-ok'), { ...flag, metadata: comment }));
  await assertFails(setDoc(doc(db, 'moderation_flags', 'm-user'), { ...flag, post_id: null, metadata: { source: 'native_ios', target: 'user', reported_user_id: BOB } }));
  await assertFails(setDoc(doc(db, 'moderation_flags', 'm-long'), { ...flag, metadata: { ...comment, text: 'x'.repeat(501) } }));
  await assertFails(setDoc(doc(db, 'moderation_flags', 'm-huge'), { ...flag, metadata: { source: 'y'.repeat(900_000) } }));
  await assertFails(setDoc(doc(db, 'moderation_flags', 'm-key'), { ...flag, metadata: { payload: 'x' } }));
  await assertFails(setDoc(doc(db, 'moderation_flags', 'm-type'), { ...flag, metadata: { source: { nested: 'x' } } }));
});

test('collection_items: the post must exist and be visible to the saver', async () => {
  const db = as(BOB);
  const item = (postId) => ({ collection_id: 'c1', post_id: postId, owner_id: BOB, sort_order: 1, created_at: serverTimestamp() });
  const missing = '99999999-9999-4999-8999-999999999999';
  await assertFails(setDoc(doc(db, 'collection_items', `c1_${missing}`), item(missing)));
  await assertSucceeds(setDoc(doc(db, 'collection_items', `c1_${POST}`), item(POST)));
  // Someone else's pending / private posts cannot be collected.
  await env.withSecurityRulesDisabled(async (ctx) => {
    await setDoc(doc(ctx.firestore(), 'posts', 'alice-pending'), { creator_id: ALICE, status: 'pending_review', visibility: 'public' });
    await setDoc(doc(ctx.firestore(), 'posts', 'bob-pending'), { creator_id: BOB, status: 'pending_review', visibility: 'public' });
  });
  await assertFails(setDoc(doc(db, 'collection_items', 'c1_alice-pending'), item('alice-pending')));
  await assertSucceeds(setDoc(doc(db, 'collection_items', 'c1_bob-pending'), item('bob-pending')));
});

test('collections: timestamps must be server time', async () => {
  const db = as(BOB);
  const base = { id: 'c-ts', owner_id: BOB, title: 'T', description: null, visibility: 'private' };
  await assertFails(setDoc(doc(db, 'collections', 'c-ts'), { ...base, created_at: new Date(0), updated_at: serverTimestamp() }));
  await assertSucceeds(setDoc(doc(db, 'collections', 'c-ts'), { ...base, created_at: serverTimestamp(), updated_at: serverTimestamp() }));
});

test('collection item preflight supports the first add and idempotent retries', async () => {
  const db = as(BOB);
  const ref = doc(db, 'collection_items', `c1_${POST}`);
  // The native adapter reads the deterministic ID before creating it.
  const addOnce = async () => {
    if ((await getDoc(ref)).exists()) return;
    await setDoc(ref, { collection_id: 'c1', post_id: POST, owner_id: BOB, sort_order: 1, created_at: serverTimestamp() });
  };
  await assertSucceeds(addOnce());
  const created = (await getDoc(ref)).data();
  await assertSucceeds(addOnce());
  assert.deepEqual((await getDoc(ref)).data(), created);
});

test('collection item preflight keeps existing items and lists owner-only', async () => {
  const ref = doc(as(BOB), 'collection_items', `c1_${POST}`);
  await setDoc(ref, { collection_id: 'c1', post_id: POST, owner_id: BOB, sort_order: 1, created_at: serverTimestamp() });
  await assertFails(getDoc(doc(as(ALICE), 'collection_items', `c1_${POST}`)));
  await assertFails(getDocs(query(collection(as(ALICE), 'collection_items'), where('owner_id', '==', BOB))));
  await assertFails(getDoc(doc(env.unauthenticatedContext().firestore(), 'collection_items', 'missing')));
  await assertFails(setDoc(doc(as(ALICE), 'collection_items', `c1_${PENDING}`), {
    collection_id: 'c1', post_id: PENDING, owner_id: ALICE, sort_order: 1, created_at: serverTimestamp(),
  }));
});

test('activity_events: only recipient reads; all client writes including read state are denied', async () => {
  await env.withSecurityRulesDisabled(async (ctx) => {
    await setDoc(doc(ctx.firestore(), 'activity_events', 'a1'), { id: 'a1', recipient_id: ALICE, actor_id: BOB, kind: 'like', read_at: null });
  });
  await assertSucceeds(getDoc(doc(as(ALICE), 'activity_events', 'a1')));
  await assertFails(getDoc(doc(as(BOB), 'activity_events', 'a1')));
  await assertFails(updateDoc(doc(as(ALICE), 'activity_events', 'a1'), { read_at: serverTimestamp() }));
  await assertFails(updateDoc(doc(as(BOB), 'activity_events', 'a1'), { read_at: serverTimestamp() }));
  await assertFails(updateDoc(doc(env.unauthenticatedContext().firestore(), 'activity_events', 'a1'), { read_at: serverTimestamp() }));
  await assertFails(updateDoc(doc(as(ALICE), 'activity_events', 'a1'), { body: 'hacked' }));
  await assertFails(deleteDoc(doc(as(ALICE), 'activity_events', 'a1')));
  await assertFails(setDoc(doc(as(ALICE), 'activity_events', 'a2'), { id: 'a2', recipient_id: ALICE }));
});

test('push token and delivery records are unreadable and unwritable by all clients', async () => {
  for (const collectionName of ['push_tokens', 'push_delivery_receipts']) {
    await env.withSecurityRulesDisabled(async ctx => {
      await setDoc(doc(ctx.firestore(), collectionName, 'private'), { owner_luid: ALICE, token: 'synthetic-private-value' });
    });
    for (const client of [as(ALICE), as(BOB), env.unauthenticatedContext().firestore()]) {
      const ref = doc(client, collectionName, 'private');
      await assertFails(getDoc(ref));
      await assertFails(updateDoc(ref, { owner_luid: BOB }));
      await assertFails(deleteDoc(ref));
      await assertFails(setDoc(doc(client, collectionName, 'new'), { owner_luid: ALICE }));
    }
  }
});

test('user_blocks: only the blocker reads; protected_zones are public read-only', async () => {
  await assertSucceeds(getDocs(query(collection(as(BOB), 'user_blocks'), where('blocker_id', '==', BOB))));
  await assertFails(getDocs(query(collection(as(DAVE), 'user_blocks'), where('blocker_id', '==', BOB))));
  await env.withSecurityRulesDisabled(async (ctx) => {
    await setDoc(doc(ctx.firestore(), 'protected_zones', 'z1'), { name: 'Z', lat: 1, lng: 2, radius_meters: 10, active: true });
  });
  await assertSucceeds(getDoc(doc(env.unauthenticatedContext().firestore(), 'protected_zones', 'z1')));
  await assertFails(setDoc(doc(as(ALICE), 'protected_zones', 'z2'), { name: 'Z' }));
});

test('places are public read-only', async () => {
  await env.withSecurityRulesDisabled(async (ctx) => {
    await setDoc(doc(ctx.firestore(), 'places', 'p1'), { name: 'P', city: 'istanbul', lat: 1, lng: 2, radius_meters: 80, active: true });
  });
  await assertSucceeds(getDoc(doc(env.unauthenticatedContext().firestore(), 'places', 'p1')));
  await assertFails(setDoc(doc(as(ALICE), 'places', 'p2'), { name: 'P' }));
});

test('server-only collections stay closed for clients (reads and writes)', async () => {
  await assertFails(getDoc(doc(as(ALICE), 'note_spot_members', POST)));
  await assertFails(setDoc(doc(as(ALICE), 'note_spot_members', POST), { post_id: POST, owner_luid: ALICE, spot_id: 'hidden' }));
  for (const name of ['brands', 'brand_memberships', 'campaigns', 'campaign_targets', 'campaign_departure_regions', 'note_density', 'note_density_members', 'dense_spot_unlocks', 'dense_spot_receipts', 'note_spots', 'campaign_progress', 'campaign_step_stats', 'campaign_codes', 'place_note_notification_receipts', 'campaign_locations', 'admin_notification_jobs', 'admin_notification_batches', 'admin_notification_receipts', 'campaign_view_receipts', 'promotion_push_quota', 'brand_submission_quota', 'user_locations', 'user_device_context', 'user_data_preferences', 'invites', 'invite_attempts', 'gif_search_quota', 'handles', 'arcore_token_quota', 'media_purge_queue', 'post_view_receipts', 'avatar_reviews', 'cloud_anchors', 'cloud_anchor_deletions', 'post_quota', 'trigger_receipts', 'system', 'avatar_uploads', 'anchor_quota', 'filtered_comments', 'account_deletions', 'admin_audit', 'admin_invites', 'push_devices', 'push_quota', 'maintenance_runs', 'maintenance_requests', 'avatar_deletions', 'map_cells', 'map_cell_members', 'profile_fanouts', 'map_read_quota']) {
    await assertFails(getDoc(doc(as(ALICE), name, 'x')));
    await assertFails(setDoc(doc(as(ALICE), name, 'x'), { owner_luid: ALICE }));
  }
});
test('client reports cannot enter trusted filter namespaces or supply system provenance',async()=>{
 const report={user_id:ALICE,post_id:POST,reason:'spam',status:'open',metadata:{target:'comment',comment_id:'c1',author_id:BOB,text:'untrusted'},created_at:serverTimestamp()};
 await assertFails(setDoc(doc(as(ALICE),'moderation_flags','normal-report'),report));
 for(const reason of['comment_filtered','profile_text_filtered'])await assertFails(setDoc(doc(as(ALICE),'moderation_flags','fake-'+reason),{...report,reason}));
 await assertFails(setDoc(doc(as(ALICE),'moderation_flags','comment_c1'),report));await assertFails(setDoc(doc(as(ALICE),'moderation_flags','forged-source'),{...report,server_origin:'comment_filter'}));
});
test('legacy adult posts and posts whose creator deletion was accepted cannot be publicly read',async()=>{
 await env.withSecurityRulesDisabled(ctx=>updateDoc(doc(ctx.firestore(),'posts',POST),{age_rating:'18_plus'}));await assertFails(getDoc(doc(env.unauthenticatedContext().firestore(),'posts',POST)));
 await env.withSecurityRulesDisabled(async ctx=>{await updateDoc(doc(ctx.firestore(),'posts',POST),{age_rating:'all'});await setDoc(doc(ctx.firestore(),'account_deletion_jobs',BOB),{status:'pending'});});await assertFails(getDoc(doc(as(ALICE),'posts',POST)));
});
test('outgoing blocks deny interactions just like incoming blocks without exposing incoming records',async()=>{
 await env.withSecurityRulesDisabled(ctx=>setDoc(doc(ctx.firestore(),'user_blocks',`${ALICE}_${BOB}`),{blocker_id:ALICE,blocked_id:BOB}));
 await assertFails(setDoc(doc(as(ALICE),'comments','blocked-comment'),{id:'blocked-comment',post_id:POST,user_id:ALICE,text:'x',created_at:serverTimestamp()}));
 await assertFails(setDoc(doc(as(ALICE),'likes',`${POST}_${ALICE}`),{post_id:POST,user_id:ALICE,created_at:serverTimestamp()}));await assertFails(getDoc(doc(as(ALICE),'posts',POST)));
});

test('report receipts and quotas are server-only even for their owner', async () => {
  for (const collection of ['report_receipts', 'report_quota']) {
    await assertFails(setDoc(doc(as(ALICE), collection, ALICE), { owner_luid: ALICE }));
    await assertFails(getDoc(doc(as(ALICE), collection, ALICE)));
  }
});


test('the minimum app version is readable before sign-in and never writable by clients', async () => {
  await env.withSecurityRulesDisabled(ctx => setDoc(doc(ctx.firestore(), 'app_config', 'ios'), { min_version: '1.0.2' }));
  await assertSucceeds(getDoc(doc(env.unauthenticatedContext().firestore(), 'app_config', 'ios')));
  await assertSucceeds(getDoc(doc(as(ALICE), 'app_config', 'ios')));
  await assertFails(getDoc(doc(as(ALICE), 'app_config', 'android')));
  await assertFails(getDocs(collection(as(ALICE), 'app_config')));
  await assertFails(setDoc(doc(as(ALICE), 'app_config', 'ios'), { min_version: '0' }));
});

test('the comment ledger is readable by its owner only and written by the server only', async () => {
  await env.withSecurityRulesDisabled(ctx => setDoc(doc(ctx.firestore(), 'comment_quota', ALICE), { owner_luid: ALICE, day: { window: 1, count: 1 } }));
  await assertSucceeds(getDoc(doc(as(ALICE), 'comment_quota', ALICE)));
  await assertFails(getDoc(doc(as(BOB), 'comment_quota', ALICE)));
  await assertFails(getDocs(query(collection(as(ALICE), 'comment_quota'), where('owner_luid', '==', ALICE))));
  await assertFails(setDoc(doc(as(ALICE), 'comment_quota', ALICE), { owner_luid: ALICE, day: { window: 1, count: 0 } }));
  await assertFails(deleteDoc(doc(as(ALICE), 'comment_quota', ALICE)));
});

test('owners rename and delete their collections; others cannot', async () => {
  const id = 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa';
  await env.withSecurityRulesDisabled(ctx => setDoc(doc(ctx.firestore(), 'collections', id), {
    id, owner_id: ALICE, title: 'Old', description: null, visibility: 'private', created_at: Timestamp.now(), updated_at: Timestamp.now() }));
  await assertFails(updateDoc(doc(as(BOB), 'collections', id), { title: 'Bob', updated_at: serverTimestamp() }));
  await assertFails(updateDoc(doc(as(ALICE), 'collections', id), { title: '', updated_at: serverTimestamp() }));
  await assertSucceeds(updateDoc(doc(as(ALICE), 'collections', id), { title: 'New', updated_at: serverTimestamp() }));
  await assertFails(deleteDoc(doc(as(BOB), 'collections', id)));
  await assertSucceeds(deleteDoc(doc(as(ALICE), 'collections', id)));
});

test('identity blocks fence comment authors and profiles while raw comment lists stay server-only', async () => {
  const id = 'third-party-comment';
  await env.withSecurityRulesDisabled(async ctx => {
    await updateDoc(doc(ctx.firestore(), 'posts', POST), { creator_id: ALICE });
    await setDoc(doc(ctx.firestore(), 'comments', id), { post_id: POST, user_id: BOB, text: 'blocked body' });
  });
  await assertSucceeds(getDoc(doc(as(ALICE), 'comments', id)));
  await assertSucceeds(getDoc(doc(as(ALICE), 'profiles', BOB)));
  await assertFails(getDocs(query(collection(as(ALICE), 'comments'), where('post_id', '==', POST))));
  for (const [from, to] of [[ALICE, BOB], [BOB, ALICE]]) {
    await env.withSecurityRulesDisabled(ctx => setDoc(doc(ctx.firestore(), 'user_blocks', `${from}_${to}`), { blocker_id: from, blocked_id: to }));
    await assertFails(getDoc(doc(as(ALICE), 'comments', id)));
    await assertFails(getDoc(doc(as(ALICE), 'profiles', BOB)));
    await env.withSecurityRulesDisabled(ctx => deleteDoc(doc(ctx.firestore(), 'user_blocks', `${from}_${to}`)));
  }
  await env.withSecurityRulesDisabled(ctx => setDoc(doc(ctx.firestore(), 'anonymous_blocks', `${ALICE}_${BOB}`), { blocker_id: ALICE, blocked_id: BOB }));
  await assertSucceeds(getDoc(doc(as(ALICE), 'comments', id)));
  await assertSucceeds(getDoc(doc(as(ALICE), 'profiles', BOB)));
});

test('map heat projection: members list bounded pages; no single reads, writes, or signed-out access', async () => {
  const cell = '7_sxk973b';
  await env.withSecurityRulesDisabled(ctx => setDoc(doc(ctx.firestore(), 'public_density', cell),
    { precision: 7, cell: 'sxk973b', count: 3, lat: 41.0, lng: 28.9 }));
  const page = db => query(collection(db, 'public_density'), where('precision', '==', 7), orderBy('cell'),
    startAt('sxk97'), endAt('sxk97'), limit(500));
  await assertSucceeds(getDocs(page(as(ALICE))));
  await assertFails(getDocs(query(collection(as(ALICE), 'public_density'), where('precision', '==', 7))), 'an unbounded list is refused');
  await assertFails(getDocs(query(collection(as(ALICE), 'public_density'), where('precision', '==', 7), limit(501))));
  await assertFails(getDocs(page(env.unauthenticatedContext().firestore())));
  await assertFails(getDoc(doc(as(ALICE), 'public_density', cell)));
  await assertFails(setDoc(doc(as(ALICE), 'public_density', cell), { precision: 7, cell: 'sxk973b', count: 999, lat: 0, lng: 0 }));
  await assertFails(deleteDoc(doc(as(ALICE), 'public_density', cell)));
  // The server rows with sums and member counts stay closed.
  await assertFails(getDocs(query(collection(as(ALICE), 'note_density'), where('precision', '==', 7), limit(10))));
});
