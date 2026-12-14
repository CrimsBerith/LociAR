import QueryResult from '../QueryResult';
import { scalarText } from '../../../../lib/values';
import { recordPersonalDataRead } from '../../../../lib/ops';
import { requireAdmin } from '../../../../lib/admin';
import { adminDb } from '../../../../lib/firebase-admin';
import { InvalidCursorError, pageCursors, readCaptionPage, readDocumentPage, textParameter, type DocumentPage, type SearchParameters } from '../../../../lib/pagination';
import PageNavigation from '../PageNavigation';
import { getI18n } from '../../../../lib/i18n-server';

export const dynamic = 'force-dynamic';

type Row = Record<string, unknown> & { id: string };

export default async function SearchPage({ searchParams }: Readonly<{ searchParams: Promise<SearchParameters> }>) {
  const admin = await requireAdmin({ permission: 'dashboard.read' });
  // The page itself is a dashboard tool; each result type needs the permission of its own page.
  const canUsers = admin.permissions.has('users.read');
  const canPosts = admin.permissions.has('posts.read');
  // anchors.read alone finds an anchor by its exact post ID; searching or showing captions needs posts.read.
  const canAnchors = canPosts || admin.permissions.has('anchors.read');
  const { t } = await getI18n();
  const params = await searchParams;
  const term = textParameter(params.q);
  const needle = term.toLowerCase();
  let users: Row[] = [];
  let posts: Row[] = [];
  let userPage: DocumentPage = { documents: [], next: null, previous: null };
  let postPage: DocumentPage = { documents: [], next: null, previous: null };
  let failed = false;
  let invalid = false;
  if (term) {
    try {
      const db = adminDb();
      const handle = needle.replace(/^@/, '');
      const userCursors = pageCursors(params, 'users');
      const postCursors = pageCursors(params, 'posts');
      const [loadedUsers, loadedPosts, byId] = await Promise.all([
        !canUsers ? Promise.resolve(null) : readDocumentPage(db.collection('profiles').where('handle', '>=', handle).where('handle', '<=', handle + '\uf8ff'), {
          field: 'handle', direction: 'asc', scope: JSON.stringify(['search-users', handle]), cursors: userCursors, size: 25,
        }),
        !canPosts ? Promise.resolve(null) : readCaptionPage(db.collection('posts'), { scope: JSON.stringify(['search-posts', needle]), cursors: postCursors, size: 250, needle }),
        canAnchors && /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/.test(needle) ? db.collection('posts').doc(needle).get() : Promise.resolve(null),
      ]);
      if (loadedUsers) {
        await recordPersonalDataRead(admin.user.id, 'search_profiles', loadedUsers.documents.length);
        userPage = loadedUsers;
        users = userPage.documents.map(d => ({ ...d.data(), id: d.id }));
      }
      if (loadedPosts) {
        postPage = loadedPosts;
        posts = loadedPosts.matches.map(d => ({ ...d.data(), id: d.id }) as Row);
      }
      if (byId?.exists) posts = [{ ...byId.data(), id: byId.id }, ...posts.filter(p => p.id !== byId.id)];
    } catch (error) {
      failed = true;
      invalid = error instanceof InvalidCursorError;
    }
  }
  const anchors = posts.filter(p => p.placement_state);
  const parameters = {
    q: term,
    usersAfter: textParameter(params.usersAfter, 4096), usersBefore: textParameter(params.usersBefore, 4096),
    postsAfter: textParameter(params.postsAfter, 4096), postsBefore: textParameter(params.postsBefore, 4096),
  };

  return (
    <section className="page">
      <div className="pageHeading"><div><p className="eyebrow">{t('Inventory lookup')}</p><h1>{t('Search')}</h1></div><p className="muted">{t('Users (handle prefix), posts (caption or exact ID) and AR anchor diagnostics.')}</p></div>
      <p className="queryEcho">{term ? t('Results for “{term}”', { term }) : t('Enter a search term in the top bar.')}</p>
      {invalid ? <p className="emptyState">{t('Invalid page link.')} <a href={`/admin/search?${new URLSearchParams({ q: term })}`}>{t('Restart this search.')}</a></p> : null}
      {term && !failed ? <p className="readOnlyNotice">{t('Caption and anchor matches in this batch of {count} posts.', { count: postPage.documents.length })} {postPage.next ? t('Continue searching older records to scan the remaining posts, even when this batch has no matches.') : t('There are no older posts after this batch.')} {t('Exact post IDs are looked up directly.')}</p> : null}
      <section className="dashboardGrid">
        <div className="stack">
          {canUsers ? <section className="panel"><div className="panelHeader"><h2>{t('Users')}</h2></div><QueryResult failed={failed} isEmpty={users.length === 0} failure={<p className="emptyState">{t('User search failed.')}</p>} empty={<p className="emptyState">{t('No users in this page.')}</p>}>{() => users.map(user => <div className="dataRow" key={user.id}><span><b>@{String(user.handle)}</b><small>{user.id}</small></span><span>{user.suspended ? t('Suspended') : t('Active')}</span></div>)}</QueryResult>{!failed ? <PageNavigation path="/admin/search" parameters={parameters} prefix="users" next={userPage.next} previous={userPage.previous} /> : null}</section> : null}
          {canPosts ? <section className="panel"><div className="panelHeader"><h2>{t('Posts')}</h2></div><QueryResult failed={failed} isEmpty={posts.length === 0} failure={<p className="emptyState">{t('Post search failed.')}</p>} empty={<p className="emptyState">{t('No matching posts in this batch.')}</p>}>{() => posts.map(post => <div className="dataRow" key={post.id}><span><b>{scalarText(post.caption || t('Untitled post'))}</b><small>{post.id}</small></span><span>{post.deleted_at ? t('trash') : t(String(post.status).replaceAll('_', ' '))}</span></div>)}</QueryResult>{!failed ? <PageNavigation path="/admin/search" parameters={parameters} prefix="posts" next={postPage.next} previous={postPage.previous} scan /> : null}</section> : null}
        </div>
        {canAnchors ? <section className="panel"><div className="panelHeader"><h2>{t('AR anchors')}</h2></div><QueryResult failed={failed} isEmpty={anchors.length === 0} failure={<p className="emptyState">{t('Anchor search failed.')}</p>} empty={<p className="emptyState">{t('No matching anchors in this batch.')}</p>}>{() => anchors.map(anchor => <div className="auditList" key={anchor.id}><article><span className="auditIcon">⌖</span><div><b>{canPosts ? scalarText(anchor.caption || t('Untitled post')) : anchor.id}</b><small>{String(anchor.native_provider)} · {String(anchor.placement_state)} · {t('quality')} {anchor.placement_quality == null ? t('unmeasured') : Number(anchor.placement_quality).toFixed(2)}</small></div></article></div>)}</QueryResult></section> : null}
      </section>
    </section>
  );
}
