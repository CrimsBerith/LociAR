import { db, FieldValue } from './core';

/**
 * Admin panel writes once stamped the acting admin on documents that every signed-in user can read
 * (`profiles.created_by_admin`, `comments.created_by_admin` / `updated_by_admin`). The panel now keeps
 * a managed identity's creator in `users_private` and a comment's admin only in the audit log; this
 * nightly task moves or removes the old fields and costs one read per query once nothing is left.
 */
const PAGE = 200;

export const publicAdminFieldQueries = () => [
  db.collection('profiles').where('created_by_admin', '!=', null),
  db.collection('comments').where('created_by_admin', '!=', null),
  db.collection('comments').where('updated_by_admin', '!=', null),
];

export async function stripPublicAdminFields(): Promise<{ profiles: number; comments: number }> {
  const [profiles, created, updated] = await Promise.all(publicAdminFieldQueries().map(query => query.limit(PAGE).get()));
  const batch = db.batch();
  for (const profile of profiles.docs) {
    batch.set(db.collection('users_private').doc(profile.id), { created_by_admin: profile.get('created_by_admin') }, { merge: true });
    batch.update(profile.ref, { created_by_admin: FieldValue.delete() });
  }
  const comments = new Map([...created.docs, ...updated.docs].map(doc => [doc.id, doc.ref]));
  for (const ref of comments.values()) batch.update(ref, { created_by_admin: FieldValue.delete(), updated_by_admin: FieldValue.delete() });
  if (profiles.size + comments.size > 0) await batch.commit();
  return { profiles: profiles.size, comments: comments.size };
}
